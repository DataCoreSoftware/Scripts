# *****************************************************************************
# Copyright ©2009-2026 DataCore Software Corporation. All rights reserved.
# *****************************************************************************
[CmdletBinding(DefaultParameterSetName = 'Interactive')]
param(
    # Interactive (default): show menu
    [Parameter(ParameterSetName = 'Interactive')]
    [switch]$Interactive,

    # Non-interactive: run one action automatically
    [Parameter(ParameterSetName = 'NonInteractive', Mandatory = $true)]
    [switch]$NonInteractive,

    # What to do in NonInteractive mode
    [Parameter(ParameterSetName = 'NonInteractive', Mandatory = $true)]
    [ValidateSet('Apply','Audit','Backup','Restore')]
    [string]$ActionToRun,

    [Parameter(ParameterSetName = 'NonInteractive', Mandatory = $true)]
    [string]$LocalRepositoryPath,

    # How to pick the profile for Apply/Audit/Backup
    [Parameter(ParameterSetName = 'NonInteractive')]
    [ValidateSet('Auto','DCS-WS2016','DCS-WS2019','DCS-WS2022','DCS-WS2025','WH-WS2019','WH-WS2025')]
    [string]$OsHardeningProfile = 'Auto'
,

    # Restore: backup CSV path or filename (filename is resolved under backups\)
    [Parameter(ParameterSetName = 'NonInteractive')]
    [Alias('RestoreFile','BackupFile','BackupPath')]
    [string]$RestoreBackupFile
)

function New-RunTimestamp {
    return (Get-Date -Format 'yyyyMMdd_HHmmss_fff')
}

function Get-InstalledHardeningKittyVersion {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $psd1Path = Join-Path $Path "HardeningKitty.psd1"
    if (-not (Test-Path $psd1Path)) { return $null }

    try {
        return [string](Import-PowerShellDataFile -Path $psd1Path -ErrorAction Stop).ModuleVersion
    }
    catch {
        return $null
    }
}

function Get-HardeningKitty {
    param(
        [Parameter(Mandatory = $true)]
        [string]$DestinationPath,

        # Optional override. If not provided, the version is read from settings.json
        [string]$Version,

        # Optional settings path. If not provided, it tries "$PSScriptRoot\settings.json"
        [string]$SettingsPath
    )

    $psm1Path = Join-Path $DestinationPath "HardeningKitty.psm1"

    if ([string]::IsNullOrWhiteSpace($SettingsPath)) {
        $SettingsPath = Join-Path $PSScriptRoot "settings.json"
    }

    if (-not (Test-Path $SettingsPath)) {
        throw "settings.json not found at: $SettingsPath"
    }

    $settings = Get-Content -Path $SettingsPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop

    if (-not $settings.hardeningKitty) { throw "Missing 'hardeningKitty' section in settings.json." }
    if (-not $settings.hardeningKitty.github) { throw "Missing 'hardeningKitty.github' section in settings.json." }

    $owner     = [string]$settings.hardeningKitty.github.owner
    $repo      = [string]$settings.hardeningKitty.github.repo
    $tagFormat = [string]$settings.hardeningKitty.tagFormat
    $userAgent = [string]$settings.hardeningKitty.http.userAgent

    if ([string]::IsNullOrWhiteSpace($owner)) { throw "hardeningKitty.github.owner is empty." }
    if ([string]::IsNullOrWhiteSpace($repo)) { throw "hardeningKitty.github.repo is empty." }
    if ([string]::IsNullOrWhiteSpace($tagFormat)) { throw "hardeningKitty.tagFormat is empty." }
    if ([string]::IsNullOrWhiteSpace($userAgent)) { $userAgent = "DataCore-Hardening" }

    if ([string]::IsNullOrWhiteSpace($Version)) {
        $Version = [string]$settings.hardeningKitty.version
    }
    if ([string]::IsNullOrWhiteSpace($Version)) { throw "HardeningKitty version is not set (param Version or settings.json hardeningKitty.version)." }

    $installedVersion = Get-InstalledHardeningKittyVersion -Path $DestinationPath
    $isInstalled = Test-Path $psm1Path
    if ($isInstalled -and $installedVersion -eq $Version) { return }

    Write-Host ""
    if ($isInstalled) {
        $installedLabel = if ($installedVersion) { $installedVersion } else { "of unknown version" }
        Write-Host "HardeningKitty $installedLabel is installed, but version $Version is required. Downloading version $Version from $owner/$repo..." -ForegroundColor Yellow
    }
    else {
        Write-Host "HardeningKitty was not found. Downloading version $Version from $owner/$repo..." -ForegroundColor Yellow
    }

    # Download next to the installed module and replace it only once the new version is complete,
    # so a failed download (e.g. offline) leaves the installed module usable
    $stagingPath = "$DestinationPath.download"

    try {
        if (Test-Path $stagingPath) {
            Remove-Item -Path $stagingPath -Recurse -Force -ErrorAction Stop
        }
        New-Item -Path $stagingPath -ItemType Directory -Force | Out-Null

        $tag = $tagFormat.Replace("{version}", $Version)
        $headers = @{ "User-Agent" = $userAgent }
        $zipFile = Join-Path $stagingPath "HardeningKitty_$Version.zip"

        # Force TLS 1.2 for GitHub compatibility (required on Server 2016)
        $previousSecurityProtocol = [Net.ServicePointManager]::SecurityProtocol
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

        try {
            $releaseApi = "https://api.github.com/repos/$owner/$repo/releases/tags/$tag"
            $release = (Invoke-WebRequest -Uri $releaseApi -Headers $headers -UseBasicParsing -ErrorAction Stop).Content | ConvertFrom-Json -ErrorAction Stop

            $zipUrl  = $release.zipball_url
            if ([string]::IsNullOrWhiteSpace($zipUrl)) { throw "Release metadata did not include zipball_url for tag '$tag' in $owner/$repo." }

            Invoke-WebRequest -Uri $zipUrl -Headers $headers -OutFile $zipFile -UseBasicParsing -ErrorAction Stop
        }
        finally {
            # Restore previous TLS settings
            [Net.ServicePointManager]::SecurityProtocol = $previousSecurityProtocol
        }

        $tmpPath = Join-Path $stagingPath "_tmp"
        Expand-Archive -Path $zipFile -DestinationPath $tmpPath -Force -ErrorAction Stop

        $topFolder = Get-ChildItem -Path $tmpPath -Directory | Select-Object -First 1
        if (-not $topFolder) { throw "HardeningKitty extraction failed." }

        if (-not (Test-Path (Join-Path $topFolder.FullName "HardeningKitty.psm1"))) {
            throw "HardeningKitty.psm1 not found after download."
        }

        if (Test-Path $DestinationPath) {
            Remove-Item -Path $DestinationPath -Recurse -Force -ErrorAction Stop
        }
        Move-Item -Path $topFolder.FullName -Destination $DestinationPath -ErrorAction Stop
    }
    catch {
        if (-not (Test-Path $psm1Path)) { throw }

        Write-Host "Could not download HardeningKitty $($Version): $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "Continuing with the installed HardeningKitty $installedLabel." -ForegroundColor Yellow
    }
    finally {
        Remove-Item -Path $stagingPath -Recurse -Force -ErrorAction SilentlyContinue
    }
}
function Initialize-HardeningKitty {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Context
    )

    try {
        Get-HardeningKitty -DestinationPath $Context.HKPath -SettingsPath (Join-Path $Context.RepoPath "settings.json")

        $hkModulePath = Join-Path $Context.HKPath "HardeningKitty.psm1"
        if (-not (Test-Path $hkModulePath)) {
            throw "HardeningKitty.psm1 not found at: $hkModulePath"
        }

        Import-Module $hkModulePath -Force -ErrorAction Stop
    }
    catch {
        Write-Host "HardeningKitty initialization failed." -ForegroundColor Red
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
        throw
    }
}

