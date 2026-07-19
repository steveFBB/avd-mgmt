# =========================
# Template_Build-GoldenImage.ps1
#
# Reusable AIB golden image build script.
# Populate all XXXXXXXXXXXX values in the CONFIG section before use.
#
# Schedule: 3rd Saturday of each month (1AM recommended)
#
# Flow:
#   1. Deletes any existing AIB template for this image
#   2. Cleans up orphaned storage accounts in the staging resource group
#   3. Builds and deploys a new AIB template
#   4. Triggers the AIB build which:
#        - Updates all apps via winget (Adobe pinned to prevent update)
#        - Installs up to 40 Windows Updates
#        - Restarts the VM
#        - Captures and replicates the image
#   5. On success  → tags new image version buildStatus=ready
#      On failure  → throws to mark the Automation job as failed
# =========================

# =========================
# DATE CHECK
# Only runs on the 3rd Saturday of the month.
# Ensures the script exits silently on any other day.
# =========================
$today = Get-Date

$saturdays = 1..31 | ForEach-Object {
    try {
        $date = Get-Date -Year $today.Year -Month $today.Month -Day $_
        if ($date.DayOfWeek -eq "Saturday") { $date }
    } catch {}
}

$thirdSaturday = ($saturdays | Sort-Object)[2]

if ($today.Date -ne $thirdSaturday.Date) {
    Write-Output "Not 3rd Saturday. Exiting."
    return
}

# =========================
# AUTHENTICATION
# Connects using the Azure Automation managed identity.
# No credentials required — permissions granted via RBAC.
# =========================
Connect-AzAccount -Identity

# =========================
# CONFIG
# Populate all XXXXXXXXXXXX values before use.
# All other values below are defaults that can be adjusted as needed.
# =========================
$SubscriptionId      = "XXXXXXXXXXXX"   # Azure subscription ID

$TemplateRG          = "XXXXXXXXXXXX"   # Resource group where the AIB template is deployed
$Location            = "XXXXXXXXXXXX"   # Azure region e.g. westus

$IdentityRG          = "XXXXXXXXXXXX"   # Resource group containing the managed identity
$IdentityName        = "XXXXXXXXXXXX"   # User-assigned managed identity used by AIB

$GalleryRG           = "XXXXXXXXXXXX"   # Resource group containing the Compute Gallery
$GalleryName         = "XXXXXXXXXXXX"   # Compute Gallery name
$ImageDefName        = "XXXXXXXXXXXX"   # Image definition name within the gallery

$TemplateName        = "XXXXXXXXXXXX"   # Name for the AIB template resource
$StagingRG           = "XXXXXXXXXXXX"   # Staging resource group used by AIB during the build

# Build VM — used by AIB during the image build only, discarded afterwards
$BuildVMSize         = "Standard_D4as_v4"

# OS disk size in GB — applied to the captured image
$OSDiskSizeGB        = 512

# Replication regions for the finished image
$ReplicationRegions  = @("westus", "centralus")

# Storage account type for image replication
# Standard_LRS = standard HDD, Standard_ZRS = zone redundant,
# Premium_LRS  = premium SSD
$StorageAccountType  = "Standard_LRS"

# AIB build timeout in minutes — must stay under 150 to give the
# polling loop time to complete within Azure Automation's 180 min limit
$BuildTimeoutInMinutes = 150

# Polling timeout — slightly higher than $BuildTimeoutInMinutes
$BuildTimeoutMinutes   = 160

Set-AzContext -SubscriptionId $SubscriptionId

# =========================
# DELETE EXISTING TEMPLATE
# Removes any previously deployed AIB template for this image definition.
# AIB does not allow duplicate template names — this ensures a clean deploy.
# Polls until deletion is confirmed before proceeding.
# =========================
$existing = Get-AzResource `
    -ResourceGroupName $TemplateRG `
    -ResourceType      "Microsoft.VirtualMachineImages/imageTemplates" `
    -Name              $TemplateName `
    -ErrorAction SilentlyContinue

