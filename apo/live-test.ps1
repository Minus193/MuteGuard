param(
    [Parameter(Mandatory)]
    [ValidateSet('Install', 'Status', 'Restore', 'Rebind', 'Repair')]
    [string]$Action,
    [string]$EndpointGuid = '',
    [string]$OwnerSid = ''
)

$ErrorActionPreference = 'Stop'
$reportPath = Join-Path $PSScriptRoot 'last-action-error.txt'
trap {
    $_.Exception.Message | Set-Content -LiteralPath $reportPath -Encoding UTF8
    exit 1
}
Remove-Item -LiteralPath $reportPath -ErrorAction SilentlyContinue
$capturePath = 'SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Capture'
$propertyName = '{d04e05a6-594b-4fb6-a80d-01af5eed7d1d},5'
$modeProperty = '{d3993a3f-99c2-4402-b5ec-a92a0367664b},5'
$defaultMode = '{C18E2F7E-933D-4965-B7D1-1EEF228D2AF3}'
$friendlyNameProperty = '{b3f8fa53-0004-438e-9003-51a46e139bfc},6'
$apoClsid = '{A4EC941D-F1BA-4C19-B195-4092858D9D90}'
$legacyDirectory = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'MuteGuard\APO-test'
$legacyState = Join-Path $legacyDirectory 'live-test-state.json'
$installDirectory = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'MuteGuard Audio'
$ownerPath = Join-Path $installDirectory 'follow.sid'
$requestPath = Join-Path $installDirectory 'requested-endpoint.txt'
$refreshPath = Join-Path $installDirectory 'refresh.pending'
$taskName = 'MuteGuard Microphone Effects'
$installedDll = Join-Path $installDirectory 'MuteGuardAPO.dll'
$sourceDll = Join-Path $PSScriptRoot 'x64\Release\MuteGuardAPO.dll'
$sourceModel = Join-Path $PSScriptRoot 'rnnoise\weights_blob.bin'