function Invoke-HardeningKittyGuarded {
    # Returns $true when HardeningKitty ran to the end, $false when it stopped early
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Parameters
    )

    # The DataCore lists are not in HardeningKitty's signed list manifest. HardeningKitty 0.9.4+
    # refuses to apply such lists unless -AllowCustomList is set; older versions lack the parameter.
    if ($Parameters.Mode -eq 'HailMary' -and (Get-Command Invoke-HardeningKitty).Parameters.ContainsKey('AllowCustomList')) {
        $Parameters.AllowCustomList = $true
    }

    # HardeningKitty stops on fatal errors with 'break'/'continue', which would otherwise silently
    # end the caller's loop. The single-pass loop catches them so the caller can report the failure.
    $completed = $false
    do {
        Invoke-HardeningKitty @Parameters | Out-Null
        $completed = $true
    } while ($false)

    return $completed
}

function Write-SkippedFindings {
    # Shows the rows left out by Get-ApplicableFindingList and records them in the HardeningKitty log
    param(
        [string[]]$Skipped,

        [Parameter(Mandatory = $true)]
        [string]$LogFile
    )

    foreach ($line in @($Skipped)) {
        if (-not $line) { continue }
        Write-Host "Skipped (not applicable): $line" -ForegroundColor Yellow
        Add-Content -Path $LogFile -Value "[-] Skipped (not applicable): $line" -ErrorAction SilentlyContinue
    }
}

function Get-FailedSettingCount {
    # Returns the number of settings HardeningKitty reported as failed, or $null when there is no report
    param(
        [Parameter(Mandatory = $true)]
        [string]$ReportFile
    )

    if (-not (Test-Path $ReportFile)) { return $null }

    return @(Import-Csv -Path $ReportFile | Where-Object { $_.TestResult -eq 'Failed' }).Count
}

# Groups that only exist when a role is installed. A user right that names one of them cannot be
# applied (secedit rejects the unknown account) or audited meaningfully without that role.
$script:RoleScopedPrincipals = @(
    @{ Name = 'NT VIRTUAL MACHINE\Virtual Machines'; Sid = 'S-1-5-83-0'; Role = 'Hyper-V' }
    @{ Name = 'NT AUTHORITY\EXCHANGE SERVERS'; Sid = $null; Role = 'Exchange' }
)

function Test-PrincipalExists {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Principal
    )

    try {
        if ($Principal.Sid) {
            [void]([System.Security.Principal.SecurityIdentifier]$Principal.Sid).Translate([System.Security.Principal.NTAccount])
        }
        else {
            [void]([System.Security.Principal.NTAccount]$Principal.Name).Translate([System.Security.Principal.SecurityIdentifier])
        }
        return $true
    }
    catch {
        return $false
    }
}

function Add-SeceditSidPrefix {
    # Returns a user right value with secedit's "*" in front of each SID, so secedit uses the SID as it is.
    # Without it, HardeningKitty passes a SID whose account name cannot be looked up (such as
    # RESTRICTED SERVICES\PrintSpoolerService on WS2025) to secedit as an unknown account name.
    param([string]$Value)

    return (@($Value -split ';' | ForEach-Object {
        $principal = $_.Trim()
        if ($principal -match '^S-1-\d+(-\d+)+$') { "*$principal" } else { $principal }
    }) -join ';')
}

