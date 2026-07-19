# =========================
# Template_Test-GoldenImage.ps1
#
# Runs between the build script (Saturday) and the rotation script (Sunday).
# Schedule for Saturday evening, after the build script has completed.
# Populate all XXXXXXXXXXXX values in the CONFIG section before use.
#
# Flow:
#   1. Finds the latest gallery image version tagged buildStatus=ready
#      built today
#   2. Creates a temporary VNet and subnet in the staging resource group
#   3. Deploys a throwaway test VM from that image into staging
#   4. Runs validation checks via RunCommand:
#        - FSLogix service running
#        - FSLogix share reachability (skipped if path not configured)
#        - FSLogix event log errors
#   5. Cleanup always runs regardless of outcome:
#        - Deletes the test VM, NIC and temporary VNet from staging
#   6. On pass  → promotes tag to buildStatus=validated
#      On fail  → stamps buildStatus=failed-validation and throws
#
# Note: AVD agent is not checked here as it is installed by the
#       rotation script, not baked into the image.
# Note: All test resources are created in the staging resource group.
#       No live resources are used or affected at any point.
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
# =========================
$SubscriptionId  = "XXXXXXXXXXXX"   # Azure subscription ID

$GalleryRG       = "XXXXXXXXXXXX"   # Resource group containing the Compute Gallery
$GalleryName     = "XXXXXXXXXXXX"   # Compute Gallery name
$ImageDefName    = "XXXXXXXXXXXX"   # Image definition name within the gallery

$TestVMRG        = "XXXXXXXXXXXX"   # Staging resource group for test VM — must NOT be the live RG
$TestVMLocation  = "XXXXXXXXXXXX"   # Azure region e.g. westus
$TestVMSize      = "XXXXXXXXXXXX"   # VM size for the test VM e.g. Standard_D4as_v4
$TestVMName      = "XXXXXXXXXXXX"   # Name for the test VM — must be 15 characters or fewer

# Temporary VNet created in staging for this test — deleted afterwards.
# Address space is isolated and does not need to match the live environment.
$TempVnetName     = "vnet-aib-validation"
$TempSubnetName   = "snet-aib-validation"
$TempVnetPrefix   = "10.255.0.0/16"
$TempSubnetPrefix = "10.255.0.0/24"

$KeyVaultName    = "XXXXXXXXXXXX"   # Key Vault containing local admin credentials
                                    # Expects secrets: localadmin-username, localadmin-password

# FSLogix profile share UNC path — used to verify the test VM can
# reach the share, not just that the service is running.
# Leave empty to skip the share reachability check.
$FSLogixSharePath = ""   # e.g. "\\storageaccount.file.core.windows.net\profiles"

# Whether FSLogix is mandatory in this environment. When true, any
# FSLogix failure will fail validation and block the rotation script.
# Set to $false only if FSLogix is genuinely not used.
$FSLogixRequired  = $true

Set-AzContext -SubscriptionId $SubscriptionId

# =========================
# FIND IMAGE VERSION TAGGED buildStatus=ready
# Looks for an image version built today and tagged as ready by the
# build script. The buildDate filter prevents picking up old versions
# from previous months.
# =========================
Write-Output "Looking for latest image version with buildStatus=ready built today..."

