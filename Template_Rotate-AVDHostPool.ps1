# =========================
# Template_Rebuild-AVDHostPool.ps1
#
# Reusable AVD session host rotation script.
# Populate all XXXXXXXXXXXX values in the CONFIG section before use.
#
# Schedule: 3rd Sunday of each month
#
# Flow:
#   1. Verifies the latest gallery image is tagged buildStatus=validated
#      — aborts if not, preventing rotation onto an untested image
#   2. For each session host in the pool (respecting MinAvailableHosts
#      and MaxConcurrent):
#        a. Drains the host (no new sessions allowed)
#        b. Defers to second pass if active sessions are present
#        c. Removes the host from the AVD pool
#        d. Deletes the AD computer object via RunCommand on the DC
#        e. Deletes the old VM, NIC and disk
#        f. Deploys a new VM from the validated image
#        g. Joins the VM to the domain
#        h. Installs the AVD agent with a fresh registration token
#        i. Enables system-assigned identity, installs AMA, creates DCR association (non-blocking)
#        j. Validates the host is healthy in the pool
#   3. Second pass handles any hosts that had active sessions
#   4. Summary reports all failures and throws if any occurred
#
# Safety features:
#   - Image gate blocks rotation if buildStatus != validated
#   - MinAvailableHosts ensures the pool never drops below a safe level
#   - MaxConcurrent limits how many hosts rebuild in parallel
#   - Per-host requeue counter prevents infinite loops
#   - Loop guard of 500 iterations prevents runaway loops
#   - Registration token is refreshed if less than 90 minutes remain
#   - TestMode processes only the first host for safe initial testing
#   - Monitoring setup is non-blocking — failure logs a warning only
#   - Shutdown/deallocated hosts (e.g. from a scaling plan) are rebuilt
#     in their own pass first, with no capacity check, before the
#     capacity-gated active-hosts loop runs
#   - Capacity gating pauses on computed drainable capacity, not a raw
#     comparison, so it never busy-spins when available sits exactly
#     at the floor
#   - NoProgressTimeoutMinutes aborts with a clear diagnostic if capacity
#     never recovers, instead of retrying silently for hours
# =========================

# =========================
# DATE CHECK
# Only runs on the 3rd Sunday of the month.
# Ensures the script exits silently on any other day.
# =========================
$today = Get-Date

$sundays = 1..31 | ForEach-Object {
    try {
        $date = Get-Date -Year $today.Year -Month $today.Month -Day $_
        if ($date.DayOfWeek -eq "Sunday") { $date }
    } catch {}
}

$thirdSunday = ($sundays | Sort-Object)[2]

if ($today.Date -ne $thirdSunday.Date) {
    Write-Output "Not 3rd Sunday. Exiting."
    return
}

# =========================
# AUTHENTICATION
# Connects using the Azure Automation managed identity.
# Subscription name must match exactly as shown in the Azure portal.
# =========================
Connect-AzAccount -Identity
Set-AzContext -Subscription "XXXXXXXXXXXX"

# =========================
# CONFIG
# Populate all XXXXXXXXXXXX values before use.
# =========================
$ResourceGroup       = "XXXXXXXXXXXX"   # Resource group containing the host pool and session host VMs
$Location            = "XXXXXXXXXXXX"   # Azure region e.g. westus

$HostPoolName        = "XXXXXXXXXXXX"   # AVD host pool name
$VMSize              = "XXXXXXXXXXXX"   # VM size for new session hosts e.g. Standard_D4as_v4

$GalleryRG           = "XXXXXXXXXXXX"   # Resource group containing the Compute Gallery
$GalleryName         = "XXXXXXXXXXXX"   # Compute Gallery name
$ImageDef            = "XXXXXXXXXXXX"   # Image definition name within the gallery

$VnetName            = "XXXXXXXXXXXX"   # Virtual network name for session host NICs
$SubnetName          = "XXXXXXXXXXXX"   # Subnet name within the VNet

$DomainName          = "XXXXXXXXXXXX"   # Active Directory domain e.g. contoso.local
$OUPath              = "XXXXXXXXXXXX"   # OU path for new computer objects e.g. OU=AVD,DC=contoso,DC=local

$KeyVaultName        = "XXXXXXXXXXXX"   # Key Vault containing domain join and local admin credentials
$BootDiagStorageUri  = "XXXXXXXXXXXX"   # Storage account URI for boot diagnostics e.g. https://storageaccount.blob.core.windows.net/

# Resource ID of the Data Collection Rule used for AVD Insights monitoring.
# Found in Azure Monitor > Data Collection Rules > select rule > JSON view > id field.
# Leave as XXXXXXXXXXXX to skip monitoring setup.
$DCRId               = "XXXXXXXXXXXX"

# Set to $true to process only the first host — use for initial testing
$TestMode            = $false

# OS disk size for session host VMs in GB
$OSDiskSizeGB        = XXXXXXXXXXXX

# Storage type for session host OS disks
# StandardSSD_LRS = standard SSD, Premium_LRS = premium SSD
$DiskStorageType     = "XXXXXXXXXXXX"