function Get-ApplicableFindingList {
    # Returns the finding list to hand to HardeningKitty: the list itself, or a temporary copy that
    # - leaves out the user rights rows that name a role-specific group missing on this server
    #   (Skipped lists those rows);
    # - with -ForApply, writes SIDs in user rights with secedit's "*" prefix (Add-SeceditSidPrefix).
    #   Audit needs the list as it is: it compares the plain SIDs with what secedit exports.
    param(
        [Parameter(Mandatory = $true)]
        [string]$FindingList,

        [switch]$ForApply
    )

    $result = [pscustomobject]@{ Path = $FindingList; Skipped = @(); IsTemporary = $false }

    $missing = @($script:RoleScopedPrincipals | Where-Object { -not (Test-PrincipalExists -Principal $_) })
    $changed = $false

    $kept = New-Object System.Collections.ArrayList
    foreach ($row in (Import-Csv -Path $FindingList)) {
        $principals = @(([string]$row.RecommendedValue) -split ';' | ForEach-Object { $_.Trim() })
        $absent = if ($row.Method -eq 'accesschk') { $missing | Where-Object { $principals -contains $_.Name } | Select-Object -First 1 }
        if ($absent) {
            $result.Skipped += "ID $($row.ID), $($row.Name): $($absent.Name) does not exist on this server ($($absent.Role) is not installed)"
            continue
        }
        if ($ForApply -and $row.Method -eq 'accesschk' -and $row.RecommendedValue) {
            $prefixed = Add-SeceditSidPrefix -Value $row.RecommendedValue
            if ($prefixed -ne $row.RecommendedValue) { $row.RecommendedValue = $prefixed; $changed = $true }
        }
        [void]$kept.Add($row)
    }

    if ($result.Skipped.Count -gt 0 -or $changed) {
        $result.Path = Join-Path ([System.IO.Path]::GetTempPath()) ("DcsHardening_{0}_{1}" -f [System.IO.Path]::GetRandomFileName(), (Split-Path $FindingList -Leaf))
        $kept | Export-Csv -Path $result.Path -NoTypeInformation -Encoding UTF8
        $result.IsTemporary = $true
    }

    return $result
}

# Account policy values that HardeningKitty records in a backup as the words "net accounts" prints,
# mapped to what "net accounts" accepts when the backup is restored.
$script:AccountPolicyWords = @{
    'Length of password history maintained|None'          = '0'
    'Account lockout threshold|Never'                      = '0'
    'Maximum password age|Unlimited'                       = 'UNLIMITED'
    'Force user logoff how long after time expires|Never'  = 'NO'
}

function ConvertTo-RestorableBackup {
    # Returns the path of a temporary copy of a backup that HardeningKitty 0.9.0 can restore:
    # - account policy words such as "None" become values "net accounts" accepts;
    # - SIDs in user rights get secedit's "*" prefix, so secedit does not have to look them up by name
    #   (a SID with no resolvable name was otherwise passed on as an unknown account and rejected);
    # - firewall rules that did not exist when the backup was taken are left out, because HardeningKitty
    #   would create them (Get-FirewallRulesMissingFromBackup lists them so Restore can remove them).
    # The caller removes the copy.
    param(
        [Parameter(Mandatory = $true)]
        [string]$BackupFile
    )

    $rows = @(Import-Csv -Path $BackupFile | Where-Object { -not ($_.Method -eq 'FirewallRule' -and [string]::IsNullOrWhiteSpace($_.RecommendedValue)) })
    foreach ($row in $rows) {
        if ($row.Method -eq 'accountpolicy') {
            $key = "$($row.Name)|$(([string]$row.RecommendedValue).Trim())"
            $match = $script:AccountPolicyWords.Keys | Where-Object { $_ -ieq $key } | Select-Object -First 1
            if ($match) { $row.RecommendedValue = $script:AccountPolicyWords[$match] }
        }
        elseif ($row.Method -eq 'accesschk' -and $row.RecommendedValue) {
            $row.RecommendedValue = Add-SeceditSidPrefix -Value $row.RecommendedValue
        }
    }

    $copy = Join-Path ([System.IO.Path]::GetTempPath()) ("DcsHardening_{0}_{1}" -f [System.IO.Path]::GetRandomFileName(), (Split-Path $BackupFile -Leaf))
    $rows | Export-Csv -Path $copy -NoTypeInformation -Encoding UTF8
    return $copy
}

function Invoke-RestoreFromBackup {
    # Restores a backup created by Invoke-Backup. Returns $null on success, otherwise what failed.
    param(
        [Parameter(Mandatory = $true)]
        [string]$BackupFile,

        [Parameter(Mandatory = $true)]
        [string]$LogFile,

        [Parameter(Mandatory = $true)]
        [string]$ReportFile
    )

    $restorable = ConvertTo-RestorableBackup -BackupFile $BackupFile
    try {
        $applyError = Invoke-HardeningKittyApply -FindingList $restorable -LogFile $LogFile -ReportFile $ReportFile
    }
    finally {
        Remove-Item -Path $restorable -Force -ErrorAction SilentlyContinue
    }

    $removeErrors = @(Remove-FirewallRulesMissingFromBackup -BackupFile $BackupFile -LogFile $LogFile)

    $errors = @(@($applyError) + $removeErrors | Where-Object { $_ })
    if ($errors.Count -eq 0) { return $null }
    return ($errors -join '; ')
}