$todayDate    = (Get-Date -Format "yyyy-MM-dd")
$imageVersion = Get-AzGalleryImageVersion `
    -ResourceGroupName          $GalleryRG `
    -GalleryName                $GalleryName `
    -GalleryImageDefinitionName $ImageDefName |
    Where-Object {
        $_.Tags["buildStatus"] -eq "ready" -and
        $_.Tags["buildDate"]   -eq $todayDate
    } |
    Sort-Object { $_.PublishingProfile.PublishedDate } |
    Select-Object -Last 1

if (-not $imageVersion) {
    throw "No image version with buildStatus=ready and buildDate=$todayDate found in gallery '$GalleryName' / '$ImageDefName'. Has the AIB build runbook completed successfully today?"
}

Write-Output "Found image version: $($imageVersion.Name) (published $($imageVersion.PublishingProfile.PublishedDate))"

# =========================
# GET CREDENTIALS
# Retrieves local admin credentials from Key Vault using the managed
# identity. Uses SecretValue | ConvertFrom-SecureString to correctly
# handle passwords containing special characters.
# =========================
$LocalAdminUser     = (Get-AzKeyVaultSecret -VaultName $KeyVaultName -Name "localadmin-username").SecretValue | ConvertFrom-SecureString -AsPlainText
$LocalAdminPassword = (Get-AzKeyVaultSecret -VaultName $KeyVaultName -Name "localadmin-password").SecretValue | ConvertFrom-SecureString -AsPlainText

if (-not $LocalAdminUser -or -not $LocalAdminPassword) {
    throw "Local admin credentials could not be retrieved from Key Vault '$KeyVaultName'. Ensure the secret names are configured and the managed identity has read access."
}

# =========================
# CREATE TEMPORARY VNET IN STAGING
# Creates an isolated VNet in the staging resource group for the test VM.
# This ensures no live networking resources are used or affected.
# The VNet is deleted at the end of the script regardless of outcome.
# =========================
Write-Output "Creating temporary VNet in staging resource group..."

$tempSubnet = New-AzVirtualNetworkSubnetConfig `
    -Name          $TempSubnetName `
    -AddressPrefix $TempSubnetPrefix

$tempVnet = New-AzVirtualNetwork `
    -Name              $TempVnetName `
    -ResourceGroupName $TestVMRG `
    -Location          $TestVMLocation `
    -AddressPrefix     $TempVnetPrefix `
    -Subnet            $tempSubnet

$subnet = Get-AzVirtualNetworkSubnetConfig `
    -Name           $TempSubnetName `
    -VirtualNetwork $tempVnet

Write-Output "Temporary VNet created."

# =========================
# DEPLOY TEST VM
# Deploys a throwaway VM from the new image into the staging resource group.
# Checks for and removes any leftover VM from a previous failed run first.
# ARM template is written to a temp file rather than passed as a hashtable
# to avoid serialisation issues with special characters in credentials.
# NIC and OS disk use deleteOption=Delete so they are automatically removed
# when the VM is deleted even if the cleanup section fails.
# =========================
Write-Output "Deploying test VM '$TestVMName' from image version $($imageVersion.Name)..."

# Remove any leftover test VM from a previous failed run
$existingVM = Get-AzVM -ResourceGroupName $TestVMRG -Name $TestVMName -ErrorAction SilentlyContinue
if ($existingVM) {
    Write-Output "Found leftover test VM — removing before deploying fresh..."
    Remove-AzVM -ResourceGroupName $TestVMRG -Name $TestVMName -Force

    do { Start-Sleep 15 }
    while (Get-AzVM -ResourceGroupName $TestVMRG -Name $TestVMName -ErrorAction SilentlyContinue)

    Get-AzNetworkInterface -ResourceGroupName $TestVMRG |
        Where-Object { $_.Name -like "$TestVMName*" } |
        ForEach-Object { Remove-AzNetworkInterface -Name $_.Name -ResourceGroupName $TestVMRG -Force }

    Get-AzDisk -ResourceGroupName $TestVMRG |
        Where-Object { $_.ManagedBy -match $TestVMName } |
        ForEach-Object { Remove-AzDisk -ResourceGroupName $TestVMRG -DiskName $_.Name -Force }
}

$nic = New-AzNetworkInterface `
    -Name              "$TestVMName-nic" `
    -ResourceGroupName $TestVMRG `
    -Location          $TestVMLocation `
    -SubnetId          $subnet.Id

$testVmTemplateJson = @"
{
  "`$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {
    "adminUsername": { "type": "string" },
    "adminPassword": { "type": "securestring" }
  },
  "resources": [
    {
      "type": "Microsoft.Compute/virtualMachines",
      "apiVersion": "2024-03-01",
      "name": "$TestVMName",
      "location": "$TestVMLocation",
      "properties": {
        "hardwareProfile": { "vmSize": "$TestVMSize" },
        "storageProfile": {
          "imageReference": { "id": "$($imageVersion.Id)" },
          "osDisk": {
            "createOption": "FromImage",
            "managedDisk": { "storageAccountType": "StandardSSD_LRS" },
            "deleteOption": "Delete"
          }
        },
        "osProfile": {
          "computerName": "$TestVMName",
          "adminUsername": "[parameters('adminUsername')]",
          "adminPassword": "[parameters('adminPassword')]",
          "windowsConfiguration": {
            "provisionVMAgent": true,
            "enableAutomaticUpdates": false
          }
        },
        "networkProfile": {
          "networkInterfaces": [
            {
              "id": "$($nic.Id)",
              "properties": { "primary": true, "deleteOption": "Delete" }
            }
          ]
        }
      }
    }
  ]
}
"@