# How many hosts to rebuild in parallel before waiting for them to be
# healthy again. Set to 1 for maximum safety, higher for larger pools.
# Never set higher than (total hosts - MinAvailableHosts).
$MaxConcurrent       = 2

# Minimum number of Available hosts that must remain in the pool at all
# times. The script will not drain a host if doing so would drop below
# this threshold. Set to 0 for single-host or DR pools.
$MinAvailableHosts   = 1

# Maximum times a host will be re-queued due to capacity pressure
# before being abandoned and marked as failed.
$MaxRequeues         = 5

# If the active-hosts loop goes this long without successfully starting
# a batch (i.e. capacity never recovers above the floor), abort with a
# clear error instead of silently retrying for hours. Something external
# — most likely a scaling plan reclaiming hosts as fast as they're
# rebuilt — is preventing progress, and that needs a human, not another
# retry.
$NoProgressTimeoutMinutes = 30

# Whether FSLogix is mandatory in this environment. When true, FSLogix
# failures in Confirm-HostHealthy will fail the host rebuild rather than
# logging a warning. Must match the setting in Test-GoldenImage.ps1.
$FSLogixRequired     = $true

# =========================
# GET DOMAIN JOIN CREDENTIALS
# Retrieves domain join credentials from Key Vault.
# These are used by the JsonADDomainExtension to join new VMs to the domain.
# Update the secret names to match your Key Vault configuration.
# =========================
$DomainUser           = Get-AzKeyVaultSecret -VaultName $KeyVaultName -Name "XXXXXXXXXXXX" -AsPlainText
$DomainPassword       = Get-AzKeyVaultSecret -VaultName $KeyVaultName -Name "XXXXXXXXXXXX" -AsPlainText
$DomainSecurePassword = ConvertTo-SecureString $DomainPassword -AsPlainText -Force
$DomainCred           = New-Object System.Management.Automation.PSCredential ($DomainUser, $DomainSecurePassword)

# =========================
# GET LOCAL ADMIN CREDENTIALS
# Retrieves local admin credentials from Key Vault.
# These are used when deploying the new session host VM.
# Update the secret names to match your Key Vault configuration.
# =========================
$LocalAdminUser          = Get-AzKeyVaultSecret -VaultName $KeyVaultName -Name "XXXXXXXXXXXX" -AsPlainText
$LocalAdminPassword      = Get-AzKeyVaultSecret -VaultName $KeyVaultName -Name "XXXXXXXXXXXX" -AsPlainText
$LocalAdminPasswordPlain = $LocalAdminPassword

# =========================
# GET SUBNET
# =========================
$Vnet   = Get-AzVirtualNetwork -Name $VnetName -ResourceGroupName $ResourceGroup
$Subnet = Get-AzVirtualNetworkSubnetConfig -Name $SubnetName -VirtualNetwork $Vnet

# =========================
# GALLERY IMAGE (LATEST VERSION EXPLICIT)
# =========================
$LatestImageVersion = Get-AzGalleryImageVersion `
    -ResourceGroupName $GalleryRG `
    -GalleryName $GalleryName `
    -GalleryImageDefinitionName $ImageDef |
    Sort-Object { $_.PublishingProfile.PublishedDate } |
    Select-Object -Last 1

if (-not $LatestImageVersion) {
    throw "No image versions found in gallery for definition '$ImageDef'."
}

# =========================
# GATE: VERIFY IMAGE HAS PASSED VALIDATION
# Build-GoldenImage.ps1 stamps buildStatus=ready on a successful AIB build.
# Test-GoldenImage.ps1 then promotes this to buildStatus=validated after
# spinning up a test VM and confirming FSLogix, Teams, and AVD agent are
# healthy. Rotating onto an image that hasn't passed validation is unsafe —
# a succeeded AIB build does not guarantee a working image.
# =========================
$buildStatus = $LatestImageVersion.Tags["buildStatus"]

if ($buildStatus -ne "validated") {
    throw "Latest image version '$($LatestImageVersion.Name)' has buildStatus='$buildStatus' (expected 'validated'). Either Saturday's build failed or Sunday's validation did not pass. Aborting rotation."
}

Write-Output "Image gate passed — buildStatus=validated on version '$($LatestImageVersion.Name)'."

$GalleryImageId = $LatestImageVersion.Id
Write-Output "Using image version: $($LatestImageVersion.Name) (published $($LatestImageVersion.PublishingProfile.PublishedDate))"

# =========================
# GET NEXT VM NUMBER
# =========================
$AllHosts = Get-AzWvdSessionHost `
    -ResourceGroupName $ResourceGroup `
    -HostPoolName $HostPoolName

$Numbers = @()

foreach ($h in $AllHosts) {
    $name  = ($h.Name -split "/")[-1]
    $short = ($name -split "\.")[0]
    if ($short -match '-(\d+)$') {
        $Numbers += [int]$Matches[1]
    }
}

$NextNumber = if ($Numbers.Count -eq 0) { 0 } else { ($Numbers | Measure-Object -Maximum).Maximum + 1 }

Write-Output "Starting VM number: $NextNumber"

# =========================
# ARM TEMPLATE (single definition, reused by both passes)
# Built as a double-quoted here-string so config variables expand
# correctly — disk size and storage type come from CONFIG above.
# =========================
$ArmTemplate = @"
{
  "`$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {
    "vmName":              { "type": "string" },
    "location":            { "type": "string" },
    "vmSize":              { "type": "string" },
    "nicId":               { "type": "string" },
    "adminUsername":       { "type": "string" },
    "adminPassword":       { "type": "securestring" },
    "imageId":             { "type": "string" },
    "bootDiagStorageUri":  { "type": "string" }
  },
  "resources": [
    {
      "type": "Microsoft.Compute/virtualMachines",
      "apiVersion": "2024-03-01",
      "name": "[parameters('vmName')]",
      "location": "[parameters('location')]",
      "properties": {
        "hardwareProfile": { "vmSize": "[parameters('vmSize')]" },
        "storageProfile": {
          "imageReference": { "id": "[parameters('imageId')]" },
          "osDisk": {
            "createOption": "FromImage",
            "diskSizeGB": $OSDiskSizeGB,
            "managedDisk": { "storageAccountType": "$DiskStorageType" },
            "deleteOption": "Delete"
          }
        },
        "osProfile": {
          "computerName":    "[parameters('vmName')]",
          "adminUsername":   "[parameters('adminUsername')]",
          "adminPassword":   "[parameters('adminPassword')]",
          "windowsConfiguration": {
            "provisionVMAgent":        true,
            "enableAutomaticUpdates":  true
          }
        },
        "networkProfile": {
          "networkInterfaces": [
            {
              "id": "[parameters('nicId')]",
              "properties": { "primary": true, "deleteOption": "Delete" }
            }
          ]
        },
        "diagnosticsProfile": {
          "bootDiagnostics": {
            "enabled":    true,
            "storageUri": "[parameters('bootDiagStorageUri')]"
          }
        }
      }
    }
  ]
}
"@