if ($existing) {
    Write-Output "Deleting existing AIB template '$TemplateName'..."
    Remove-AzResource `
        -ResourceGroupName $TemplateRG `
        -ResourceType      "Microsoft.VirtualMachineImages/imageTemplates" `
        -Name              $TemplateName `
        -ApiVersion        "2024-02-01" `
        -Force

    $deleteAttempts = 0
    do {
        Start-Sleep 15
        $deleteAttempts++
        $check = Get-AzResource `
            -ResourceGroupName $TemplateRG `
            -ResourceType      "Microsoft.VirtualMachineImages/imageTemplates" `
            -Name              $TemplateName `
            -ErrorAction SilentlyContinue
    } while ($check -and $deleteAttempts -lt 20)

    if ($check) {
        throw "Timed out waiting for existing AIB template to be deleted."
    }

    Write-Output "Existing template deleted."
}

# =========================
# CLEAN UP STAGING RESOURCE GROUP
# Removes orphaned storage accounts left behind by previous failed builds.
# AIB creates a storage account in the staging RG during each build and
# normally removes it on completion. Failed or cancelled builds can leave
# these behind, which will cause the next build to fail with a conflict error.
# =========================
Write-Output "Checking for orphaned resources in staging resource group..."

$orphanedStorage = Get-AzStorageAccount -ResourceGroupName $StagingRG -ErrorAction SilentlyContinue
foreach ($sa in $orphanedStorage) {
    Write-Output "Removing orphaned storage account '$($sa.StorageAccountName)'..."
    Remove-AzStorageAccount -ResourceGroupName $StagingRG -Name $sa.StorageAccountName -Force
}

# =========================
# GET MANAGED IDENTITY
# Retrieves the user-assigned managed identity resource.
# This identity is attached to the AIB template and grants AIB the
# permissions it needs to read the source image and write to the gallery.
# =========================
$identity = Get-AzUserAssignedIdentity `
    -ResourceGroupName $IdentityRG `
    -Name              $IdentityName

# =========================
# GET LATEST GALLERY IMAGE VERSION
# Uses the most recently published image version as the source for this build.
# AIB will start from this image and apply updates on top of it,
# which is significantly faster than building from a marketplace image.
# =========================
$sourceImageVersion = Get-AzGalleryImageVersion `
    -ResourceGroupName          $GalleryRG `
    -GalleryName                $GalleryName `
    -GalleryImageDefinitionName $ImageDefName |
    Sort-Object { $_.PublishingProfile.PublishedDate } |
    Select-Object -Last 1

if (-not $sourceImageVersion) {
    throw "No source image version found in gallery '$GalleryName' / '$ImageDefName'."
}

$SourceImageVersionId = $sourceImageVersion.Id
Write-Output "Using source image version: $($sourceImageVersion.Name)"

# =========================
# BUILD ARM TEMPLATE
# Constructs the AIB image template as a JSON ARM template.
# Written to a temp file to avoid PowerShell hashtable serialisation
# issues with special characters.
#
# Customize steps (in order):
#   1. UpdateAppsViaWinget  — warms up winget source agreements then
#                             upgrades all apps silently
#   2. InstallWindowsUpdates — installs up to 40 Windows updates
#   3. RestartAfterUpdates   — restarts the VM to apply updates
#   4. ConfigurePageFile     — moves page file to temp drive (D:)
# =========================
$buildDate              = (Get-Date -Format "yyyy-MM-dd")
$galleryImageId         = "/subscriptions/$SubscriptionId/resourceGroups/$GalleryRG/providers/Microsoft.Compute/galleries/$GalleryName/images/$ImageDefName"
$stagingRGId            = "/subscriptions/$SubscriptionId/resourceGroups/$StagingRG"
$replicationRegionsJson = ($ReplicationRegions | ForEach-Object { "`"$_`"" }) -join ", "

$templateJson = @"
{
  "`$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#",
  "contentVersion": "1.0.0.0",
  "resources": [
    {
      "type": "Microsoft.VirtualMachineImages/imageTemplates",
      "apiVersion": "2024-02-01",
      "name": "$TemplateName",
      "location": "$Location",
      "identity": {
        "type": "UserAssigned",
        "userAssignedIdentities": {
          "$($identity.Id)": {}
        }
      },
      "properties": {
        "buildTimeoutInMinutes": $BuildTimeoutInMinutes,
        "vmProfile": {
          "vmSize": "$BuildVMSize",
          "osDiskSizeGB": $OSDiskSizeGB
        },
        "stagingResourceGroup": "$stagingRGId",
        "source": {
          "type": "SharedImageVersion",
          "imageVersionId": "$SourceImageVersionId"
        },
        "customize": [
          {
            "type": "PowerShell",
            "name": "UpdateAppsViaWinget",
            "runElevated": true,
            "runAsSystem": true,
            "inline": [
              "`$wingetPath = (Get-ChildItem 'C:\\Program Files\\WindowsApps\\Microsoft.DesktopAppInstaller_*' -Recurse -Filter winget.exe -ErrorAction SilentlyContinue | Select-Object -First 1).FullName",
              "if (-not `$wingetPath) { throw 'winget executable not found' }",
              "& `$wingetPath source list --accept-source-agreements | Out-Null",
              "Start-Sleep 5",
              "`$updated = `$false",
              "for (`$i=0; `$i -lt 3; `$i++) {",
              "  try {",
              "    & `$wingetPath source update --accept-source-agreements",
              "    `$updated = `$true",
              "    break",
              "  } catch {",
              "    Start-Sleep 5",
              "  }",
              "}",
              "if (-not `$updated) { throw 'winget source update failed after retries' }",
              "& `$wingetPath upgrade --all --silent --accept-package-agreements --accept-source-agreements --disable-interactivity --scope machine",
              "& `$wingetPath list --scope machine | Out-String | Write-Output"
            ]
          },
          {
            "type": "WindowsUpdate",
            "name": "InstallWindowsUpdates",
            "searchCriteria": "IsInstalled=0",
            "updateLimit": 40
          },
          {
            "type": "WindowsRestart",
            "name": "RestartAfterUpdates",
            "restartTimeout": "10m"
          },
          {
            "type": "PowerShell",
            "name": "ConfigurePageFile",
            "runElevated": true,
            "runAsSystem": true,
            "inline": [
              "# Move page file to temp drive (D:) for better performance",
              "`$cs = Get-WmiObject -Class Win32_ComputerSystem",
              "`$cs.AutomaticManagedPagefile = `$false",
              "`$cs.Put() | Out-Null",
              "Get-WmiObject -Class Win32_PageFileSetting | Remove-WmiObject",
              "Set-WmiInstance -Class Win32_PageFileSetting -Arguments @{ Name = 'D:\\pagefile.sys'; InitialSize = 0; MaximumSize = 0 } | Out-Null",
              "Write-Output 'Page file configured on D:'"
            ]
          }
        ],
        "distribute": [
          {
            "type": "SharedImage",
            "runOutputName": "AIB-Output",
            "galleryImageId": "$galleryImageId",
            "replicationRegions": [ $replicationRegionsJson ],
            "storageAccountType": "$StorageAccountType",
            "artifactTags": {
              "source": "aib",
              "buildDate": "$buildDate"
            }
          }
        ]
      }
    }
  ]
}
"@

# Write the ARM template to a temp file
$tempFile = Join-Path $env:TEMP "aib-template-$TemplateName.json"
$templateJson | Out-File -FilePath $tempFile -Encoding utf8 -Force
Write-Output "Template JSON written to $tempFile"

# =========================
# DEPLOY TEMPLATE
# Deploys the AIB template ARM resource to Azure.
# This registers the build job but does not start it yet.
# =========================
Write-Output "Deploying AIB image template '$TemplateName'..."

New-AzResourceGroupDeployment `
    -ResourceGroupName $TemplateRG `
    -TemplateFile      $tempFile `
    -ErrorAction Stop

Write-Output "Template deployed."

# =========================
# TRIGGER BUILD
# Starts the AIB build job. AIB will:
#   - Spin up a temporary build VM in the staging resource group
#   - Run the customize steps defined above
#   - Capture the image and replicate to all configured regions
#   - Delete all staging resources on completion
# =========================
Write-Output "Starting AIB image build..."

Invoke-AzResourceAction `
    -ResourceGroupName $TemplateRG `
    -ResourceType      "Microsoft.VirtualMachineImages/imageTemplates" `
    -ResourceName      $TemplateName `
    -Action            "Run" `
    -ApiVersion        "2024-02-01" `
    -Force

Write-Output "Build triggered. Polling for completion (timeout: $BuildTimeoutMinutes min)..."

# =========================
# POLL FOR BUILD COMPLETION
# Checks the build status every 60 seconds until it succeeds, fails,
# or reaches the polling timeout. The polling timeout is set slightly
# higher than the AIB build timeout to allow AIB to report failure
# cleanly before the Automation job times out.
# =========================
$startTime = Get-Date

do {
    Start-Sleep 60

    $template = Get-AzResource `
        -ResourceGroupName $TemplateRG `
        -ResourceType      "Microsoft.VirtualMachineImages/imageTemplates" `
        -Name              $TemplateName `
        -ApiVersion        "2024-02-01" `
        -ExpandProperties

    $runStatus  = $template.Properties.lastRunStatus.runState
    $runMessage = $template.Properties.lastRunStatus.message
    $elapsed    = [int]((Get-Date) - $startTime).TotalMinutes

    Write-Output "[$elapsed min] Build status: $runStatus — $runMessage"

} while ($runStatus -eq "Running" -and $elapsed -lt $BuildTimeoutMinutes)

# =========================
# RESULT
# On success: finds the new image version and tags it buildStatus=ready
#             so the test script can find it later that evening.
# On timeout: throws with guidance to check the AIB template in the portal.
# On failure: throws with the AIB error message for investigation.
# =========================
if ($runStatus -eq "Succeeded") {
    Write-Output "Image build completed successfully after $elapsed minutes."

    $newVersion = Get-AzGalleryImageVersion `
        -ResourceGroupName          $GalleryRG `
        -GalleryName                $GalleryName `
        -GalleryImageDefinitionName $ImageDefName |
        Sort-Object { $_.PublishingProfile.PublishedDate } |
        Select-Object -Last 1

    $existingTags = $newVersion.Tags ?? @{}
    $existingTags["buildStatus"] = "ready"
    $existingTags["buildDate"]   = (Get-Date -Format "yyyy-MM-dd")

    Update-AzGalleryImageVersion `
        -ResourceGroupName          $GalleryRG `
        -GalleryName                $GalleryName `
        -GalleryImageDefinitionName $ImageDefName `
        -Name                       $newVersion.Name `
        -Tag                        $existingTags

    Write-Output "Gallery image '$($newVersion.Name)' tagged as buildStatus=ready."
    Write-Output "New image version is ready in gallery '$GalleryName' / '$ImageDefName'."
}
elseif ($runStatus -eq "Running") {
    throw "Image build timed out after $BuildTimeoutMinutes minutes. Check the AIB template '$TemplateName' in the Azure portal for details."
}
else {
    throw "Image build failed with status '$runStatus'. Message: $runMessage"
}