$testVmTempFile = Join-Path $env:TEMP "test-vm-$TestVMName.json"
$testVmTemplateJson | Out-File -FilePath $testVmTempFile -Encoding utf8 -Force

New-AzResourceGroupDeployment `
    -ResourceGroupName       $TestVMRG `
    -TemplateFile            $testVmTempFile `
    -TemplateParameterObject @{
        adminUsername = $LocalAdminUser
        adminPassword = $LocalAdminPassword
    } `
    -ErrorAction Stop

# =========================
# WAIT FOR VM TO BE RUNNING
# Polls every 20 seconds until the VM reaches running state or
# times out after 10 minutes (30 attempts x 20 seconds).
# =========================
Write-Output "Waiting for test VM to reach running state..."

$attempts = 0
do {
    Start-Sleep 20
    $attempts++

    $vmStatus   = Get-AzVM -ResourceGroupName $TestVMRG -Name $TestVMName -Status -ErrorAction SilentlyContinue
    $powerState = ($vmStatus.Statuses | Where-Object { $_.Code -like "PowerState/*" }).DisplayStatus
    Write-Output "$TestVMName power state: $powerState"

} while ($powerState -ne "VM running" -and $attempts -lt 30)

if ($powerState -ne "VM running") {
    throw "Test VM did not reach running state after $($attempts * 20) seconds."
}

# Wait for services to fully initialise before running checks
Start-Sleep 60

# =========================
# VALIDATION CHECKS
# Runs inside the test VM via RunCommand.
# Each check writes OK:, FAIL: or SKIP: for easy parsing.
# Add or remove checks here as required for the environment.
#
# Current checks:
#   1. FSLogix service (frxsvc) — is it installed and running?
#   2. FSLogix share reachability — can the VM reach the profile share?
#      (skipped if FSLogixSharePath is empty)
#   3. FSLogix event log — any FSLogix errors in the last 30 minutes?
#
# Note: AVD agent is not checked here as it is installed by the
#       rotation script after domain join, not baked into the image.
# =========================
$validationScript = @"
`$results  = @()
`$fsRequired = [bool]::Parse("$FSLogixRequired")