function Invoke-ApoRegistration([string]$dll, [bool]$unregister) {
    $arguments = if ($unregister) { @('/u', '/s', "`"$dll`"") }
                 else { @('/s', "`"$dll`"") }
    $process = Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'regsvr32.exe') `
        -ArgumentList $arguments -Wait -PassThru -WindowStyle Hidden
    if ($process.ExitCode -ne 0) {
        $operation = if ($unregister) { 'unregistration' } else { 'registration' }
        throw "APO $operation failed (code $($process.ExitCode))."
    }
}

function Test-ApoRegistered {
    (Test-Path "HKLM:\SOFTWARE\Classes\CLSID\$apoClsid") -or
    (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Audio\AudioProcessingObjects\$apoClsid")
}

function Refresh-AudioEndpoints {
    $running = @((Get-Service -Name AudioEndpointBuilder).DependentServices |
        Where-Object Status -eq Running | Select-Object -ExpandProperty Name)
    try {
        Restart-Service -Name AudioEndpointBuilder -Force -ErrorAction Stop
        foreach ($name in $running) {
            if ((Get-Service -Name $name -ErrorAction SilentlyContinue).Status -ne 'Running') {
                Start-Service -Name $name -ErrorAction Stop
            }
        }
        if ((Get-Service -Name Audiosrv).Status -ne 'Running') {
            throw 'Windows Audio did not restart.'
        }
    } finally {
        if ((Get-Service -Name AudioEndpointBuilder).Status -ne 'Running') {
            Start-Service -Name AudioEndpointBuilder -ErrorAction SilentlyContinue
        }
        if ((Get-Service -Name Audiosrv).Status -ne 'Running') {
            Start-Service -Name Audiosrv -ErrorAction SilentlyContinue
        }
    }
}

function Open-Endpoint([string]$guid) {
    if ($guid -notmatch '^\{[0-9a-fA-F-]{36}\}$') {
        throw 'EndpointGuid must be a GUID in braces.'
    }
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64)
    return $root.OpenSubKey("$capturePath\$guid", $false)
}

function Find-Endpoint {
    if ($EndpointGuid) { return $EndpointGuid }
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64)
    $capture = $root.OpenSubKey($capturePath)
    $matches = @(
        foreach ($guid in $capture.GetSubKeyNames()) {
            $endpoint = $capture.OpenSubKey($guid)
            $properties = $endpoint.OpenSubKey('Properties')
            if ($endpoint.GetValue('DeviceState') -eq 1 -and
                $null -ne $properties -and
                ([string]$properties.GetValue($friendlyNameProperty)).Trim() -eq 'USB Audio CODEC') {
                $guid
            }
        }
    )
    if ($matches.Count -ne 1) {
        throw "Found $($matches.Count) active USB Audio CODEC endpoints; pass -EndpointGuid explicitly."
    }
    return $matches[0]
}

function Read-Effect([string]$guid, [bool]$writable) {
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64)
    $fxPath = "$capturePath\$guid\FxProperties"
    $fx = if ($writable) {
        $rights = [Security.AccessControl.RegistryRights]::QueryValues -bor
                  [Security.AccessControl.RegistryRights]::SetValue
        $root.OpenSubKey($fxPath,
            [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, $rights)
    } else {
        $root.OpenSubKey($fxPath)
    }
    if ($null -eq $fx -and $writable) { $fx = $root.CreateSubKey($fxPath) }
    return $fx
}

function Get-TaskFolder {
    $scheduler = New-Object -ComObject 'Schedule.Service'
    $scheduler.Connect()
    return $scheduler.GetFolder('\')
}

function Register-FollowTask {
    $scheduler = New-Object -ComObject 'Schedule.Service'
    $scheduler.Connect()
    $task = $scheduler.NewTask(0)
    $task.RegistrationInfo.Description = 'Move the MuteGuard audio effect to the active default microphone.'
    $task.Principal.UserId = 'S-1-5-18'
    $task.Principal.LogonType = 5 # TASK_LOGON_SERVICE_ACCOUNT
    $task.Settings.DisallowStartIfOnBatteries = $false
    $task.Settings.StopIfGoingOnBatteries = $false
    $task.Settings.MultipleInstances = 1 # TASK_INSTANCES_QUEUE
    $task.Settings.ExecutionTimeLimit = 'PT3M'
    $exec = $task.Actions.Create(0)
    $exec.Path = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $exec.WorkingDirectory = $installDirectory
    $exec.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Action Rebind' -f (Join-Path $installDirectory 'live-test.ps1')
    $acl = "O:BAG:SYD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FRFX;;;$OwnerSid)"
    [void]$scheduler.GetFolder('\').RegisterTaskDefinition($taskName, $task, 6, 'S-1-5-18', $null, 5, $acl)
}

function Remove-FollowTask {
    $folder = Get-TaskFolder
    foreach ($task in $folder.GetTasks(1)) {
        if ($task.Name -eq $taskName) { $folder.DeleteTask($taskName, 0) }
    }
}

function Set-AudioRefreshPending {
    New-Item -ItemType File -Path $refreshPath -Force | Out-Null
}

function Update-AudioIfNeeded {
    if (Test-Path -LiteralPath $refreshPath) {
        Refresh-AudioEndpoints
        Remove-Item -LiteralPath $refreshPath
    }
}

function Add-Binding([string]$guid, [bool]$repair = $false) {
    $endpoint = Open-Endpoint $guid
    if ($null -eq $endpoint -or $endpoint.GetValue('DeviceState') -ne 1) {
        # The default may have changed again while this request was queued.
        return $false
    }
    $fx = Read-Effect $guid $true
    $journal = Join-Path $installDirectory "endpoint-$guid.json"
    $current = $fx.GetValue($propertyName)
    $modes = $fx.GetValue($modeProperty)
    if ($null -ne $current -and $fx.GetValueKind($propertyName) -ne 'String') {
        throw 'The microphone has an unsupported stream effect property.'
    }
    if ($null -ne $modes -and $fx.GetValueKind($modeProperty) -ne 'MultiString') {
        throw 'The microphone has an unsupported processing modes property.'
    }
    $hasJournal = Test-Path -LiteralPath $journal
    if ($hasJournal) { $record = Get-Content -LiteralPath $journal -Raw | ConvertFrom-Json }
    if (-not $hasJournal -or ($repair -and $current -ne $apoClsid)) {
        if ($current -eq $apoClsid) { throw 'The microphone has an unmanaged MuteGuard effect.' }
        $keepOriginalModes = $false
        if ($hasJournal) {
            $savedModes = @($record.OriginalModes | Where-Object { $null -ne $_ })
            if ($record.AddedDefaultMode) { $savedModes += $defaultMode }
            $keepOriginalModes = ($modes -join '|') -eq ($savedModes -join '|')
        } else {
            $record = [pscustomobject]@{
                EndpointGuid = $guid
                HadOriginalEffect = $false
                OriginalEffect = $null
                HadOriginalModes = $false
                OriginalModes = @()
                AddedDefaultMode = $false
            }
        }
        $record.HadOriginalEffect = $null -ne $current
        $record.OriginalEffect = $current
        if (-not $keepOriginalModes) {
            $record.HadOriginalModes = $null -ne $modes
            $record.OriginalModes = @($modes | ForEach-Object { if ($null -ne $_) { [string]$_ } })
            $record.AddedDefaultMode = $defaultMode -notin $modes
        }
        $record | ConvertTo-Json | Set-Content -LiteralPath "$journal.tmp" -Encoding UTF8
        if ($hasJournal) {
            # Keep the effects changed by Windows or another app as the new restore point.
            [IO.File]::Replace("$journal.tmp", $journal, "$journal.previous")
        } else {
            Move-Item -LiteralPath "$journal.tmp" -Destination $journal
        }
    }
    if ($current -ne $apoClsid -and $current -ne $record.OriginalEffect) {
        throw 'The microphone effect changed after MuteGuard configured it.'
    }
    $originalModes = @($record.OriginalModes | Where-Object { $null -ne $_ })
    $desiredModes = if ($record.AddedDefaultMode) { $originalModes + $defaultMode } else { $originalModes }
    if (($modes -join '|') -ne ($desiredModes -join '|')) {
        if (($modes -join '|') -ne ($originalModes -join '|')) {
            throw 'The microphone processing modes changed after MuteGuard configured them.'
        }
        Set-AudioRefreshPending
        $fx.SetValue($modeProperty, [string[]]$desiredModes, [Microsoft.Win32.RegistryValueKind]::MultiString)
    }
    if ($current -ne $apoClsid) {
        Set-AudioRefreshPending
        $fx.SetValue($propertyName, $apoClsid, [Microsoft.Win32.RegistryValueKind]::String)
    }
    return $true
}

function Remove-Binding($record) {
    if ($null -eq (Open-Endpoint $record.EndpointGuid)) { return }
    $fx = Read-Effect $record.EndpointGuid $false
    if ($null -eq $fx) { return }
    $current = $fx.GetValue($propertyName)
    $modes = $fx.GetValue($modeProperty)
    $originalModes = @($record.OriginalModes | Where-Object { $null -ne $_ })
    $restoreModes = $record.AddedDefaultMode -and ($modes -join '|') -eq (($originalModes + $defaultMode) -join '|')
    if ($current -ne $apoClsid -and $current -ne $record.OriginalEffect) { return }
    if ($current -ne $apoClsid -and -not $restoreModes) { return }

    $fx = Read-Effect $record.EndpointGuid $true
    if ($restoreModes) {
        Set-AudioRefreshPending
        if ($record.HadOriginalModes) {
            $fx.SetValue($modeProperty, [string[]]$originalModes, [Microsoft.Win32.RegistryValueKind]::MultiString)
        } else {
            $fx.DeleteValue($modeProperty, $false)
        }
    }
    if ($current -eq $apoClsid) {
        Set-AudioRefreshPending
        if ($record.HadOriginalEffect) {
            $fx.SetValue($propertyName, [string]$record.OriginalEffect, [Microsoft.Win32.RegistryValueKind]::String)
        } else {
            $fx.DeleteValue($propertyName, $false)
        }
    }
}

function Remove-OtherBindings([string]$keepGuid) {
    foreach ($journal in Get-ChildItem -LiteralPath $installDirectory -Filter 'endpoint-*.json' -File) {
        $record = Get-Content -LiteralPath $journal.FullName -Raw | ConvertFrom-Json
        if ($record.EndpointGuid -eq $keepGuid) { continue }
        Remove-Binding $record
        Remove-Item -LiteralPath $journal.FullName
    }
}

function Remove-LegacyBinding {
    if (-not (Test-Path -LiteralPath $legacyState -PathType Leaf)) { return }
    foreach ($path in @((Split-Path -Parent $legacyDirectory), $legacyDirectory, $legacyState)) {
        if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'The legacy MuteGuard state contains a redirected path.'
        }
    }
    $legacy = Get-Content -LiteralPath $legacyState -Raw | ConvertFrom-Json
    # Older builds only disconnected MuteGuard when disabling effects.
    $legacy.HadOriginalEffect = $false
    $legacy.OriginalEffect = $null
    Remove-Binding $legacy
    Remove-Item -LiteralPath $legacyState
}

if ($Action -eq 'Status') {
    $guid = Find-Endpoint
    $fx = Read-Effect $guid $false
    $current = if ($null -ne $fx) { $fx.GetValue($propertyName) } else { $null }
    Write-Host "Stream effect: $current"
    Write-Host "Automatic reconnect enabled: $(Test-Path -LiteralPath $ownerPath)"
    exit 0
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Administrator approval is required to manage microphone effects.'
}

if ($Action -eq 'Rebind' -and -not $identity.IsSystem) {
    throw 'The automatic action must run through the MuteGuard Windows task.'
}

New-Item -ItemType Directory -Path $installDirectory -Force | Out-Null
if ((Get-Item -LiteralPath $installDirectory -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
    throw 'The MuteGuard audio directory is redirected.'
}

$lock = $null
for ($attempt = 0; $attempt -lt 120 -and $null -eq $lock; $attempt++) {
    try {
        $lock = [IO.File]::Open((Join-Path $installDirectory 'effects.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        Start-Sleep -Milliseconds 250
    }
}
if ($null -eq $lock) { throw 'Another microphone effects change is still running.' }

try {
    if ($Action -eq 'Rebind') {
        if (Test-Path -LiteralPath $ownerPath) {
            # The request is untrusted data from the non-admin tray process.
            $request = [IO.File]::Open($requestPath, 'Open', 'Read', 'ReadWrite')
            try {
                if ($request.Length -ne 38) { throw 'Invalid microphone reconnect request.' }
                $bytes = New-Object byte[] 38
                if ($request.Read($bytes, 0, $bytes.Length) -ne $bytes.Length) {
                    throw 'Incomplete microphone reconnect request.'
                }
                $guid = [Text.Encoding]::ASCII.GetString($bytes)
            } finally {
                $request.Dispose()
            }
            if (Add-Binding $guid) { Remove-OtherBindings $guid }
        }
        Update-AudioIfNeeded
        exit 0
    }

    if ($Action -eq 'Repair') {
        $null = Open-Endpoint $EndpointGuid
        $journal = Join-Path $installDirectory "endpoint-$EndpointGuid.json"
        if (-not (Test-Path -LiteralPath $ownerPath) -or -not (Test-Path -LiteralPath $journal)) {
            throw 'The microphone no longer has a managed MuteGuard effect.'
        }
        if (-not (Add-Binding $EndpointGuid $true)) { throw 'The microphone is no longer available.' }
        Update-AudioIfNeeded
        exit 0
    }

    if ($Action -eq 'Restore') {
        Remove-FollowTask
        if (Test-Path -LiteralPath $ownerPath) {
            Remove-Item -LiteralPath $ownerPath
        }
        Remove-OtherBindings ''
        $hadLegacy = Test-Path -LiteralPath $legacyState
        Remove-LegacyBinding
        if (Test-ApoRegistered) {
            if (Test-Path -LiteralPath $installedDll) {
                Invoke-ApoRegistration $installedDll $true
            } elseif ($hadLegacy) {
                Invoke-ApoRegistration $sourceDll $true
            }
        }
        Update-AudioIfNeeded
        exit 0
    }

    if ($OwnerSid -notmatch '\AS-1-(?:[0-9]+-)+[0-9]+\z') { throw 'Invalid Windows user SID.' }
    if (Test-Path -LiteralPath $ownerPath) { throw 'Automatic reconnect is already enabled.' }
    if (-not (Test-Path -LiteralPath $sourceDll)) { throw 'The MuteGuard APO DLL is missing.' }
    if ((Get-FileHash -LiteralPath $sourceModel -Algorithm SHA256).Hash -ne
        '35DA861B090C25DF53BA7F258B1EA55B1EA36D0C9063D9495BC145ADA945C90E') {
        throw 'RNNoise model checksum mismatch.'
    }
    $guid = Find-Endpoint
    $endpoint = Open-Endpoint $guid
    if ($null -eq $endpoint -or $endpoint.GetValue('DeviceState') -ne 1) {
        throw 'The default microphone is no longer available.'
    }
    $effectsPath = Join-Path $installDirectory 'effects.ini'
    if (-not (Test-Path -LiteralPath $effectsPath)) {
        $legacyEffects = Join-Path $legacyDirectory 'effects.ini'
        if ((Test-Path -LiteralPath $legacyEffects -PathType Leaf) -and
            (Get-Item -LiteralPath $legacyEffects).Length -le 65536) {
            [IO.File]::WriteAllBytes($effectsPath, [IO.File]::ReadAllBytes($legacyEffects))
        } else {
            '[Effects]', 'Noise=1' | Set-Content -LiteralPath $effectsPath -Encoding ASCII
        }
    }
    [IO.File]::WriteAllText($requestPath, $guid, [Text.Encoding]::ASCII)
    foreach ($path in @($effectsPath, $requestPath)) {
        & (Join-Path ([Environment]::SystemDirectory) 'icacls.exe') $path /grant ("*{0}:(W)" -f $OwnerSid) | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not grant the user access to microphone effects.' }
    }
    Copy-Item -LiteralPath $sourceDll -Destination $installedDll -Force
    Copy-Item -LiteralPath $sourceModel -Destination (Join-Path $installDirectory 'weights_blob.bin') -Force
    Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $installDirectory 'live-test.ps1') -Force

    Invoke-ApoRegistration $installedDll $false
    Remove-LegacyBinding
    if (-not (Add-Binding $guid)) { throw 'The default microphone changed during setup.' }
    Remove-OtherBindings $guid
    Register-FollowTask
    Set-Content -LiteralPath $ownerPath -Value $OwnerSid -Encoding ASCII
    Update-AudioIfNeeded
} finally {
    $lock.Dispose()
}