function Get-FirewallRulesMissingFromBackup {
    # Returns the display names of the firewall rules a backup records as not existing (empty value)
    param(
        [Parameter(Mandatory = $true)]
        [string]$BackupFile
    )

    return @(Import-Csv -Path $BackupFile |
        Where-Object { $_.Method -eq 'FirewallRule' -and [string]::IsNullOrWhiteSpace($_.RecommendedValue) } |
        ForEach-Object { $_.Name })
}

function Write-RestartNotice {
    # HardeningKitty writes policies such as Windows Firewall straight to the registry; Windows only
    # applies some of them at the next start.
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Apply', 'Restore')]
        [string]$Action
    )

    $message = if ($Action -eq 'Apply') { 'Restart the server to finish applying the hardening.' } else { 'Restart the server to finish restoring the backup.' }
    Write-Host ""
    Write-Host $message -ForegroundColor Yellow
}

$script:FirewallRuleRemovalTaskName = 'DcsHardening - Remove firewall rules at startup'
$script:FirewallRuleRemovalScript = Join-Path $env:ProgramData 'DataCore\OsHardening\Remove-FirewallRulesAtStartup.ps1'

function Test-FirewallEnforced {
    # $true when Windows Firewall is currently on for any profile (or the state cannot be read)
    try {
        return @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | Where-Object { [string]$_.Enabled -eq 'True' }).Count -gt 0
    }
    catch {
        return $true
    }
}

function Register-FirewallRuleRemovalAtStartup {
    # Schedules a one-time task that removes the given firewall rules at the next start, then deletes itself
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$DisplayNames
    )

    $quoted = ($DisplayNames | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ', '
    $taskName = $script:FirewallRuleRemovalTaskName.Replace("'", "''")
    $content = @(
        '# Created by DcsHardeningTool.ps1 Restore: removes the DataCore firewall rules at startup, then this task.'
        "foreach (`$name in @($quoted)) { Get-NetFirewallRule -DisplayName `$name -ErrorAction SilentlyContinue | Remove-NetFirewallRule }"
        "Unregister-ScheduledTask -TaskName '$taskName' -Confirm:`$false"
        'Remove-Item -LiteralPath $PSCommandPath -Force'
    )
    New-Item -ItemType Directory -Force -Path (Split-Path $script:FirewallRuleRemovalScript) | Out-Null
    Set-Content -Path $script:FirewallRuleRemovalScript -Value $content -Encoding UTF8 -ErrorAction Stop

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$($script:FirewallRuleRemovalScript)`""
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $script:FirewallRuleRemovalTaskName -Action $action -Trigger (New-ScheduledTaskTrigger -AtStartup) `
        -Principal $principal -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10)) -Force -ErrorAction Stop | Out-Null
}

function Unregister-FirewallRuleRemovalAtStartup {
    # Cancels a removal scheduled by Register-FirewallRuleRemovalAtStartup
    if (-not (Get-ScheduledTask -TaskName $script:FirewallRuleRemovalTaskName -ErrorAction SilentlyContinue)) { return }

    Unregister-ScheduledTask -TaskName $script:FirewallRuleRemovalTaskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $script:FirewallRuleRemovalScript -Force -ErrorAction SilentlyContinue
}