# =========================
# HELPER: Get a fresh registration token (regenerates if <90 min remain)
# =========================
$RegToken       = $null
$RegTokenExpiry = [datetime]::MinValue

function Get-AVDToken {
    $now = (Get-Date).ToUniversalTime()
    if ($RegToken -and ($RegTokenExpiry - $now).TotalMinutes -gt 90) {
        return $RegToken
    }

    Write-Output "Generating new AVD registration token..."
    $expiry = $now.AddHours(4).ToString("yyyy-MM-ddTHH:mm:ss.fffffffZ")
    $info   = New-AzWvdRegistrationInfo `
                  -ResourceGroupName $ResourceGroup `
                  -HostPoolName      $HostPoolName `
                  -ExpirationTime    $expiry

    $script:RegToken       = $info.Token
    $script:RegTokenExpiry = $now.AddHours(4)
    Write-Output "Token valid until $($script:RegTokenExpiry) UTC"
    return $script:RegToken
}

# =========================
# HELPER: Delete AD computer object via DC RunCommand
# =========================
function Remove-ADComputerObject {
    param([string]$ComputerName)

    $adScript = @"
Import-Module ActiveDirectory
`$sam = '$ComputerName' + '$'
`$obj = Get-ADComputer -LDAPFilter "(sAMAccountName=`$sam)" -Properties DistinguishedName -ErrorAction Stop
Remove-ADObject -Identity `$obj.DistinguishedName -Recursive -Confirm:`$false
Write-Output "Deleted AD object: $ComputerName"
"@

    try {
        $result = Invoke-AzVMRunCommand `
            -ResourceGroupName "rg-hub-central" `
            -Name              "SNA-AZC-DC01" `
            -CommandId         "RunPowerShellScript" `
            -ScriptString      $adScript `
            -ErrorAction Stop

        Write-Output (($result.Value | ForEach-Object { $_.Message }) -join "`n")
    }
    catch {
        Write-Output "AD object not found or delete failed for $ComputerName — $($_.Exception.Message)"
    }
}