# ---- 1. FSLogix service ----
`$svc = Get-Service -Name frxsvc -ErrorAction SilentlyContinue
if (-not `$svc) {
    `$results += if (`$fsRequired) { "FAIL: FSLogix service (frxsvc) not found" } else { "WARN: FSLogix service (frxsvc) not found" }
} elseif (`$svc.Status -ne "Running") {
    `$results += if (`$fsRequired) { "FAIL: FSLogix service is `$(`$svc.Status)" } else { "WARN: FSLogix service is `$(`$svc.Status)" }
} else {
    `$results += "OK: FSLogix service running"
}

# ---- 2. FSLogix share reachability ----
`$sharePath = "$FSLogixSharePath"
if (`$sharePath) {
    if (Test-Path `$sharePath) {
        `$results += "OK: FSLogix share reachable at `$sharePath"
    } else {
        `$results += if (`$fsRequired) { "FAIL: FSLogix share unreachable at `$sharePath" } else { "WARN: FSLogix share unreachable at `$sharePath" }
    }
} else {
    `$results += "SKIP: FSLogix share path not configured"
}

# ---- 3. AVD agent service ----
`$results += "SKIP: AVD agent not expected in base image — installed by rotation script"

# ---- 4. FSLogix recent error check ----
`$since  = (Get-Date).AddMinutes(-30)
`$errors = Get-WinEvent -FilterHashtable @{ LogName="System"; StartTime=`$since; Level=2 } -ErrorAction SilentlyContinue |
    Where-Object { `$_.ProviderName -like "frx*" -or `$_.Message -like "*FSLogix*" }
if (`$errors) {
    `$msg = "FSLogix errors in System log: `$((`$errors | Select-Object -First 3 | ForEach-Object { `$_.Message }) -join ' | ')"
    `$results += if (`$fsRequired) { "FAIL: `$msg" } else { "WARN: `$msg" }
} else {
    `$results += "OK: No FSLogix errors in System log"
}

# ---- Output all results ----
`$results | ForEach-Object { Write-Output `$_ }
"@

Write-Output "Running validation checks on $TestVMName..."

$checkResult = Invoke-AzVMRunCommand `
    -ResourceGroupName $TestVMRG `
    -Name              $TestVMName `
    -CommandId         "RunPowerShellScript" `
    -ScriptString      $validationScript `
    -ErrorAction Stop

$checkOutput = ($checkResult.Value | ForEach-Object { $_.Message }) -join "`n"
Write-Output "=== Validation Results ==="
Write-Output $checkOutput

# =========================
# PARSE RESULTS
# Counts FAIL: and OK: lines to determine overall pass or fail.
# SKIP: and WARN: lines do not affect the outcome.
# =========================
$failures = ($checkOutput -split "`n") | Where-Object { $_ -match "^FAIL:" }
$passed   = ($checkOutput -split "`n") | Where-Object { $_ -match "^OK:" }

Write-Output "Passed: $($passed.Count) | Failed: $($failures.Count)"

# =========================
# CLEANUP
# Always runs regardless of whether validation passed or failed.
# Deletes the test VM, NIC and temporary VNet from the staging RG.
# The OS disk is deleted automatically due to deleteOption=Delete.
# =========================
Write-Output "Cleaning up staging resources..."

Remove-AzVM -ResourceGroupName $TestVMRG -Name $TestVMName -Force -ErrorAction SilentlyContinue

do { Start-Sleep 15 }
while (Get-AzVM -ResourceGroupName $TestVMRG -Name $TestVMName -ErrorAction SilentlyContinue)

Get-AzNetworkInterface -ResourceGroupName $TestVMRG |
    Where-Object { $_.Name -like "$TestVMName*" } |
    ForEach-Object { Remove-AzNetworkInterface -Name $_.Name -ResourceGroupName $TestVMRG -Force -ErrorAction SilentlyContinue }

Remove-AzVirtualNetwork -Name $TempVnetName -ResourceGroupName $TestVMRG -Force -ErrorAction SilentlyContinue

Write-Output "Staging resources cleaned up."

# =========================
# PROMOTE OR FAIL THE IMAGE TAG
# Updates the gallery image version tag to reflect the validation outcome.
# buildStatus=validated  → rotation script will proceed on Sunday
# buildStatus=failed-validation → rotation script will abort on Sunday
# =========================
$existingTags = $imageVersion.Tags ?? @{}

if ($failures.Count -eq 0) {
    Write-Output "All validation checks passed. Promoting image to buildStatus=validated..."

    $existingTags["buildStatus"]      = "validated"
    $existingTags["validationDate"]   = (Get-Date -Format "yyyy-MM-dd")
    $existingTags["validationPassed"] = $passed.Count.ToString()

    Update-AzGalleryImageVersion `
        -ResourceGroupName          $GalleryRG `
        -GalleryName                $GalleryName `
        -GalleryImageDefinitionName $ImageDefName `
        -Name                       $imageVersion.Name `
        -Tag                        $existingTags

    Write-Output "Image '$($imageVersion.Name)' promoted to buildStatus=validated. Ready for Sunday rotation."
}
else {
    Write-Output "Validation FAILED. Stamping buildStatus=failed-validation to block Sunday rotation..."

    $existingTags["buildStatus"]      = "failed-validation"
    $existingTags["validationDate"]   = (Get-Date -Format "yyyy-MM-dd")
    $existingTags["validationFailed"] = $failures.Count.ToString()

    Update-AzGalleryImageVersion `
        -ResourceGroupName          $GalleryRG `
        -GalleryName                $GalleryName `
        -GalleryImageDefinitionName $ImageDefName `
        -Name                       $imageVersion.Name `
        -Tag                        $existingTags

    throw "Image validation failed with $($failures.Count) failure(s):`n$($failures -join "`n")`nSunday rotation will be blocked. Check the image and re-run validation manually if needed."
}