function Remove-FirewallRulesMissingFromBackup {
    # Removes the firewall rules that did not exist when the backup was taken, so Restore returns the
    # firewall to that state. Returns a description of each rule that could not be removed.
    # While Windows Firewall is on, the rules are removed at the next start instead: Restore's firewall
    # settings only take effect then, and removing the rules now would block remote management (WMI, SMB)
    # until the restart.
    param(
        [Parameter(Mandatory = $true)]
        [string]$BackupFile,

        [Parameter(Mandatory = $true)]
        [string]$LogFile
    )

    $names = @(Get-FirewallRulesMissingFromBackup -BackupFile $BackupFile |
        Where-Object { @(Get-NetFirewallRule -DisplayName $_ -ErrorAction SilentlyContinue).Count -gt 0 })
    if ($names.Count -eq 0) { return }

    if (Test-FirewallEnforced) {
        try {
            Register-FirewallRuleRemovalAtStartup -DisplayNames $names
            foreach ($name in $names) {
                $message = "[+] Firewall rule `"$name`" will be removed when the server restarts"
                Write-Host $message.Substring(4) -ForegroundColor Green
                Add-Content -Path $LogFile -Value $message -ErrorAction SilentlyContinue
            }
        }
        catch {
            $message = "[-] Could not schedule the removal of the DataCore firewall rules: $($_.Exception.Message)"
            Write-Host $message.Substring(4) -ForegroundColor Red
            Add-Content -Path $LogFile -Value $message -ErrorAction SilentlyContinue
            $ruleList = ($names | ForEach-Object { '"' + $_ + '"' }) -join ', '
            "firewall rules $ruleList were not scheduled for removal"
        }
        return
    }

    foreach ($name in $names) {
        $rules = @(Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)
        try {
            $rules | Remove-NetFirewallRule -ErrorAction Stop
            $message = "[+] Removed firewall rule `"$name`" (it did not exist when the backup was taken)"
            Write-Host $message.Substring(4) -ForegroundColor Green
        }
        catch {
            $message = "[-] Could not remove firewall rule `"$name`": $($_.Exception.Message)"
            Write-Host $message.Substring(4) -ForegroundColor Red
            "firewall rule `"$name`" was not removed"
        }
        Add-Content -Path $LogFile -Value $message -ErrorAction SilentlyContinue
    }
}

function Invoke-HardeningKittyApply {
    # Applies a finding list or backup with HardeningKitty (HailMary) and writes its log and report.
    # Returns $null when every setting was applied, otherwise a description of what failed.
    # Rows that cannot apply on this server (see Get-ApplicableFindingList) are reported as skipped, not failed.
    param(
        [Parameter(Mandatory = $true)]
        [string]$FindingList,

        [Parameter(Mandatory = $true)]
        [string]$LogFile,

        [Parameter(Mandatory = $true)]
        [string]$ReportFile
    )

    $applicable = Get-ApplicableFindingList -FindingList $FindingList -ForApply
    try {
        $completed = Invoke-HardeningKittyGuarded -Parameters @{
            Mode                   = 'HailMary'
            SkipMachineInformation = $true
            SkipRestorePoint       = $true
            FileFindingList        = $applicable.Path
            Log                    = $true
            LogFile                = $LogFile
            Report                 = $true
            ReportFile             = $ReportFile
        }
    }
    finally {
        if ($applicable.IsTemporary) { Remove-Item -Path $applicable.Path -Force -ErrorAction SilentlyContinue }
    }

    Write-SkippedFindings -Skipped $applicable.Skipped -LogFile $LogFile

    if (-not $completed) {
        return "HardeningKitty stopped before finishing (see $LogFile)"
    }

    $failedCount = Get-FailedSettingCount -ReportFile $ReportFile
    if ($null -eq $failedCount) {
        return "HardeningKitty did not write a report (see $LogFile)"
    }
    if ($failedCount -gt 0) {
        return "$failedCount settings failed (see $ReportFile)"
    }

    return $null
}

function Get-OsHardeningProfiles {
    param (
        [Parameter(Mandatory = $true)]
        [hashtable]$Context
    )

    $profiles = @()

    $profileFiles = Get-ChildItem -Path $Context.ProfilesPath -Filter "*.json" -File -ErrorAction SilentlyContinue
    if (-not $profileFiles -or $profileFiles.Count -eq 0) {
        return $profiles
    }

    foreach ($file in $profileFiles) {
        try {
            $content = Get-Content $file.FullName -Raw | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            continue;
        }
        $profiles += $content
    }

    return $profiles
}

function Select-OsHardeningProfile {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Context,

        [Parameter(Mandatory = $true)]
        [array]$Profiles
    )

    # Auto-detect based on current OS
    $windowsServerKey = Get-WindowsServerProfileKey

    if($Context.IsInteractive) {
        Write-Host ""
        Write-Host "Select Operating System Hardening Profile:" -ForegroundColor Yellow
        $profilesCandidates = @($Profiles | Where-Object { $_.osKey -eq $windowsServerKey })

        if (-not $profilesCandidates -or $profilesCandidates.Count -eq 0) {
            Write-Host "No matching profiles found for '$windowsServerKey'." -ForegroundColor Red
            return $null
        }

        foreach ($index in 0..($profilesCandidates.Count - 1)) {
            Write-Host "$($index + 1). $($profilesCandidates[$index].displayName)"
        }

        Write-Host ""
        $selectionRaw = Read-Host "Enter the number corresponding to your choice"

        [int]$selection = 0
        if (-not [int]::TryParse($selectionRaw, [ref]$selection)) {
            Write-Host "Invalid input. Enter a number." -ForegroundColor Red
            return $null
        }

        $selectedIndex = $selection - 1
        if ($selectedIndex -lt 0 -or $selectedIndex -ge $profilesCandidates.Count) {
            Write-Host "Invalid selection. Exiting script." -ForegroundColor Red
            return $null
        }

        $selectedProfile = $profilesCandidates[$selectedIndex]
        Write-Host ""
        Write-Host "You selected: $($selectedProfile.displayName)" -ForegroundColor Green
    }
    else{
        if($OsHardeningProfile -eq 'Auto') {
            $profilesCandidates = @($Profiles | Where-Object { $_.osKey -eq $windowsServerKey })

            if(-not $profilesCandidates -or $profilesCandidates.Count -eq 0) {
                Write-Host "No matching profile found for current OS '$windowsServerKey'. Exiting." -ForegroundColor Red
                return $null
            }

            $selectedProfile = $profilesCandidates[0]
            Write-Host "Auto-detected OS profile: $($selectedProfile.displayName)" -ForegroundColor Yellow
        }
        else {
            $profilesCandidates = @($Profiles | Where-Object { $_.profileId -eq $OsHardeningProfile })

            if(-not $profilesCandidates -or $profilesCandidates.Count -eq 0) {
                Write-Host "Specified OS profile '$OsHardeningProfile' not found. Exiting." -ForegroundColor Red
                return $null
            }

            $selectedProfile = $profilesCandidates[0]
            Write-Host "Using specified profile: $($selectedProfile.displayName)" -ForegroundColor Yellow
        }
    }

    return $selectedProfile
}

function Test-ListsAndConfigs {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ListsPath,

        [Parameter(Mandatory = $true)]
        [string[]]$SelectedConfigs
    )

    if (-not (Test-Path $ListsPath)) {
        Write-Host "Lists folder not found: $ListsPath" -ForegroundColor Red
        return $false
    }

    foreach ($config in $SelectedConfigs) {
        $cfgPath = Join-Path $ListsPath $config
        if (-not (Test-Path $cfgPath)) {
            Write-Host "Config file not found: $cfgPath" -ForegroundColor Red
            return $false
        }
    }

    return $true
}