# =========================
# HELPER: Validate a rebuilt host is healthy in AVD
# Checks:
#   1. Session host status is "Available" in the host pool
#   2. The AVD agent heartbeat is recent (within last 10 minutes)
#   3. FSLogix health — no frxsvc errors in the System event log
# =========================
function Confirm-HostHealthy {
    param(
        [string]$VMName,
        [string]$SessionHostFQDN
    )

    Write-Output "Validating health of $VMName..."

    # --- 1 & 2: AVD status + heartbeat ---
    $healthAttempts = 0
    $avdHealthy     = $false

    do {
        Start-Sleep 20
        $healthAttempts++

        $hostStatus = Get-AzWvdSessionHost `
            -ResourceGroupName $ResourceGroup `
            -HostPoolName      $HostPoolName `
            -Name              $SessionHostFQDN `
            -ErrorAction SilentlyContinue

        if ($hostStatus) {
            $status    = $hostStatus.Status
            $heartbeat = $hostStatus.LastHeartBeat

            Write-Output "$VMName AVD status: $status | Last heartbeat: $heartbeat"

            $heartbeatAge = ((Get-Date).ToUniversalTime() - $heartbeat.ToUniversalTime()).TotalMinutes

            if ($status -eq "Available" -and $heartbeatAge -lt 10) {
                $avdHealthy = $true
            }
        }
        else {
            Write-Output "$VMName not yet visible in host pool..."
        }

    } while (-not $avdHealthy -and $healthAttempts -lt 30)

    if (-not $avdHealthy) {
        throw "Health check failed for $VMName — AVD status not Available or heartbeat stale after $($healthAttempts * 20) seconds."
    }

    Write-Output "$VMName AVD health check passed"

    # --- 3: FSLogix service check via RunCommand ---
    $fslogixScript = @'
$svc = Get-Service -Name frxsvc -ErrorAction SilentlyContinue
if (-not $svc) {
    Write-Output "FAIL: FSLogix service (frxsvc) not found"
} elseif ($svc.Status -ne "Running") {
    Write-Output "FAIL: FSLogix service is $($svc.Status)"
} else {
    $since = (Get-Date).AddMinutes(-30)
    $errors = Get-WinEvent -FilterHashtable @{
        LogName   = "System"
        StartTime = $since
        Level     = 2
    } -ErrorAction SilentlyContinue |
        Where-Object { $_.ProviderName -like "frx*" -or $_.Message -like "*FSLogix*" }

    if ($errors) {
        Write-Output "FAIL: FSLogix errors in System log: $(($errors | Select-Object -First 3 | ForEach-Object { $_.Message }) -join ' | ')"
    }
    else {
        Write-Output "OK: FSLogix service running, no recent errors."
    }
}
'@

    try {
        $fsResult = Invoke-AzVMRunCommand `
            -ResourceGroupName $ResourceGroup `
            -Name              $VMName `
            -CommandId         "RunPowerShellScript" `
            -ScriptString      $fslogixScript `
            -ErrorAction Stop

        $fsOutput = ($fsResult.Value | ForEach-Object { $_.Message }) -join "`n"
        Write-Output "FSLogix check output: $fsOutput"

        if ($fsOutput -match "FAIL:") {
            if ($FSLogixRequired) {
                throw "FSLogix health check failed on $VMName — host will not be accepted into the pool."
            }
            else {
                Write-Output "WARNING: FSLogix check failed on $VMName but FSLogixRequired=false — continuing."
            }
        }
    }
    catch {
        if ($FSLogixRequired) {
            throw "FSLogix check could not complete on $VMName — $($_.Exception.Message)"
        }
        else {
            Write-Output "WARNING: FSLogix check could not complete on $VMName — $($_.Exception.Message)"
        }
    }

    Write-Output "$VMName health validation complete"
}