function Invoke-OsHardeningAudit {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Context
    )

    $profiles = Get-OsHardeningProfiles -Context $Context
    if ($profiles.Count -eq 0) {
        Write-Host "No valid OS hardening profiles found in '$($Context.ProfilesPath)'. Either there are no *.json files, the existing files have invalid JSON format, or are missing required properties." -ForegroundColor Red
        return
    }

    $selectedProfile = Select-OsHardeningProfile -Context $Context -Profiles $profiles
    if(-not $selectedProfile) {
        Write-Host "No profile selected. Exiting." -ForegroundColor Red
        return
    }

    $os = $selectedProfile.os
    $SelectedConfigs = [string[]]$selectedProfile.configs
    $listsPath = Join-Path $Context.RepoPath $selectedProfile.listsFolder

    if (-not (Test-ListsAndConfigs -ListsPath $ListsPath -SelectedConfigs $SelectedConfigs)) {
        return
    }

    foreach ($config in $SelectedConfigs) {
        Write-Host ""
        Write-Host "Running Audit for Hardening Configuration $config..." -ForegroundColor Cyan

        if($Context.IsInteractive) {
            Read-Host "Press Enter to continue"
        }

        $configName = [System.IO.Path]::GetFileNameWithoutExtension($config)
        $ts = New-RunTimestamp
        $auditReportFile = "Audit_Report_${os}_${ts}_${configName}.csv"
        $auditLogFile = "Audit_Log_${os}_${ts}_${configName}.log"

        $logFilePath = Join-Path $Context.LogPath $auditLogFile
        $reportFilePath = Join-Path $Context.LogPath $auditReportFile

        $applicable = Get-ApplicableFindingList -FindingList (Join-Path $listsPath $config)
        try {
            Invoke-HardeningKitty -Mode Audit -SkipMachineInformation -FileFindingList $applicable.Path -Log -LogFile $logFilePath -Report -ReportFile $reportFilePath
        }
        finally {
            if ($applicable.IsTemporary) { Remove-Item -Path $applicable.Path -Force -ErrorAction SilentlyContinue }
        }
        Write-SkippedFindings -Skipped $applicable.Skipped -LogFile $logFilePath

        if($Context.IsInteractive) {
            Read-Host "Press Enter to continue"
        }
    }

    Write-Host "OS Hardening Audit Process completed."
}

function Invoke-OsHardeningApplication {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Context
    )

    $profiles = Get-OsHardeningProfiles -Context $Context
    if ($profiles.Count -eq 0) {
        Write-Host "No valid OS hardening profiles found in '$($Context.ProfilesPath)'. Either there are no *.json files, the existing files have invalid JSON format, or are missing required properties." -ForegroundColor Red
        return
    }

    $selectedProfile = Select-OsHardeningProfile -Context $Context -Profiles $profiles
    if(-not $selectedProfile) {
        Write-Host "No profile selected. Exiting." -ForegroundColor Red
        return
    }

    $SelectedConfigs = [string[]]$selectedProfile.configs
    $listsPath = Join-Path $Context.RepoPath $selectedProfile.listsFolder

    if (-not (Test-ListsAndConfigs -ListsPath $ListsPath -SelectedConfigs $SelectedConfigs)) {
        return
    }

    $os = $selectedProfile.os
    $applyErrors = @()

    # A Restore run before the last restart may have scheduled the DataCore firewall rules for removal
    # at startup. Cancel that, or the rules this Apply creates would be removed at the next restart.
    Unregister-FirewallRuleRemovalAtStartup

    foreach ($config in $SelectedConfigs) {
        Write-Host ""
        Write-Host "Applying Hardening Configuration: $config..." -ForegroundColor Cyan

        $configName = [System.IO.Path]::GetFileNameWithoutExtension($config)
        $ts = New-RunTimestamp
        $applyError = Invoke-HardeningKittyApply -FindingList (Join-Path $ListsPath $config) `
            -LogFile (Join-Path $Context.LogPath "Apply_Log_${os}_${ts}_${configName}.log") `
            -ReportFile (Join-Path $Context.LogPath "Apply_Report_${os}_${ts}_${configName}.csv")

        if ($applyError) {
            Write-Host "$($config): $applyError" -ForegroundColor Red
            $applyErrors += "$($config): $applyError"
        }
    }

    Write-RestartNotice -Action 'Apply'

    if ($applyErrors.Count -gt 0) {
        Write-Host ""
        Write-Host "OS Hardening Application Process finished with errors:" -ForegroundColor Red
        $applyErrors | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
        return
    }

    Write-Host "OS Hardening Application Process completed."
}

function Invoke-Backup {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Context
    )

    $profiles = Get-OsHardeningProfiles -Context $Context
    if ($profiles.Count -eq 0) {
        Write-Host "No valid OS hardening profiles found in '$($Context.ProfilesPath)'. Either there are no *.json files, the existing files have invalid JSON format, or are missing required properties." -ForegroundColor Red
        return
    }

    $selectedProfile = Select-OsHardeningProfile -Context $Context -Profiles $profiles
    if(-not $selectedProfile) {
        Write-Host "No profile selected. Exiting." -ForegroundColor Red
        return
    }

    $SelectedConfigs = [string[]]$selectedProfile.configs
    $listsPath = Join-Path $Context.RepoPath $selectedProfile.listsFolder

    if (-not (Test-ListsAndConfigs -ListsPath $listsPath -SelectedConfigs $SelectedConfigs)) {
        return
    }

    Write-Host ""
    Write-Host "Creating backup of current system configuration..." -ForegroundColor Yellow

    if (-not (Test-Path $Context.BackupPath)) {
        New-Item -Path $Context.BackupPath -ItemType Directory -Force | Out-Null
    }

    $ts = New-RunTimestamp
    $backupFile = Join-Path $Context.BackupPath ("Backup_{0}.csv" -f $ts)

    # Back up the current value of every setting in the profile's lists. HardeningKitty appends to the
    # backup file, so one file covers everything that Apply changes and can be restored in one step.
    foreach ($config in $SelectedConfigs) {
        Write-Host "Backing up the settings of $config..." -ForegroundColor Cyan

        $completed = Invoke-HardeningKittyGuarded -Parameters @{
            Mode                   = 'Config'
            SkipMachineInformation = $true
            Backup                 = $true
            BackupFile             = $backupFile
            FileFindingList        = (Join-Path $listsPath $config)
        }

        if (-not $completed) {
            # A partial backup would silently restore only some settings
            Remove-Item -Path $backupFile -Force -ErrorAction SilentlyContinue
            Write-Host "Backup failed: HardeningKitty stopped while reading $config. No backup was created." -ForegroundColor Red
            return
        }
    }

    Write-Host "Backup created: $backupFile" -ForegroundColor Green
    Write-Host "Process completed."
}

function Invoke-Restore {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Context
    )

    Write-Host ""
    Write-Host "Restoring system configuration from a backup CSV..." -ForegroundColor Cyan
    Write-Host ""

    # If the backups folder does not exist, there is nothing to restore.
    if (-not (Test-Path $Context.BackupPath)) {
        Write-Host "Backups folder not found:" -ForegroundColor Yellow
        Write-Host "  $($Context.BackupPath)" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "No backups are available to restore." -ForegroundColor Yellow
        Write-Host "Create a backup first, then try Restore again." -ForegroundColor Yellow
        Write-Host ""
        return
    }

    Write-Host "Backups folder:" -ForegroundColor Yellow
    Write-Host "  $($Context.BackupPath)" -ForegroundColor Yellow
    Write-Host ""

    # Non-Interactive: require a restore file argument
    if (-not $Context.IsInteractive) {

        if (-not $Context.ContainsKey('RestoreBackupFile') -or [string]::IsNullOrWhiteSpace($Context.RestoreBackupFile)) {
            throw "Non-Interactive Restore requires -RestoreBackupFile (either a full path or a filename under 'backups\')."
        }

        $trimmed = $Context.RestoreBackupFile.Trim()

        # Support either a full path or a filename inside the backups folder.
        $backupFilePath = $trimmed
        if (-not (Test-Path $backupFilePath)) {
            $backupFilePath = Join-Path $Context.BackupPath $trimmed
        }

        if (-not (Test-Path $backupFilePath)) {
            throw "Restore backup file not found: '$backupFilePath'."
        }

        $ts = New-RunTimestamp
        $restoreError = Invoke-RestoreFromBackup -BackupFile $backupFilePath `
            -LogFile (Join-Path $Context.LogPath "Restore_Log_${ts}.log") `
            -ReportFile (Join-Path $Context.LogPath "Restore_Report_${ts}.csv")
        Write-RestartNotice -Action 'Restore'

        if ($restoreError) {
            throw "Restore from '$backupFilePath' finished with errors: $restoreError"
        }

        Write-Host ""
        Write-Host "Restore completed using:" -ForegroundColor Green
        Write-Host "  $backupFilePath" -ForegroundColor Green
        Write-Host "Process completed."
        return
    }

    # Interactive: prompt the user
    Write-Host "Type the backup filename to restore (filename only), or type 'exit' to cancel." -ForegroundColor Yellow
    Write-Host ""

    while ($true) {
        $inputName = Read-Host "Backup filename"

        if ([string]::IsNullOrWhiteSpace($inputName)) {
            Write-Host "Please enter a filename (or type 'exit' to cancel)." -ForegroundColor Red
            continue
        }

        $trimmed = $inputName.Trim()

        if ($trimmed -ieq "exit" -or $trimmed -ieq "q" -or $trimmed -ieq "quit") {
            Write-Host ""
            Write-Host "Restore canceled. No changes were applied." -ForegroundColor Yellow
            return
        }

        # Support either a full path or a filename inside the backups folder.
        $backupFilePath = $trimmed
        if (-not (Test-Path $backupFilePath)) {
            $backupFilePath = Join-Path $Context.BackupPath $trimmed
        }

        if (-not (Test-Path $backupFilePath)) {
            Write-Host ""
            Write-Host "File not found:" -ForegroundColor Yellow
            Write-Host "  $backupFilePath" -ForegroundColor Yellow
            Write-Host "Please type a valid backup filename, or type 'exit' to cancel." -ForegroundColor Yellow
            Write-Host ""
            continue
        }

        $ts = New-RunTimestamp
        $restoreError = Invoke-RestoreFromBackup -BackupFile $backupFilePath `
            -LogFile (Join-Path $Context.LogPath "Restore_Log_${ts}.log") `
            -ReportFile (Join-Path $Context.LogPath "Restore_Report_${ts}.csv")
        Write-RestartNotice -Action 'Restore'

        if ($restoreError) {
            Write-Host ""
            Write-Host "Restore finished with errors using:" -ForegroundColor Red
            Write-Host "  $backupFilePath" -ForegroundColor Red
            Write-Host "  $restoreError" -ForegroundColor Red
            return
        }

        Write-Host ""
        Write-Host "Restore completed using:" -ForegroundColor Green
        Write-Host "  $backupFilePath" -ForegroundColor Green
        Write-Host "Process completed."
        return
    }
}