# =========================
# HELPER: Full rebuild of a single session host
# =========================
function Invoke-HostRebuild {
    param(
        [string]$OldVMName,
        [string]$VMName,
        [string]$SessionHostName,
        [string]$NewSessionHostFQDN = "$VMName.$DomainName"
    )

    $Token = Get-AVDToken

    Write-Output "--- Rebuilding $OldVMName -> $VMName ---"

    # REMOVE FROM POOL
    Remove-AzWvdSessionHost `
        -ResourceGroupName $ResourceGroup `
        -HostPoolName      $HostPoolName `
        -Name              $SessionHostName `
        -Force

    # DELETE AD OBJECT
    Remove-ADComputerObject -ComputerName $OldVMName

    # CAPTURE NIC AND DISK NAMES BEFORE VM DELETION
    $existingVM = Get-AzVM -ResourceGroupName $ResourceGroup -Name $OldVMName -ErrorAction SilentlyContinue
    $nicName    = $null
    $osDiskName = $null

    if ($existingVM) {
        if ($existingVM.NetworkProfile.NetworkInterfaces.Count -gt 0) {
            $nicId   = $existingVM.NetworkProfile.NetworkInterfaces[0].Id
            $nicName = ($nicId -split "/")[-1]
        }
        if ($existingVM.StorageProfile.OsDisk.Name) {
            $osDiskName = $existingVM.StorageProfile.OsDisk.Name
        }
    }

    # DELETE VM
    Write-Output "Deleting VM $OldVMName..."
    Remove-AzVM -ResourceGroupName $ResourceGroup -Name $OldVMName -Force -ErrorAction SilentlyContinue

    do {
        Start-Sleep 15
        $vmCheck = Get-AzVM -ResourceGroupName $ResourceGroup -Name $OldVMName -ErrorAction SilentlyContinue
    } while ($vmCheck)

    # DELETE NIC
    if ($nicName) {
        Remove-AzNetworkInterface -Name $nicName -ResourceGroupName $ResourceGroup -Force -ErrorAction SilentlyContinue
    }

    # DELETE OS DISK
    # Disk name was captured before VM deletion to ensure deterministic cleanup
    if ($osDiskName) {
    Remove-AzDisk -ResourceGroupName $ResourceGroup -DiskName $osDiskName -Force -ErrorAction SilentlyContinue
    }

    # CREATE NIC
    Write-Output "Creating NIC for $VMName..."
    $nic = New-AzNetworkInterface `
        -Name              "$VMName-nic" `
        -ResourceGroupName $ResourceGroup `
        -Location          $Location `
        -SubnetId          $Subnet.Id

    # DEPLOY VM
    Write-Output "Deploying VM $VMName..."
    New-AzResourceGroupDeployment `
        -ResourceGroupName  $ResourceGroup `
        -TemplateObject     ([hashtable]($ArmTemplate | ConvertFrom-Json -AsHashtable)) `
        -TemplateParameterObject @{
            vmName             = $VMName
            location           = $Location
            vmSize             = $VMSize
            nicId              = $nic.Id
            adminUsername      = $LocalAdminUser
            adminPassword      = $LocalAdminPasswordPlain
            imageId            = $GalleryImageId
            bootDiagStorageUri = $BootDiagStorageUri
        }

    # WAIT FOR PROVISIONING
    Write-Output "Waiting for VM provisioning..."
    $provisionAttempts = 0
    do {
        Start-Sleep 15
        $provisionAttempts++

        $vmStatus = Get-AzVM `
            -ResourceGroupName $ResourceGroup `
            -Name              $VMName `
            -Status            `
            -ErrorAction SilentlyContinue

        $state = ($vmStatus.Statuses | Where-Object { $_.Code -like "ProvisioningState/*" }).DisplayStatus
        Write-Output "$VMName provisioning state: $state"

        if ($state -eq "Provisioning failed") {
            throw "VM provisioning failed for $VMName."
        }

    } while ($state -ne "Provisioning succeeded" -and $provisionAttempts -lt 60)

    if ($state -ne "Provisioning succeeded") {
        throw "VM provisioning timed out for $VMName."
    }

    Write-Output "$VMName provisioned successfully"

    # DOMAIN JOIN
    Write-Output "Joining $VMName to domain..."
    Set-AzVMExtension `
        -ResourceGroupName  $ResourceGroup `
        -VMName             $VMName `
        -Location           $Location `
        -Name               "joindomain" `
        -Publisher          "Microsoft.Compute" `
        -ExtensionType      "JsonADDomainExtension" `
        -TypeHandlerVersion "1.3" `
        -Settings @{
            Name    = $DomainName
            OUPath  = $OUPath
            User    = $DomainCred.UserName
            Restart = "true"
            Options = 3
        } `
        -ProtectedSettings @{
            Password = $DomainCred.GetNetworkCredential().Password
        } | Out-Null

    $domainJoinComplete = $false
    $domainJoinAttempts = 0

    do {
        Start-Sleep 15
        $domainJoinAttempts++

        $djStatus = Get-AzVMExtension `
            -ResourceGroupName $ResourceGroup `
            -VMName            $VMName `
            -Name              "joindomain" `
            -Status            `
            -ErrorAction SilentlyContinue

        $djState = $djStatus.ProvisioningState
        Write-Output "joindomain state: $djState"

        if ($djState -eq "Succeeded") { $domainJoinComplete = $true }
        elseif ($djState -eq "Failed") { throw "joindomain extension failed on $VMName." }

    } while (-not $domainJoinComplete -and $domainJoinAttempts -lt 40)

    if (-not $domainJoinComplete) {
        throw "joindomain extension timed out on $VMName."
    }

    Write-Output "Domain join succeeded for $VMName"

    # WAIT FOR POST-DOMAIN-JOIN REBOOT
    Write-Output "Waiting for $VMName to come back online after domain join reboot..."
    $rebootAttempts = 0
    do {
        Start-Sleep 20
        $rebootAttempts++

        $vmPower = Get-AzVM `
            -ResourceGroupName $ResourceGroup `
            -Name              $VMName `
            -Status            `
            -ErrorAction SilentlyContinue

        $powerState = ($vmPower.Statuses | Where-Object { $_.Code -like "PowerState/*" }).DisplayStatus
        Write-Output "$VMName power state: $powerState"

    } while ($powerState -ne "VM running" -and $rebootAttempts -lt 30)

    if ($powerState -ne "VM running") {
        throw "$VMName did not come back online after domain join reboot."
    }

    # AVD AGENT INSTALL
    $Token = Get-AVDToken

    $avdScript = @"
New-Item -ItemType Directory -Path C:\temp\avd -Force | Out-Null
Set-Location C:\temp\avd

Invoke-WebRequest https://go.microsoft.com/fwlink/?linkid=2310011 -OutFile agent.msi
Invoke-WebRequest https://go.microsoft.com/fwlink/?linkid=2311028 -OutFile boot.msi

Start-Process msiexec.exe -ArgumentList "/i C:\temp\avd\boot.msi /qn /norestart /l*v C:\temp\boot.log" -Wait -NoNewWindow
Start-Process msiexec.exe -ArgumentList "/i C:\temp\avd\agent.msi /qn /norestart REGISTRATIONTOKEN=$Token /l*v C:\temp\agent.log" -Wait -NoNewWindow
"@

    Write-Output "Installing AVD agent on $VMName..."
    Set-AzVMExtension `
        -ResourceGroupName  $ResourceGroup `
        -VMName             $VMName `
        -Location           $Location `
        -Name               "InstallAVD" `
        -Publisher          "Microsoft.Compute" `
        -ExtensionType      "CustomScriptExtension" `
        -TypeHandlerVersion "1.10" `
        -Settings @{
            commandToExecute = "powershell -ExecutionPolicy Bypass -EncodedCommand $([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($avdScript)))"
        } | Out-Null

    $avdComplete = $false
    $avdAttempts = 0

    do {
        Start-Sleep 15
        $avdAttempts++

        $avdStatus = Get-AzVMExtension `
            -ResourceGroupName $ResourceGroup `
            -VMName            $VMName `
            -Name              "InstallAVD" `
            -Status            `
            -ErrorAction SilentlyContinue

        $avdState = $avdStatus.ProvisioningState
        Write-Output "InstallAVD state: $avdState"

        if ($avdState -eq "Succeeded") { $avdComplete = $true }
        elseif ($avdState -eq "Failed") { throw "InstallAVD extension failed on $VMName." }

    } while (-not $avdComplete -and $avdAttempts -lt 60)

    if (-not $avdComplete) {
        throw "InstallAVD extension timed out on $VMName."
    }

    Write-Output "AVD agent installed successfully on $VMName"

    # =========================
    # MONITORING SETUP (non-blocking)
    # Enables system-assigned identity, installs Azure Monitor Agent
    # and creates the DCR association for AVD Insights.
    # Failure logs a warning but does not block the rotation.
    # Skipped if DCRId is not configured.
    # =========================
    if ($DCRId) {
        try {
            Write-Output "Enabling system-assigned identity on $VMName..."
            $vm = Get-AzVM -ResourceGroupName $ResourceGroup -Name $VMName
            $vm.Identity = New-Object Microsoft.Azure.Management.Compute.Models.VirtualMachineIdentity
            $vm.Identity.Type = "SystemAssigned"
            Update-AzVM -ResourceGroupName $ResourceGroup -VM $vm | Out-Null
            Write-Output "System-assigned identity enabled on $VMName"

            Write-Output "Installing Azure Monitor Agent on $VMName..."
            Set-AzVMExtension `
                -ResourceGroupName  $ResourceGroup `
                -VMName             $VMName `
                -Location           $Location `
                -Name               "AzureMonitorWindowsAgent" `
                -Publisher          "Microsoft.Azure.Monitor" `
                -ExtensionType      "AzureMonitorWindowsAgent" `
                -TypeHandlerVersion "1.0" `
                -EnableAutomaticUpgrade $true | Out-Null

            $amaComplete = $false
            $amaAttempts = 0
            do {
                Start-Sleep 15
                $amaAttempts++
                $amaStatus = Get-AzVMExtension `
                    -ResourceGroupName $ResourceGroup `
                    -VMName            $VMName `
                    -Name              "AzureMonitorWindowsAgent" `
                    -Status            `
                    -ErrorAction SilentlyContinue
                $amaState = $amaStatus.ProvisioningState
                Write-Output "AzureMonitorWindowsAgent state: $amaState"
                if ($amaState -eq "Succeeded") { $amaComplete = $true }
                elseif ($amaState -eq "Failed") { throw "AzureMonitorWindowsAgent extension failed on $VMName." }
            } while (-not $amaComplete -and $amaAttempts -lt 40)

            if (-not $amaComplete) {
                throw "AzureMonitorWindowsAgent extension timed out on $VMName."
            }

            Write-Output "Azure Monitor Agent installed on $VMName"

            Write-Output "Creating DCR association for $VMName..."
            $vmResource = Get-AzVM -ResourceGroupName $ResourceGroup -Name $VMName
            New-AzDataCollectionRuleAssociation `
                -TargetResourceId    $vmResource.Id `
                -AssociationName     "dcr-association-$VMName" `
                -RuleId              $DCRId | Out-Null
            Write-Output "DCR association created for $VMName"
        }
        catch {
            Write-Output "WARNING: Monitoring setup failed for $VMName — $($_.Exception.Message). Host will still be added to pool. Investigate manually."
        }
    }
    else {
        Write-Output "SKIP: DCRId not configured — skipping monitoring setup for $VMName"
    }

    # HEALTH VALIDATION
    Confirm-HostHealthy -VMName $VMName -SessionHostFQDN $NewSessionHostFQDN

    Write-Output "--- $VMName rebuild complete ---"
}

# =========================
# SESSION HOSTS — FIRST PASS
# Hosts are rebuilt $MaxConcurrent at a time. Each batch must fully
# complete (and pass health checks) before the next batch is drained,
# so the pool never drops below $MinAvailableHosts.
# =========================
$SessionHosts = Get-AzWvdSessionHost `
    -ResourceGroupName $ResourceGroup `
    -HostPoolName      $HostPoolName

if ($TestMode) {
    $SessionHosts = $SessionHosts | Select-Object -First 1
    Write-Output "TEST MODE — processing one host only"
}

$SkippedHosts = @()
$FailedHosts  = @()

# Tracks how many times each host has been re-queued due to capacity
# pressure. Keyed by SessionHostName.
$RequeueCount = @{}

# Separate shutdown hosts from active hosts. Hosts sitting in Shutdown or
# Unavailable status have been deallocated (e.g. by a scaling plan) and
# have no sessions to drain, so they're processed in their own pass
# below without a capacity check.
$ShutdownHosts = $SessionHosts | Where-Object { $_.Status -eq "Shutdown" -or $_.Status -eq "Unavailable" }
$ActiveHosts   = $SessionHosts | Where-Object { $_.Status -ne "Shutdown" -and $_.Status -ne "Unavailable" }

# =========================
# SHUTDOWN HOSTS PASS (no capacity check needed) — runs FIRST
# These hosts are deallocated and carry no sessions, so they're rebuilt
# directly without a capacity check. This must run before the
# active-hosts loop below: if most of the pool is deallocated, the
# capacity check for the remaining active host(s) could never pass on
# its own — draining them would take availableCount below
# $MinAvailableHosts with nothing else to fall back on. Rebuilding the
# shutdown hosts first brings availableCount comfortably above the
# floor before any active host ever needs to drain.
# =========================
if ($ShutdownHosts.Count -gt 0) {
    Write-Output "=== Shutdown hosts pass: $($ShutdownHosts.Count) host(s) ==="

    foreach ($SessionHost in $ShutdownHosts) {
        $SessionHostName = ($SessionHost.Name -split "/")[-1]
        $OldVMName       = ($SessionHostName -split "\.")[0]
        $VMName          = ($OldVMName -replace '-\d+$', "-$NextNumber")
        $NextNumber++

        Write-Output "Processing shutdown host $OldVMName -> $VMName"

        try {
            Invoke-HostRebuild -OldVMName $OldVMName -VMName $VMName -SessionHostName $SessionHostName
        }
        catch {
            Write-Output "ERROR rebuilding $OldVMName`: $($_.Exception.Message)"
            $FailedHosts += [PSCustomObject]@{ OldVMName = $OldVMName; VMName = $VMName; Error = $_.Exception.Message }
        }
    }
}

# Build a queue of active hosts to process
$Queue = [System.Collections.Generic.Queue[object]]::new()
foreach ($sh in $ActiveHosts) {
    $Queue.Enqueue($sh)
}

$loopGuard      = 0
$lastProgressAt = Get-Date

while ($Queue.Count -gt 0 -and $loopGuard -lt 500) {
    $loopGuard++

    # Check current available capacity before draining a batch
    $currentHosts   = Get-AzWvdSessionHost -ResourceGroupName $ResourceGroup -HostPoolName $HostPoolName
    $availableCount = @($currentHosts | Where-Object { $_.Status -eq "Available" }).Count

    Write-Output "Available hosts before batch: $availableCount (minimum required: $MinAvailableHosts)"

    # Take up to $MaxConcurrent hosts from the queue, but never drain
    # more than (available - minimum) so the floor is always respected.
    # Gate on drainable capacity itself (not a raw availableCount vs
    # minimum comparison) — this correctly pauses when available sits
    # exactly at the floor (canDrain = 0) instead of spinning with
    # empty batches.
    $canDrain = [Math]::Min($MaxConcurrent, $availableCount - $MinAvailableHosts)

    if ($canDrain -le 0) {
        $stuckMinutes = ((Get-Date) - $lastProgressAt).TotalMinutes
        Write-Output "WARNING: No drainable capacity right now (available=$availableCount, minimum required=$MinAvailableHosts). No progress for $([Math]::Round($stuckMinutes, 1)) minute(s). Pausing 60s before retrying..."

        if ($stuckMinutes -ge $NoProgressTimeoutMinutes) {
            throw "Capacity never recovered above the minimum ($MinAvailableHosts) for $NoProgressTimeoutMinutes minutes — $($Queue.Count) host(s) still queued. This is not a transient dip; something external (most likely a scaling plan reclaiming hosts as fast as they're rebuilt, or a misconfigured `$MinAvailableHosts) is blocking progress. Aborting instead of retrying indefinitely — investigate before re-running."
        }

        Start-Sleep 60
        continue
    }

    $lastProgressAt = Get-Date
    $batch = @()

    while ($batch.Count -lt $canDrain -and $Queue.Count -gt 0) {
        $batch += $Queue.Dequeue()
    }

    Write-Output "Processing batch of $($batch.Count) host(s)..."

    foreach ($SessionHost in $batch) {

        $SessionHostName = ($SessionHost.Name -split "/")[-1]
        $OldVMName       = ($SessionHostName -split "\.")[0]
        $VMName          = ($OldVMName -replace '-\d+$', "-$NextNumber")
        $NextNumber++

        Write-Output "Processing $OldVMName -> $VMName"

        # DRAIN
        Update-AzWvdSessionHost `
            -ResourceGroupName $ResourceGroup `
            -HostPoolName      $HostPoolName `
            -Name              $SessionHostName `
            -AllowNewSession:$false

        $sessions = Get-AzWvdUserSession `
            -ResourceGroupName $ResourceGroup `
            -HostPoolName      $HostPoolName `
            -SessionHostName   $SessionHostName `
            -ErrorAction SilentlyContinue

        $count = @($sessions).Count
        Write-Output "$OldVMName active sessions: $count"

        if ($count -gt 0) {
            Write-Output "Deferring $OldVMName — active sessions present"
            $SkippedHosts += [PSCustomObject]@{
                SessionHost     = $SessionHost
                SessionHostName = $SessionHostName
                OldVMName       = $OldVMName
                VMName          = $VMName
            }
            continue
        }

        # Re-check available count after drain in case another host's status
        # changed between the batch-level check and now
        $postDrainHosts     = Get-AzWvdSessionHost -ResourceGroupName $ResourceGroup -HostPoolName $HostPoolName
        $postDrainAvailable = @($postDrainHosts | Where-Object { $_.Status -eq "Available" }).Count

        if ($postDrainAvailable -lt $MinAvailableHosts) {
            $RequeueCount[$SessionHostName] = ($RequeueCount[$SessionHostName] ?? 0) + 1
            $attempts = $RequeueCount[$SessionHostName]

            if ($attempts -ge $MaxRequeues) {
                Write-Output "GIVING UP on $OldVMName — re-queued $attempts time(s) and capacity never recovered. Marking as failed and re-enabling new sessions."
                Update-AzWvdSessionHost `
                    -ResourceGroupName $ResourceGroup `
                    -HostPoolName      $HostPoolName `
                    -Name              $SessionHostName `
                    -AllowNewSession:$true
                $FailedHosts += [PSCustomObject]@{
                    OldVMName = $OldVMName
                    VMName    = $VMName
                    Error     = "Abandoned after $attempts re-queues — available host count never recovered above minimum ($MinAvailableHosts)"
                }
            }
            else {
                Write-Output "DEFERRING $OldVMName — available host count dropped to $postDrainAvailable after drain (attempt $attempts/$MaxRequeues). Re-enabling new sessions and re-queuing."
                Update-AzWvdSessionHost `
                    -ResourceGroupName $ResourceGroup `
                    -HostPoolName      $HostPoolName `
                    -Name              $SessionHostName `
                    -AllowNewSession:$true
                $Queue.Enqueue($SessionHost)
            }
            continue
        }

        try {
            Invoke-HostRebuild -OldVMName $OldVMName -VMName $VMName -SessionHostName $SessionHostName
        }
        catch {
            Write-Output "ERROR rebuilding $OldVMName`: $($_.Exception.Message)"
            $FailedHosts += [PSCustomObject]@{ OldVMName = $OldVMName; VMName = $VMName; Error = $_.Exception.Message }
        }
    }
}

# Safety net: if the loop guard was hit before the queue emptied, don't
# let those hosts vanish silently — surface them as failures so the
# summary reflects reality.
if ($Queue.Count -gt 0) {
    Write-Output "WARNING: Loop guard reached with $($Queue.Count) host(s) still queued — capacity never recovered enough to process them."
    foreach ($SessionHost in $Queue) {
        $SessionHostName = ($SessionHost.Name -split "/")[-1]
        $OldVMName       = ($SessionHostName -split "\.")[0]
        $FailedHosts += [PSCustomObject]@{
            OldVMName = $OldVMName
            VMName    = "n/a"
            Error     = "Never processed — loop guard (500 iterations) reached while waiting for drainable capacity"
        }
    }
}

# =========================
# SESSION HOSTS — SECOND PASS (previously skipped)
# =========================
if ($SkippedHosts.Count -gt 0) {

    Write-Output "=== Second pass: $($SkippedHosts.Count) deferred host(s) ==="

    foreach ($entry in $SkippedHosts) {

        $sessions = Get-AzWvdUserSession `
            -ResourceGroupName $ResourceGroup `
            -HostPoolName      $HostPoolName `
            -SessionHostName   $entry.SessionHostName `
            -ErrorAction SilentlyContinue

        $count = @($sessions).Count
        Write-Output "Second pass $($entry.OldVMName) active sessions: $count"

        if ($count -gt 0) {
            Write-Output "Still skipping $($entry.OldVMName) — active sessions still present. Host remains in drain mode."
            $FailedHosts += [PSCustomObject]@{
                OldVMName = $entry.OldVMName
                VMName    = $entry.VMName
                Error     = "Skipped both passes — active sessions present"
            }
            continue
        }

        try {
            Invoke-HostRebuild -OldVMName $entry.OldVMName -VMName $entry.VMName -SessionHostName $entry.SessionHostName
        }
        catch {
            Write-Output "ERROR rebuilding $($entry.OldVMName)`: $($_.Exception.Message)"
            $FailedHosts += [PSCustomObject]@{
                OldVMName = $entry.OldVMName
                VMName    = $entry.VMName
                Error     = $_.Exception.Message
            }
        }
    }
}

# =========================
# SUMMARY
# =========================
Write-Output ""
Write-Output "=== RUN SUMMARY ==="

if ($FailedHosts.Count -eq 0) {
    Write-Output "All hosts rebuilt successfully."
}
else {
    Write-Output "The following hosts require attention:"
    foreach ($f in $FailedHosts) {
        Write-Output "  $($f.OldVMName) -> $($f.VMName): $($f.Error)"
    }
    # Surface as a non-zero exit so Azure Automation marks the job as failed
    throw "One or more hosts failed to rebuild. See output above for details."
}