function New-RepoContext {
    param(
        [Parameter(Mandatory = $true)]
        [string]$LocalRepoPath
    )

    $ctx = [ordered]@{
        RepoPath      = $LocalRepoPath
        ListsPath     = Join-Path $LocalRepoPath "lists"
        ProfilesPath  = Join-Path $LocalRepoPath "os-hardening-profiles"
        HKPath        = Join-Path $LocalRepoPath "HardeningKitty"
        BackupPath    = Join-Path $LocalRepoPath "backups"
        LogPath       = Join-Path $LocalRepoPath "Logs"
        Timestamp     = New-RunTimestamp
        IsInteractive = "Interactive"  # This will be overridden in Invoke-Main based on parameter set
        MainMenuOptions = @{
            1 = @{
                Text = "Apply OS Hardening"
                Run  = { param($c) Invoke-OsHardeningApplication -Context $c }
            }
            2 = @{
                Text = "Run OS Hardening Audit"
                Run  = { param($c) Invoke-OsHardeningAudit -Context $c}
            }
            3 = @{
                Text = "Create backup of current system configuration"
                Run  = { param($c) Invoke-Backup -Context $c }
            }
            4 = @{
                Text = "Restore system configuration from backups\backup.csv"
                Run  = { param($c) Invoke-Restore -Context $c }
            }
            5 = @{
                Text = "Exit"
                Run  = { param($c) return $false }
            }
        }
    }

    if (-not (Test-Path $ctx.LogPath)) {
        New-Item -Path $ctx.LogPath -ItemType Directory -Force | Out-Null
    }

    return $ctx
}

function Get-WindowsServerProfileKey {
    # Returns: "WS2016" | "WS2019" | "WS2022" | "WS2025"
    # Throws on non-server or unsupported builds.
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop

    # ProductType: 1=Workstation, 2=Domain Controller, 3=Server
    if ($os.ProductType -eq 1) {
        throw "This machine is not Windows Server. Caption='$($os.Caption)' Version='$($os.Version)' Build='$($os.BuildNumber)'."
    }

    $build = [int]$os.BuildNumber

    # Use base build ranges (robust) rather than parsing Caption text.
    if ($build -ge 26100) { return "WS2025" }   # Windows Server 2025 base build 26100 :contentReference[oaicite:1]{index=1}
    if ($build -ge 20348) { return "WS2022" }   # Windows Server 2022 base build 20348 :contentReference[oaicite:2]{index=2}
    if ($build -ge 17763) { return "WS2019" }   # Windows Server 2019 base build 17763 :contentReference[oaicite:3]{index=3}
    if ($build -ge 14393) { return "WS2016" }   # Windows Server 2016 base build 14393 :contentReference[oaicite:4]{index=4}

    throw "Unsupported Windows Server build '$build'. Caption='$($os.Caption)' Version='$($os.Version)'."
}
function Invoke-InteractiveMode {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Context
    )

    $mainMenuOptions = $Context.MainMenuOptions

    while ($true) {
        Write-Host ""
        Write-Host "Select an option:" -ForegroundColor Yellow

        $menuOrder = $mainMenuOptions.Keys | Sort-Object
        foreach ($key in $menuOrder) {
            $item = $mainMenuOptions[$key]   # Now this is KEY access (correct)
            if ($null -eq $item) { continue }
            if (-not $item.ContainsKey('Text')) { continue }
            if ([string]::IsNullOrWhiteSpace($item.Text)) { continue }
            Write-Host "$key. $($item.Text)"
        }

        Write-Host ""
        $mainChoiceRaw = Read-Host "Enter your choice"

        [int]$mainChoice = 0
        if (-not [int]::TryParse($mainChoiceRaw, [ref]$mainChoice)) {
            Write-Host "Invalid input. Enter a number." -ForegroundColor Red
            continue
        }

        if (-not $mainMenuOptions.ContainsKey($mainChoice)) {
            Write-Host "Invalid option. Try again." -ForegroundColor Red
            continue
        }

        $result = & $mainMenuOptions[$mainChoice].Run $Context
        if ($result -eq $false) {
            break
        }
    }
}

function Invoke-NonInteractiveMode {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Context
    )

    $mainMenuOptions = $Context.MainMenuOptions
    [int]$mainChoice = 0

    switch ($ActionToRun) {
        "Apply" { 
            $mainChoice = 1 
        }
        "Audit" { 
            $mainChoice = 2
        }
        "Backup" { 
            $mainChoice = 3
        }
        "Restore" { 
            $mainChoice = 4
        }
        Default { 
            throw "Unknown action to run: $ActionToRun" 
        }
    }

    $result = & $mainMenuOptions[$mainChoice].Run $Context
    if ($result -eq $false) {
        return
    }

}
function Invoke-Main {
    $isInteractive = ($PSCmdlet.ParameterSetName -eq 'Interactive')

    if($isInteractive) {
        Write-Host "Running in Interactive mode." -ForegroundColor Green
        $localRepoPath = $PSScriptRoot
    }
    else {
        Write-Host "Running in Non-Interactive mode. Action: $ActionToRun, Profile: $OsHardeningProfile" -ForegroundColor Green
        $localRepoPath = $LocalRepositoryPath
    }

    $ctx = New-RepoContext -LocalRepoPath $localRepoPath
    $ctx.IsInteractive = $isInteractive


    # Carry optional restore file into the context for Non-Interactive restore
    if (-not $isInteractive) {
        $ctx.RestoreBackupFile = $RestoreBackupFile
    }

    try {
        Initialize-HardeningKitty -Context $ctx
    }
    catch {
        return
    }

    if ($PSCmdlet.ParameterSetName -eq 'Interactive') {
        Invoke-InteractiveMode -Context $ctx
    }
    else {
        Invoke-NonInteractiveMode -Context $ctx
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-Main
}