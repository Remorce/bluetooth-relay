# Bluetooth Relay
# One app for both computers. One shares its Bluetooth adapter over the
# home network, and the other uses it in place of its own.
#
# Built on two open-source USB/IP projects, which this app downloads and installs:
#   Sharing computer:   usbipd-win  https://github.com/dorssel/usbipd-win
#   Receiving computer: usbip-win2  https://github.com/vadimgrn/usbip-win2
#
# Administrator rights are needed to share, attach and disable devices.
param([switch]$NoGui, [switch]$Uninstall)

$ErrorActionPreference = 'Stop'
$script:Version = '0.3.0'
$script:InstallDir = Join-Path $env:ProgramFiles 'Bluetooth Relay'
$script:UninstallKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\BluetoothRelay'
$script:DataDir = Join-Path $env:LOCALAPPDATA 'BluetoothRelay'
$script:ConfigPath = Join-Path $script:DataDir 'config.json'
$script:Port = 3240
$script:Busy = $false

# Exact versions, with the SHA-256 hashes GitHub publishes for them.
$script:Packages = @{
    ShareAMD64 = @{
        File = 'usbipd-win_5.3.0_x64.msi'
        Url  = 'https://github.com/dorssel/usbipd-win/releases/download/v5.3.0/usbipd-win_5.3.0_x64.msi'
        Hash = '1c984914aec944de19b64eff232421439629699f8138e3ddc29301175bc6d938'
    }
    ShareARM64 = @{
        File = 'usbipd-win_5.3.0_arm64.msi'
        Url  = 'https://github.com/dorssel/usbipd-win/releases/download/v5.3.0/usbipd-win_5.3.0_arm64.msi'
        Hash = 'efd7c4eb99b144c1623e616064a7b262f83d0994b0d7fde16c95d4b07528b24d'
    }
    UseAMD64   = @{
        File = 'USBip-0.9.8.1-x64.exe'
        Url  = 'https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-x64.exe'
        Hash = '38cad6d4432b52d5bb9409d9ad03b72fdffc4ada4cd3a48fbeca1a2752a8518a'
    }
    UseARM64   = @{
        File = 'USBip-0.9.8.1-arm64.exe'
        Url  = 'https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-arm64.exe'
        Hash = 'cab7ff97f79275eeb5c5b8bb2eb3111ff6b6c4eead07d9bec9be5bd1e3a35800'
    }
}

# ---------------------------------------------------------------- Settings
function New-RelayConfig {
    [pscustomobject]@{
        Role             = ''      # 'Share' or 'Use'
        SharerAddress    = ''      # Use: last address the other computer answered on
        Engaged          = $false  # Use: the swap was started and hasn't been undone
        LocalBluetoothIds = @()    # Use: this computer's own adapters that were turned off for it
        SharedAdapterId  = ''      # Share: the adapter to share
        ForceShare       = $false  # Share: try true if connecting fails with "device busy"
        WaitSeconds      = 120     # Use: how long to wait for Windows to set up the adapter
        InstalledAtBoot  = ''      # Use: boot during which the driver was installed
    }
}
function Read-RelayConfig {
    $config = New-RelayConfig
    if (Test-Path -LiteralPath $script:ConfigPath) {
        $saved = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
        foreach ($p in $saved.PSObject.Properties) {
            if ($config.PSObject.Properties[$p.Name]) { $config.($p.Name) = $p.Value }
        }
    }
    return $config
}
function Save-RelayConfig {
    [void](New-Item -ItemType Directory -Force -Path $script:DataDir)
    $script:Config | ConvertTo-Json | Out-File -LiteralPath $script:ConfigPath -Encoding utf8
}

# ---------------------------------------------------------------- Helpers
# Waits while keeping the window responsive and its animation smooth.
function Wait-Gently([double]$Seconds) {
    if (-not $script:Ui) { Start-Sleep -Milliseconds ([int]($Seconds * 1000)); return }
    $frame = New-Object System.Windows.Threading.DispatcherFrame
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds($Seconds)
    $timer.Tag = $frame
    $timer.Add_Tick({ param($t) $t.Stop(); $t.Tag.Continue = $false })
    $timer.Start()
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
}
function Wait-Until([scriptblock]$Test, [int]$Seconds) {
    $end = (Get-Date).AddSeconds($Seconds)
    do {
        if (& $Test) { return $true }
        Wait-Gently 1
    } while ((Get-Date) -lt $end)
    return $false
}
function Invoke-Tool([string]$Exe, [string]$Arguments, [int]$TimeoutSeconds = 30) {
    $info = New-Object System.Diagnostics.ProcessStartInfo -Property @{
        FileName = $Exe; Arguments = $Arguments; UseShellExecute = $false; CreateNoWindow = $true
        RedirectStandardOutput = $true; RedirectStandardError = $true
        StandardOutputEncoding = [Text.Encoding]::UTF8; StandardErrorEncoding = [Text.Encoding]::UTF8
    }
    $p = [System.Diagnostics.Process]::Start($info)
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    $end = (Get-Date).AddSeconds($TimeoutSeconds)
    while (-not $p.HasExited) {
        if ((Get-Date) -gt $end) { $p.Kill(); throw "$(Split-Path $Exe -Leaf) didn't finish in time." }
        Wait-Gently 0.05
    }
    $p.WaitForExit()
    [pscustomobject]@{ Ok = ($p.ExitCode -eq 0); Output = $out.Result.Trim(); Error = $err.Result.Trim(); Code = $p.ExitCode }
}
function Get-BootStamp { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('s') }

# ---------------------------------------------------------------- Setup
function Get-ToolPath {
    if ($script:Config.Role -eq 'Share') { Join-Path $env:ProgramFiles 'usbipd-win\usbipd.exe' }
    else { Join-Path $env:ProgramFiles 'USBip\usbip.exe' }
}
function Test-ToolInstalled { Test-Path -LiteralPath (Get-ToolPath) }
# True when the copy in Program Files is this same version.
function Test-AppInstalled {
    $copy = Join-Path $script:InstallDir 'BluetoothRelay.ps1'
    if (-not (Test-Path -LiteralPath $copy)) { return $false }
    if ($PSScriptRoot -eq $script:InstallDir) { return $true }
    return (Get-FileHash -LiteralPath $copy).Hash -eq (Get-FileHash -LiteralPath $PSCommandPath).Hash
}
function Test-Installed { (Test-ToolInstalled) -and (Test-AppInstalled) }
function Test-RestartNeeded {
    $script:Config.Role -eq 'Use' -and $script:Config.InstalledAtBoot -and $script:Config.InstalledAtBoot -eq (Get-BootStamp)
}
function Save-Package($Package, [string]$Folder) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $file = Join-Path $Folder $Package.File
    $web = New-Object System.Net.WebClient
    try {
        $task = $web.DownloadFileTaskAsync($Package.Url, $file)
        while (-not $task.IsCompleted) { Wait-Gently 0.2 }
        if ($task.IsFaulted) { throw "The download failed. $($task.Exception.GetBaseException().Message)" }
    }
    finally { $web.Dispose() }
    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $Package.Hash) {
        Remove-Item -LiteralPath $file -Force
        throw "The download didn't match its published fingerprint, so it was deleted. Please try again."
    }
    return $file
}
function Install-Relay([scriptblock]$Report) {
    & $Report 'Copying the app...'
    Install-App
    if (-not (Test-ToolInstalled)) { Install-Driver $Report }
}
# The app runs as administrator, so it lives in Program Files, where ordinary
# programs can't change it.
function Install-App {
    [void](New-Item -ItemType Directory -Force -Path $script:InstallDir)
    if ($PSScriptRoot -ne $script:InstallDir) {
        foreach ($name in 'BluetoothRelay.ps1', 'BluetoothRelay.ico') {
            $copy = Join-Path $script:InstallDir $name
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $copy -Force
            Unblock-File -LiteralPath $copy
        }
    }
    $script = Join-Path $script:InstallDir 'BluetoothRelay.ps1'
    $icon = Join-Path $script:InstallDir 'BluetoothRelay.ico'
    $powershell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
    $shell = New-Object -ComObject WScript.Shell
    foreach ($path in Get-ShortcutPaths) {
        $link = $shell.CreateShortcut($path)
        $link.TargetPath = $powershell
        $link.Arguments = $arguments
        $link.WorkingDirectory = $script:InstallDir
        $link.WindowStyle = 7
        $link.IconLocation = $icon
        $link.Save()
    }
    if (-not (Test-Path $script:UninstallKey)) { [void](New-Item -Path $script:UninstallKey -Force) }
    $values = @{
        DisplayName = 'Bluetooth Relay'; DisplayVersion = $script:Version; DisplayIcon = $icon; Publisher = 'Bluetooth Relay'
        InstallLocation = $script:InstallDir; UninstallString = "`"$powershell`" $arguments -Uninstall"
    }
    foreach ($name in $values.Keys) { Set-ItemProperty -Path $script:UninstallKey -Name $name -Value $values[$name] }
    foreach ($name in 'NoModify', 'NoRepair') { Set-ItemProperty -Path $script:UninstallKey -Name $name -Value 1 -Type DWord }
}
function Get-ShortcutPaths {
    Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'Bluetooth Relay.lnk'
    Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'Bluetooth Relay.lnk'
}
function Install-Driver([scriptblock]$Report) {
    $package = $script:Packages["$($script:Config.Role)$env:PROCESSOR_ARCHITECTURE"]
    if (-not $package) { throw "This computer's processor type ($env:PROCESSOR_ARCHITECTURE) isn't supported for this role." }
    # Downloaded into Program Files so the file can't be swapped between being checked and run.
    $folder = Join-Path $script:InstallDir 'download'
    Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    [void](New-Item -ItemType Directory -Path $folder)
    try {
        & $Report 'Downloading...'
        $file = Save-Package $package $folder
        if ($script:Config.Role -eq 'Share') {
            & $Report 'Installing...'
            $r = Invoke-Tool "$env:SystemRoot\System32\msiexec.exe" "/i `"$file`" /qn /norestart" 300
            if ($r.Code -notin 0, 3010) { throw "The installer failed (code $($r.Code))." }
        }
        else {
            & $Report 'Creating a restore point...'
            # Best effort: Windows may have restore points turned off.
            try { [void](Invoke-Tool "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" '-NoProfile -Command "Checkpoint-Computer -Description \"Before Bluetooth Relay\" -RestorePointType DEVICE_DRIVER_INSTALL"' 180) }
            catch { Write-Verbose "No restore point: $($_.Exception.Message)" }
            & $Report 'Installing the driver. USB devices may cut out briefly...'
            # The bundled GUI is left out on purpose: it can attach devices in the mode
            # that causes blue screens with Bluetooth (see Connect-Sharer).
            $r = Invoke-Tool $file '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /COMPONENTS="main,client"' 600
            if (-not $r.Ok) { throw "The installer failed (code $($r.Code))." }
            $script:Config.InstalledAtBoot = Get-BootStamp
            Save-RelayConfig
        }
        if (-not (Test-ToolInstalled)) { throw "The installer finished, but $(Get-ToolPath) is missing." }
        # Remembered so that uninstalling only removes a driver this app added.
        $mine = @(Get-InstalledDrivers) + $script:Config.Role | Select-Object -Unique
        Set-ItemProperty -Path $script:UninstallKey -Name InstalledDrivers -Value ([string[]]$mine) -Type MultiString
    }
    finally { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
}
function Get-InstalledDrivers { (Get-ItemProperty -Path $script:UninstallKey -ErrorAction SilentlyContinue).InstalledDrivers | Where-Object { $_ } }

# ---------------------------------------------------------------- Uninstall
function Uninstall-Relay([scriptblock]$Report) {
    # Put Bluetooth back first. If that fails, stop here so it can still be fixed.
    if (Test-ToolInstalled) {
        if ($script:Config.Role -eq 'Use' -and $script:Config.Engaged) { Disable-Relay $Report }
        if ($script:Config.Role -eq 'Share') { Stop-Sharing $Report }
    }
    foreach ($driver in @(Get-InstalledDrivers)) {
        & $Report 'Removing the driver. USB devices may cut out briefly...'
        Remove-Driver $driver
    }
    & $Report 'Removing the app...'
    Get-ShortcutPaths | Where-Object { Test-Path -LiteralPath $_ } | Remove-Item -Force
    Remove-Item -Path $script:UninstallKey -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $script:DataDir -Recurse -Force -ErrorAction SilentlyContinue
    Set-Location $env:SystemRoot
    if (Test-Path -LiteralPath $script:InstallDir) { Remove-Item -LiteralPath $script:InstallDir -Recurse -Force }
}
# The program in a command line such as "C:\App\unins000.exe" /LOG
function Get-ProgramPath([string]$Command) {
    if ($Command -match '^\s*"([^"]+)"') { return $Matches[1] }
    return ($Command -replace '(?i)(\.exe)\s.*$', '$1').Trim()
}
function Remove-Driver([ValidateSet('Share', 'Use')][string]$Role) {
    $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    if ($Role -eq 'Share') {
        $entry = Get-ChildItem $root | Where-Object { $_.GetValue('DisplayName') -like 'usbipd-win*' -and $_.PSChildName -like '{*}' } | Select-Object -First 1
        if (-not $entry) { return }
        $r = Invoke-Tool "$env:SystemRoot\System32\msiexec.exe" "/x $($entry.PSChildName) /qn /norestart" 300
        if ($r.Code -notin 0, 3010) { throw "usbipd-win couldn't be removed (code $($r.Code))." }
        return
    }
    $key = "$root\{199505b0-b93d-4521-a8c7-897818e0205a}_is1"
    if (-not (Test-Path $key)) { return }
    $exe = Get-ProgramPath (Get-ItemProperty $key).UninstallString
    [void](Invoke-Tool $exe '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' 300)
    # Its uninstaller hands over to a second process, so wait for the result.
    if (-not (Wait-Until { -not (Test-Path $key) } 120)) { throw "usbip-win2 couldn't be removed." }
}

# ---------------------------------------------------------------- Sharing computer: share the adapter
function Get-UsbState {
    $r = Invoke-Tool (Get-ToolPath) 'state'
    if (-not $r.Ok) { throw "usbipd couldn't list this computer's USB devices. $($r.Error)" }
    return @(($r.Output | ConvertFrom-Json).Devices | Where-Object { $_.BusId })
}
function Get-BluetoothUsbIds {
    Get-PnpDevice -Class Bluetooth -PresentOnly -ErrorAction SilentlyContinue |
        Where-Object { $_.InstanceId -match '^USB\\(VID_\w{4}&PID_\w{4})' } |
        ForEach-Object { $_.InstanceId.Substring(4, 17) } | Select-Object -Unique
}
function Get-ShareableAdapters {
    # An adapter in use by the other computer no longer looks like Bluetooth here, so also
    # accept the remembered one and anything already shared.
    $ids = @(Get-BluetoothUsbIds)
    foreach ($d in Get-UsbState) {
        $usbId = if ($d.InstanceId -match '(VID_\w{4}&PID_\w{4})') { $Matches[1] } else { '' }
        if ($ids -contains $usbId -or $d.InstanceId -eq $script:Config.SharedAdapterId) {
            [pscustomobject]@{
                Id = $d.InstanceId; BusId = $d.BusId; Shared = [bool]$d.PersistedGuid
                Client = $d.ClientIPAddress; Label = "$($d.Description)  [$($d.BusId)]"
            }
        }
    }
}
function Get-SharedAdapter { Get-ShareableAdapters | Where-Object { $_.Id -eq $script:Config.SharedAdapterId } | Select-Object -First 1 }
function Start-Sharing([scriptblock]$Report) {
    & $Report "Sharing this computer's Bluetooth..."
    $adapter = Get-SharedAdapter
    if (-not $adapter) { throw "The chosen Bluetooth adapter isn't available. Is Bluetooth turned on?" }
    $force = if ($script:Config.ForceShare) { ' --force' } else { '' }
    $r = Invoke-Tool (Get-ToolPath) "bind --busid $($adapter.BusId)$force"
    if (-not $r.Ok) { throw "Sharing failed. $($r.Error)" }
    $service = Get-Service -Name usbipd
    if ($service.Status -ne 'Running') { Start-Service -Name usbipd }
    Set-KeepAwake $true
}
function Stop-Sharing([scriptblock]$Report) {
    & $Report "Taking this computer's Bluetooth back..."
    $adapter = Get-SharedAdapter
    if ($adapter) {
        if ($adapter.Client) { [void](Invoke-Tool (Get-ToolPath) "detach --busid $($adapter.BusId)") }
        $r = Invoke-Tool (Get-ToolPath) "unbind --busid $($adapter.BusId)"
        if (-not $r.Ok) { throw "Couldn't stop sharing. $($r.Error)" }
    }
    Set-KeepAwake $false
}
function Set-KeepAwake([bool]$On) {
    if (-not ('BluetoothRelay.Power' -as [type])) {
        Add-Type -Namespace BluetoothRelay -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);'
    }
    # ES_CONTINUOUS, plus ES_SYSTEM_REQUIRED to stay awake. Lasts while this window is open.
    $flags = if ($On) { [uint32]2147483649 } else { [uint32]2147483648 }
    [void][BluetoothRelay.Power]::SetThreadExecutionState($flags)
}

# ---------------------------------------------------------------- Receiving computer: find the sharer
function Read-Exactly($Stream, [int]$Count) {
    $buffer = New-Object byte[] $Count
    $got = 0
    while ($got -lt $Count) {
        $n = $Stream.Read($buffer, $got, $Count - $got)
        if ($n -le 0) { throw 'The other computer closed the connection.' }
        $got += $n
    }
    return , $buffer
}
function ConvertTo-UInt([byte[]]$Bytes, [int]$Offset, [int]$Size) {
    $value = 0
    for ($i = 0; $i -lt $Size; $i++) { $value = $value * 256 + $Bytes[$Offset + $i] }
    return $value
}
# Asks a computer which Bluetooth adapters it is sharing (USB/IP OP_REQ_DEVLIST).
# Returns $null if nothing there speaks USB/IP.
function Get-RemoteAdapters([string]$Address) {
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        if (-not $tcp.ConnectAsync($Address, $script:Port).Wait(2000)) { return $null }
        $stream = $tcp.GetStream()
        $stream.ReadTimeout = 4000
        $request = [byte[]](0x01, 0x11, 0x80, 0x05, 0, 0, 0, 0)
        $stream.Write($request, 0, $request.Length)
        $header = Read-Exactly $stream 12
        if ((ConvertTo-UInt $header 2 2) -ne 5 -or (ConvertTo-UInt $header 4 4) -ne 0) { return $null }
        $found = @()
        for ($n = ConvertTo-UInt $header 8 4; $n -gt 0; $n--) {
            $d = Read-Exactly $stream 312
            $isBluetooth = ($d[306] -eq 0xE0 -and $d[307] -eq 1 -and $d[308] -eq 1)
            for ($i = 0; $i -lt $d[311]; $i++) {
                $f = Read-Exactly $stream 4
                if ($f[0] -eq 0xE0 -and $f[1] -eq 1 -and $f[2] -eq 1) { $isBluetooth = $true }
            }
            # The name comes from the network and ends up on a command line, so only accept a real bus ID.
            $busId = [Text.Encoding]::ASCII.GetString($d, 256, 32).Trim([char]0)
            if ($isBluetooth -and $busId -match '^\d{1,3}-\d{1,3}(\.\d{1,3})*$') { $found += $busId }
        }
        return , $found
    }
    catch { return $null }
    finally { $tcp.Dispose() }
}
function Get-HomeAddresses {
    Get-NetIPConfiguration | Where-Object {
        $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' -and
        $_.InterfaceDescription -notmatch 'WireGuard|VPN|TAP|Wintun|Tailscale'
    } | ForEach-Object { $_.IPv4Address.IPAddress }
}
function Find-Sharer([scriptblock]$Report) {
    & $Report 'Looking for the other computer...'
    $known = $script:Config.SharerAddress
    if ($known -and $known -as [ipaddress]) {
        $shared = Get-RemoteAdapters $known
        if ($null -ne $shared -and $shared.Count -gt 0) { return $known }
    }
    $idle = $null
    foreach ($mine in @(Get-HomeAddresses)) {
        $prefix = $mine.Substring(0, $mine.LastIndexOf('.'))
        $tries = foreach ($i in 1..254) {
            $ip = "$prefix.$i"
            if ($ip -eq $mine) { continue }
            $c = New-Object System.Net.Sockets.TcpClient
            [pscustomobject]@{ Ip = $ip; Client = $c; Task = $c.ConnectAsync($ip, $script:Port) }
        }
        Wait-Gently 2.5
        $open = @($tries | Where-Object { $_.Task.Status -eq 'RanToCompletion' } | ForEach-Object { $_.Ip })
        foreach ($t in $tries) { $t.Client.Dispose() }
        foreach ($ip in $open) {
            $shared = Get-RemoteAdapters $ip
            if ($null -eq $shared) { continue }
            if ($shared.Count -eq 0) { $idle = $ip; continue }
            $script:Config.SharerAddress = $ip
            Save-RelayConfig
            return $ip
        }
    }
    if ($idle) { return $idle }   # right program, but nothing shared yet
    $hint = ''
    if (Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -match 'WireGuard|VPN|Wintun' }) {
        $hint = "`n`nA VPN is running on this computer. Allow LAN connections in its settings, or turn it off, and try again."
    }
    throw "The other computer wasn't found. Check that it's on, on the same home network, and that Share Bluetooth has been pressed there.$hint"
}

# ---------------------------------------------------------------- Receiving computer: swap adapters
# This computer's own adapters are remembered by exact instance ID, never by model, so
# the other computer's adapter can't be mistaken for one even if both use the same chip.
# There can be none, one or several.
function Get-Radios {
    Get-PnpDevice -Class Bluetooth -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '^(USB|PCI|ACPI|UART|SD)\\' }
}
function Find-LocalBluetooth { Get-Radios | Where-Object { $_.Status -eq 'OK' } | ForEach-Object { $_.InstanceId } }
# On, Off, None or Problem
function Get-LocalBluetoothState {
    $radios = @(Get-Radios)
    if ($script:Config.Engaged) {
        $ids = @($script:Config.LocalBluetoothIds)
        if ($ids.Count -eq 0) { return 'None' }
        $radios = @($radios | Where-Object { $ids -contains $_.InstanceId })
    }
    if ($radios.Count -eq 0) { return 'None' }
    if (@($radios | Where-Object { $_.Status -eq 'OK' }).Count -gt 0) { return 'On' }
    if (@($radios | Where-Object { [int]$_.ConfigManagerErrorCode -eq 22 }).Count -gt 0) { return 'Off' }
    return 'Problem'
}
function Set-LocalBluetooth([bool]$Enabled) {
    foreach ($id in @($script:Config.LocalBluetoothIds)) {
        if (-not (Get-PnpDevice -InstanceId $id -PresentOnly -ErrorAction SilentlyContinue)) { continue }   # unplugged since
        if ($Enabled) { Enable-PnpDevice -InstanceId $id -Confirm:$false }
        else { Disable-PnpDevice -InstanceId $id -Confirm:$false }
    }
}
function Test-RemoteBluetooth {
    if ((Invoke-Tool (Get-ToolPath) 'port').Output -notmatch 'usbip://') { return $false }
    $own = @($script:Config.LocalBluetoothIds)
    return [bool](Get-Radios | Where-Object { $_.InstanceId -like 'USB\*' -and $own -notcontains $_.InstanceId -and $_.Status -eq 'OK' })
}
# Windows can put an idle adapter to sleep, and USB/IP can't wake it for an incoming message.
# This is the "Allow the computer to turn off this device" box in Device Manager.
function Disable-RemotePowerSaving {
    try {
        $own = @($script:Config.LocalBluetoothIds)
        $remote = @(Get-Radios | Where-Object { $_.InstanceId -like 'USB\*' -and $own -notcontains $_.InstanceId } | ForEach-Object { $_.InstanceId })
        Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction Stop |
            Where-Object { $name = $_.InstanceName; $_.Enable -and ($remote | Where-Object { $name.StartsWith($_, 'OrdinalIgnoreCase') }) } |
            Set-CimInstance -Property @{ Enable = $false }
    }
    catch { Write-Verbose "Power saving is unchanged: $($_.Exception.Message)" }
}
function Connect-Sharer([string]$Address, [string]$BusId) {
    # low-latency is required, not a preference. The default mode in usbip-win2 0.9.8.1
    # can blue-screen Windows with Bluetooth adapters (usbip-win2 issue 209).
    $r = Invoke-Tool (Get-ToolPath) "attach -r $Address -b $BusId --receive-mode low-latency"
    if (-not $r.Ok) { throw "Couldn't connect to the other computer's adapter. $($r.Error) $($r.Output)" }
    $ports = (Invoke-Tool (Get-ToolPath) 'port').Output
    if ($ports -match 'zero-copy') { throw 'The adapter connected in an unsafe mode.' }
}
function Disconnect-Sharer {
    [void](Invoke-Tool (Get-ToolPath) 'attach --stop-all')
    [void](Invoke-Tool (Get-ToolPath) 'detach --all')
}
function Enable-Relay([scriptblock]$Report) {
    # Find the other computer before touching this computer's Bluetooth.
    $address = Find-Sharer $Report
    $adapters = Get-RemoteAdapters $address   # no @(): it would wrap an empty list into a one-item list
    if ($adapters.Count -eq 0) { throw "The other computer was found, but it isn't sharing its Bluetooth. Press Share Bluetooth there first." }
    # Saved before anything changes, so it can be undone even after a crash or restart.
    $script:Config.LocalBluetoothIds = @(Find-LocalBluetooth)
    $script:Config.Engaged = $true
    Save-RelayConfig
    $hadOwn = $script:Config.LocalBluetoothIds.Count -gt 0
    try {
        if ($hadOwn) {
            & $Report "Turning off this computer's Bluetooth..."
            Set-LocalBluetooth $false
        }
        & $Report "Connecting the other computer's Bluetooth..."
        Connect-Sharer $address $adapters[0]
        & $Report 'Waiting for Windows to set it up. The first time can take a minute or two.'
        if (-not (Wait-Until { Test-RemoteBluetooth } $script:Config.WaitSeconds)) { throw "Windows didn't bring up the other computer's adapter in time." }
        Disable-RemotePowerSaving
    }
    catch {
        $reason = $_.Exception.Message
        try { Disable-Relay $Report }
        catch { throw "$reason`n`nRestoring also failed: $($_.Exception.Message)" }
        if ($hadOwn) { $reason += "`n`nThis computer's own Bluetooth is back on." }
        throw $reason
    }
}
function Disable-Relay([scriptblock]$Report) {
    & $Report "Releasing the other computer's Bluetooth..."
    # Even if this fails, carry on and restore this computer's Bluetooth.
    try { Disconnect-Sharer } catch { Write-Verbose $_.Exception.Message }
    [void](Wait-Until { -not (Test-RemoteBluetooth) } 10)
    if (@($script:Config.LocalBluetoothIds).Count -gt 0) {
        & $Report "Turning this computer's Bluetooth back on..."
        Set-LocalBluetooth $true
        if (-not (Wait-Until { (Get-LocalBluetoothState) -in 'On', 'None' } 20)) {
            throw "This computer's Bluetooth didn't come back on. Restart it, or enable it in Device Manager."
        }
    }
    $script:Config.Engaged = $false
    $script:Config.LocalBluetoothIds = @()
    Save-RelayConfig
}

# ---------------------------------------------------------------- Status
# Mode is one of: Setup, Restart, Off, On
function Get-RelayStatus {
    if (-not (Test-Installed)) { return @{ Mode = 'Setup'; Linked = $false; Here = 'Not set up'; There = '' } }
    if (Test-RestartNeeded) { return @{ Mode = 'Restart'; Linked = $false; Here = 'Restart needed'; There = '' } }
    if ($script:Config.Role -eq 'Share') {
        $a = Get-SharedAdapter
        $shared = [bool]($a -and $a.Shared)
        $linked = [bool]($shared -and $a.Client)
        return @{
            Mode = $(if ($shared) { 'On' } else { 'Off' }); Linked = $linked
            Here = $(if (-not $a) { 'No adapter' } elseif ($linked) { 'Bluetooth in use remotely' } elseif ($shared) { 'Bluetooth shared' } else { 'Bluetooth not shared' })
            There = $(if ($linked) { "$($a.Client)" } else { 'Not connected' })
        }
    }
    $local = Get-LocalBluetoothState
    $linked = Test-RemoteBluetooth
    return @{
        Own = $local -ne 'None'
        Mode = $(if ($script:Config.Engaged -or $linked) { 'On' } else { 'Off' }); Linked = $linked
        Here = $(switch ($local) { 'On' { 'Own Bluetooth on' } 'Off' { 'Own Bluetooth off' } 'None' { 'No Bluetooth of its own' } default { 'Own Bluetooth has a problem' } })
        There = $(if ($linked) { 'Connected' } else { 'Not connected' })
    }
}

# What the window says for a status. Link is Off, Busy (moving) or On (solid).
function Get-RelayView($Status, [int]$AdapterCount = 1, [bool]$AdapterChosen = $true) {
    $v = @{ Title = ''; Body = ''; Link = 'Off'; Primary = ''; Quiet = $false; Secondary = ''; Problem = $false; Here = $Status.Here; There = $Status.There }
    $share = $script:Config.Role -eq 'Share'
    switch ($Status.Mode) {
        'Setup' {
            $v.Primary = 'Install'
            if (Test-ToolInstalled) { $v.Title = 'Install Bluetooth Relay'; $v.Body = 'The driver is already on this computer. This adds the app to Program Files.'; break }
            if ($share) { $v.Title = 'Set up sharing'; $v.Body = "This installs Bluetooth Relay and usbipd-win, the open-source program that shares this computer's Bluetooth." }
            else { $v.Title = 'Set up remote Bluetooth'; $v.Body = "This installs Bluetooth Relay and usbip-win2, an open-source driver. USB devices may cut out and you'll need to restart, so save your work first." }
        }
        'Restart' { $v.Title = 'Restart to finish setup'; $v.Body = 'The driver is installed. Save your work, then restart this computer.'; $v.Primary = 'Restart now' }
        'Off' {
            if (-not $share) { $v.Title = 'Ready to connect'; $v.Body = 'Start sharing on the other computer first.' + $(if ($Status.Own) { " This computer's own Bluetooth turns off while you're connected." }); $v.Primary = 'Use remote Bluetooth' }
            elseif ($AdapterCount -eq 0) { $v.Title = 'No Bluetooth adapter found'; $v.Body = 'Turn Bluetooth on, or plug in a USB Bluetooth dongle.'; $v.Primary = 'Check again' }
            elseif (-not $AdapterChosen) { $v.Title = 'Choose an adapter'; $v.Body = 'This computer has more than one Bluetooth adapter. Pick the one to share.'; $v.Primary = 'Share Bluetooth' }
            else { $v.Title = 'Ready to share'; $v.Body = "The other computer can use this one's Bluetooth while sharing is on."; $v.Primary = 'Share Bluetooth' }
        }
        'On' {
            $v.Quiet = $true
            $v.Link = if ($Status.Linked) { 'On' } elseif ($share) { 'Busy' } else { 'Off' }
            $v.Primary = if ($share) { 'Stop sharing' } elseif ($Status.Own) { 'Switch back' } else { 'Disconnect' }
            if ($share -and $Status.Linked) { $v.Title = 'Sharing Bluetooth'; $v.Body = "The other computer is using this one's Bluetooth. Keep this window open so the link stays up." }
            elseif ($share) { $v.Title = 'Waiting for the other computer'; $v.Body = 'Press Use remote Bluetooth there. Keep this window open and, on a laptop, the lid up.' }
            elseif ($Status.Linked) { $v.Title = 'Using remote Bluetooth'; $v.Body = 'Connect to your device as if it were next to this computer.' }
            else { $v.Title = 'Link lost'; $v.Body = "The other computer isn't connected. Check that it's still sharing." + $(if ($Status.Own) { " You can switch back to this computer's own Bluetooth at any time." }) }
        }
    }
    return $v
}

# ---------------------------------------------------------------- Window
function Get-Palette([string]$Theme) {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    if (-not $Theme) {
        $light = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction SilentlyContinue).AppsUseLightTheme
        $Theme = if ([System.Windows.SystemParameters]::HighContrast) { 'Contrast' } elseif ($light -eq 0) { 'Dark' } else { 'Light' }
    }
    switch ($Theme) {
        'Contrast' {
            $c = [System.Windows.SystemColors]
            return @{ Name = $Theme; Window = "$($c::WindowColor)"; Surface = "$($c::WindowColor)"; Hover = "$($c::WindowColor)"; Edge = "$($c::WindowTextColor)"; Ink = "$($c::WindowTextColor)"; Sub = "$($c::WindowTextColor)"; Link = "$($c::HighlightColor)"; Fill = "$($c::HighlightColor)"; FillHover = "$($c::HighlightColor)"; OnFill = "$($c::HighlightTextColor)"; Alert = "$($c::WindowTextColor)" }
        }
        'Dark' { return @{ Name = $Theme; Window = '#FF1B1C1F'; Surface = '#FF25272B'; Hover = '#FF2D3035'; Edge = '#FF42464D'; Ink = '#FFF2F3F5'; Sub = '#FFA9AEB6'; Link = '#FF6BA1FF'; Fill = '#FFF2F3F5'; FillHover = '#FFD9DBDF'; OnFill = '#FF17191C'; Alert = '#FFFF9A8F' } }
        default { return @{ Name = $Theme; Window = '#FFFAFAFB'; Surface = '#FFFFFFFF'; Hover = '#FFF0F1F3'; Edge = '#FFD3D6DB'; Ink = '#FF17191C'; Sub = '#FF5A5F67'; Link = '#FF1D5FD1'; Fill = '#FF17191C'; FillHover = '#FF33373E'; OnFill = '#FFFFFFFF'; Alert = '#FFB3261E' } }
    }
}

$script:Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Bluetooth Relay" Width="460" SizeToContent="Height" ResizeMode="CanMinimize" WindowStartupLocation="CenterScreen"
        Background="{Window}" Foreground="{Ink}" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="14"
        UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
    <Style x:Key="Focus"><Setter Property="Control.Template"><Setter.Value><ControlTemplate>
      <Rectangle Margin="-3" RadiusX="9" RadiusY="9" Stroke="{Link}" StrokeThickness="2"/>
    </ControlTemplate></Setter.Value></Setter></Style>
    <Style x:Key="Base" TargetType="Button">
      <Setter Property="FocusVisualStyle" Value="{StaticResource Focus}"/>
      <Setter Property="Height" Value="44"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" CornerRadius="7" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" Padding="{TemplateBinding Padding}">
          <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="Center"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsPressed" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.82"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.42"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Solid" TargetType="Button" BasedOn="{StaticResource Base}">
      <Setter Property="Background" Value="{Fill}"/><Setter Property="BorderBrush" Value="Transparent"/><Setter Property="Foreground" Value="{OnFill}"/>
      <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="{FillHover}"/></Trigger></Style.Triggers>
    </Style>
    <Style x:Key="Outline" TargetType="Button" BasedOn="{StaticResource Base}">
      <Setter Property="Background" Value="{Surface}"/><Setter Property="BorderBrush" Value="{Edge}"/><Setter Property="Foreground" Value="{Ink}"/>
      <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="{Hover}"/></Trigger></Style.Triggers>
    </Style>
    <Style x:Key="Text" TargetType="Button" BasedOn="{StaticResource Base}">
      <Setter Property="Height" Value="30"/><Setter Property="FontWeight" Value="Normal"/><Setter Property="FontSize" Value="13"/><Setter Property="Padding" Value="10,0"/>
      <Setter Property="Background" Value="Transparent"/><Setter Property="BorderThickness" Value="0"/><Setter Property="Foreground" Value="{Sub}"/>
      <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="{Hover}"/><Setter Property="Foreground" Value="{Ink}"/></Trigger></Style.Triggers>
    </Style>
    <Style x:Key="Row" TargetType="Button" BasedOn="{StaticResource Base}">
      <Setter Property="Height" Value="84"/><Setter Property="FontWeight" Value="Normal"/><Setter Property="Padding" Value="18,0"/><Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="Background" Value="{Surface}"/><Setter Property="BorderBrush" Value="{Edge}"/><Setter Property="Foreground" Value="{Ink}"/>
      <Style.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="{Hover}"/></Trigger></Style.Triggers>
    </Style>
    <Style x:Key="Icon" TargetType="Path">
      <Setter Property="Stroke" Value="{Ink}"/><Setter Property="StrokeThickness" Value="1.75"/><Setter Property="StrokeLineJoin" Value="Round"/>
      <Setter Property="StrokeStartLineCap" Value="Round"/><Setter Property="StrokeEndLineCap" Value="Round"/><Setter Property="Width" Value="44"/><Setter Property="Height" Value="36"/>
    </Style>
    <Geometry x:Key="Laptop">M8,6 H36 A2,2 0 0 1 38,8 V26 H6 V8 A2,2 0 0 1 8,6 Z M2,26 H42 V28 A3,3 0 0 1 39,31 H5 A3,3 0 0 1 2,28 Z</Geometry>
    <Geometry x:Key="Desktop">M6,3 H38 A2,2 0 0 1 40,5 V24 A2,2 0 0 1 38,26 H6 A2,2 0 0 1 4,24 V5 A2,2 0 0 1 6,3 Z M22,26 V33 M14,33 H30</Geometry>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="{Ink}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBoxItem">
        <Border x:Name="B" Background="Transparent" CornerRadius="5" Padding="10,8" Margin="4,2"><ContentPresenter/></Border>
        <ControlTemplate.Triggers><Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger></ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Height" Value="40"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="FocusVisualStyle" Value="{StaticResource Focus}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBox">
        <Grid>
          <ToggleButton Focusable="False" ClickMode="Press" IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
            <ToggleButton.Template><ControlTemplate TargetType="ToggleButton">
              <Border x:Name="B" CornerRadius="7" Background="{Surface}" BorderBrush="{Edge}" BorderThickness="1">
                <Path HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,14,0" Data="M0,0 L4.5,4.5 L9,0" Stroke="{Sub}" StrokeThickness="1.5" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
              </Border>
              <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger></ControlTemplate.Triggers>
            </ControlTemplate></ToggleButton.Template>
          </ToggleButton>
          <ContentPresenter Margin="13,0,34,0" VerticalAlignment="Center" IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}" ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"/>
          <Popup x:Name="PART_Popup" Placement="Bottom" VerticalOffset="4" AllowsTransparency="True" Focusable="False" IsOpen="{TemplateBinding IsDropDownOpen}">
            <Border MinWidth="{TemplateBinding ActualWidth}" Background="{Surface}" BorderBrush="{Edge}" BorderThickness="1" CornerRadius="7" Padding="0,2"><ScrollViewer MaxHeight="220" VerticalScrollBarVisibility="Auto"><ItemsPresenter/></ScrollViewer></Border>
          </Popup>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
  </Window.Resources>

  <Grid Margin="28,18,28,24">
    <StackPanel x:Name="RolePanel" Visibility="Collapsed">
      <TextBlock Text="What should this computer do?" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="22" FontWeight="SemiBold"/>
      <TextBlock x:Name="RoleNote" Margin="0,8,0,20" TextWrapping="Wrap" LineHeight="21" Foreground="{Sub}" Text="Run Bluetooth Relay on both computers and choose a different one on each."/>
      <Button x:Name="RoleShare" Style="{StaticResource Row}"><Grid><Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
        <Path Style="{StaticResource Icon}" Data="{StaticResource Laptop}"/>
        <StackPanel Grid.Column="1" Margin="18,0,0,0"><TextBlock Text="Share its Bluetooth" FontWeight="SemiBold"/><TextBlock Margin="0,3,0,0" FontSize="13" Foreground="{Sub}" Text="Choose this on the one near your device."/></StackPanel></Grid></Button>
      <Button x:Name="RoleUse" Margin="0,10,0,4" Style="{StaticResource Row}"><Grid><Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/></Grid.ColumnDefinitions>
        <Path Style="{StaticResource Icon}" Data="{StaticResource Desktop}"/>
        <StackPanel Grid.Column="1" Margin="18,0,0,0"><TextBlock Text="Use another computer's Bluetooth" FontWeight="SemiBold"/><TextBlock Margin="0,3,0,0" FontSize="13" Foreground="{Sub}" Text="Choose this on the one running your app."/></StackPanel></Grid></Button>
    </StackPanel>

    <StackPanel x:Name="MainPanel">
      <TextBlock x:Name="Headline" FontFamily="Segoe UI Variable Display, Segoe UI" FontSize="22" FontWeight="SemiBold" TextWrapping="Wrap" AutomationProperties.LiveSetting="Polite"/>
      <TextBlock x:Name="Body" Margin="0,8,0,0" MinHeight="63" TextWrapping="Wrap" LineHeight="21" Foreground="{Sub}" AutomationProperties.LiveSetting="Polite"/>
      <Grid Margin="0,22,0,0">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <Path x:Name="HereIcon" Style="{StaticResource Icon}"/>
        <Grid Grid.Column="1" Margin="18,0" Height="10" VerticalAlignment="Center">
          <Line X1="0" X2="1" Stretch="Fill" VerticalAlignment="Center" Stroke="{Edge}" StrokeThickness="2"/>
          <Line x:Name="LinkLine" X1="0" X2="1" Stretch="Fill" VerticalAlignment="Center" Stroke="{Link}" StrokeThickness="2" Opacity="0"><Line.RenderTransform><ScaleTransform x:Name="LinkScale"/></Line.RenderTransform></Line>
        </Grid>
        <Path x:Name="ThereIcon" Grid.Column="2" Style="{StaticResource Icon}"/>
      </Grid>
      <Grid Margin="0,12,0,0">
        <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
        <StackPanel><TextBlock Text="This computer" FontSize="13" FontWeight="SemiBold"/><TextBlock x:Name="Here" Margin="0,2,0,0" FontSize="13" Foreground="{Sub}"/></StackPanel>
        <StackPanel Grid.Column="1"><TextBlock Text="Other computer" FontSize="13" FontWeight="SemiBold" TextAlignment="Right"/><TextBlock x:Name="There" Margin="0,2,0,0" FontSize="13" Foreground="{Sub}" TextAlignment="Right"/></StackPanel>
      </Grid>
      <StackPanel x:Name="AdapterPanel" Margin="0,22,0,0" Visibility="Collapsed">
        <TextBlock Text="Bluetooth adapter" FontSize="13" Margin="0,0,0,6"/>
        <ComboBox x:Name="Devices" AutomationProperties.Name="Bluetooth adapter"><ComboBox.ItemTemplate><DataTemplate><TextBlock Text="{Binding Label}" TextTrimming="CharacterEllipsis"/></DataTemplate></ComboBox.ItemTemplate></ComboBox>
      </StackPanel>
      <Grid Margin="0,26,0,0">
        <Grid.ColumnDefinitions><ColumnDefinition x:Name="SecondaryColumn" Width="0"/><ColumnDefinition/></Grid.ColumnDefinitions>
        <Button x:Name="Secondary" Margin="0,0,5,0" Style="{StaticResource Outline}" Visibility="Collapsed"/>
        <Button x:Name="Primary" Grid.Column="1" IsDefault="True" Style="{StaticResource Solid}"/>
      </Grid>
      <Button x:Name="ChangeRole" Margin="0,8,0,-8" HorizontalAlignment="Center" Style="{StaticResource Text}"/>
    </StackPanel>
  </Grid>
</Window>
'@

function New-RelayWindow([string]$Theme) {
    $palette = Get-Palette $Theme
    $xaml = $script:Xaml
    foreach ($name in $palette.Keys) { $xaml = $xaml.Replace("{$name}", $palette[$name]) }
    $window = [System.Windows.Markup.XamlReader]::Parse($xaml)
    $ui = @{ Window = $window; Palette = $palette; LinkState = 'Off' }
    foreach ($name in 'RolePanel', 'RoleNote', 'RoleShare', 'RoleUse', 'MainPanel', 'Headline', 'Body', 'HereIcon', 'ThereIcon', 'LinkLine', 'LinkScale',
        'Here', 'There', 'AdapterPanel', 'Devices', 'SecondaryColumn', 'Secondary', 'Primary', 'ChangeRole') { $ui[$name] = $window.FindName($name) }
    $icon = Join-Path $PSScriptRoot 'BluetoothRelay.ico'
    if (Test-Path -LiteralPath $icon) { $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([uri]$icon, 'None', 'OnLoad') }
    $window.Add_SourceInitialized({ param($w) Set-TitleBar $w })
    return $ui
}
function Initialize-Native {
    if ('BluetoothRelay.Native' -as [type]) { return }
    Add-Type -Namespace BluetoothRelay -Name Native -MemberDefinition @'
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string id);
'@
}
# Blends the normal Windows title bar into the window. Older Windows ignores this.
function Set-TitleBar($Window) {
    Initialize-Native
    $palette = $script:Ui.Palette
    if ($palette.Name -eq 'Contrast') { return }
    $handle = (New-Object System.Windows.Interop.WindowInteropHelper $Window).Handle
    $c = [System.Windows.Media.ColorConverter]::ConvertFromString($palette.Window)
    $dark = [int]($palette.Name -eq 'Dark')
    $color = [int]$c.R + 256 * [int]$c.G + 65536 * [int]$c.B
    [void][BluetoothRelay.Native]::DwmSetWindowAttribute($handle, 20, [ref]$dark, 4)
    [void][BluetoothRelay.Native]::DwmSetWindowAttribute($handle, 35, [ref]$color, 4)
}
function Set-Link([string]$State) {
    $ui = $script:Ui
    if ($ui.LinkState -eq $State) { return }
    $ui.LinkState = $State
    $line = $ui.LinkLine
    $moves = [System.Windows.SystemParameters]::ClientAreaAnimation
    $shape = [System.Windows.Shapes.Shape]::StrokeDashOffsetProperty
    $scaleX = [System.Windows.Media.ScaleTransform]::ScaleXProperty
    $line.BeginAnimation($shape, $null)
    $ui.LinkScale.BeginAnimation($scaleX, $null)
    $line.StrokeDashArray = $null
    $line.Opacity = [int]($State -ne 'Off')
    if ($State -eq 'Busy') {
        $line.StrokeDashArray = [System.Windows.Media.DoubleCollection]::Parse('6 6')
        if ($moves) {
            # Dashes travel from the computer that shares towards the one that uses it.
            $to = if ($script:Config.Role -eq 'Share') { -12 } else { 12 }
            $a = New-Object System.Windows.Media.Animation.DoubleAnimation 0, $to, ([TimeSpan]::FromMilliseconds(900))
            $a.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
            $line.BeginAnimation($shape, $a)
        }
    }
    elseif ($State -eq 'On' -and $moves) {
        $line.RenderTransformOrigin = if ($script:Config.Role -eq 'Share') { '0,0.5' } else { '1,0.5' }
        $a = New-Object System.Windows.Media.Animation.DoubleAnimation 0, 1, ([TimeSpan]::FromMilliseconds(420))
        $a.EasingFunction = New-Object System.Windows.Media.Animation.ExponentialEase -Property @{ EasingMode = 'EaseOut'; Exponent = 5 }
        $ui.LinkScale.BeginAnimation($scaleX, $a)
    }
}
function Show-View($View) {
    $ui = $script:Ui
    $share = $script:Config.Role -eq 'Share'
    $ui.RolePanel.Visibility = 'Collapsed'; $ui.MainPanel.Visibility = 'Visible'
    $ui.Headline.Text = $View.Title
    $ui.Headline.Foreground = if ($View.Problem) { $ui.Palette.Alert } else { $ui.Palette.Ink }
    $ui.Body.Text = $View.Body
    $ui.HereIcon.Data = $ui.Window.Resources[$(if ($share) { 'Laptop' } else { 'Desktop' })]
    $ui.ThereIcon.Data = $ui.Window.Resources[$(if ($share) { 'Desktop' } else { 'Laptop' })]
    $ui.Here.Text = $View.Here; $ui.There.Text = $View.There
    $ui.Primary.Content = $View.Primary
    $ui.Primary.Style = $ui.Window.Resources[$(if ($View.Quiet) { 'Outline' } else { 'Solid' })]
    $ui.Secondary.Content = $View.Secondary
    $ui.Secondary.Visibility = if ($View.Secondary) { 'Visible' } else { 'Collapsed' }
    $ui.SecondaryColumn.Width = if ($View.Secondary) { '*' } else { '0' }
    $ui.Primary.Margin = if ($View.Secondary) { '5,0,0,0' } else { '0' }
    # Enter and Esc pick the safe choice when there are two.
    $ui.Primary.IsDefault = -not $View.Secondary
    $ui.Secondary.IsDefault = [bool]$View.Secondary; $ui.Secondary.IsCancel = [bool]$View.Secondary
    Set-Link $View.Link
}
function Show-RoleChoice([string]$Problem) {
    $ui = $script:Ui
    $ui.MainPanel.Visibility = 'Collapsed'; $ui.RolePanel.Visibility = 'Visible'
    if ($Problem) { $ui.RoleNote.Text = $Problem; $ui.RoleNote.Foreground = $ui.Palette.Alert }
}
function Update-AdapterList {
    $ui = $script:Ui
    if ($script:Config.Role -ne 'Share' -or -not (Test-Installed)) { return }
    $adapters = @(Get-ShareableAdapters)
    $ui.Devices.Items.Clear()
    foreach ($a in $adapters) { [void]$ui.Devices.Items.Add($a) }
    $pick = $adapters | Where-Object { $_.Id -eq $script:Config.SharedAdapterId } | Select-Object -First 1
    if (-not $pick -and $adapters.Count -eq 1) { $pick = $adapters[0] }
    if ($pick) { $script:Config.SharedAdapterId = $pick.Id; $ui.Devices.SelectedItem = $pick }
}
# Redraws from the real state. A problem stays on screen until the next action.
function Update-RelayWindow {
    $ui = $script:Ui
    if (-not $script:Config.Role) { Show-RoleChoice; return }
    if ($script:Prompt) { return }
    $share = $script:Config.Role -eq 'Share'
    $s = Get-RelayStatus
    $script:Mode = $s.Mode
    $chosen = $null -ne $ui.Devices.SelectedItem
    $v = Get-RelayView $s $ui.Devices.Items.Count $chosen
    if ($script:Problem) { $v.Title = $script:Problem.Title; $v.Body = $script:Problem.Body; $v.Problem = $true }
    Show-View $v
    $off = $s.Mode -eq 'Off'
    $ui.AdapterPanel.Visibility = if ($share -and $off -and $ui.Devices.Items.Count -gt 1) { 'Visible' } else { 'Collapsed' }
    $ui.Primary.IsEnabled = -not ($share -and $off -and $ui.Devices.Items.Count -gt 0 -and -not $chosen)
    $ui.ChangeRole.Content = if ($share) { "Use another computer's Bluetooth instead" } else { "Share this computer's Bluetooth instead" }
    $ui.ChangeRole.Visibility = if ($s.Mode -in 'Off', 'Setup') { 'Visible' } else { 'Collapsed' }
}
function Invoke-RelayAction([string]$Title, [string]$FailTitle, [scriptblock]$Action) {
    if ($script:Busy) { return }
    $script:Busy = $true
    $script:Problem = $null
    $ui = $script:Ui
    $ui.Primary.IsEnabled = $false
    $ui.ChangeRole.Visibility = 'Hidden'
    $ui.AdapterPanel.IsEnabled = $false
    $ui.Headline.Foreground = $ui.Palette.Ink
    $ui.Headline.Text = $Title
    $ui.Body.Text = ''
    Set-Link 'Busy'
    try { & $Action }
    catch { $script:Problem = @{ Title = $FailTitle; Body = $_.Exception.Message } }
    finally {
        $script:Busy = $false
        $ui.AdapterPanel.IsEnabled = $true
        $ui.Primary.IsEnabled = $true
        try { Update-RelayWindow }
        catch { $ui.Headline.Text = "Couldn't read the Bluetooth status"; $ui.Body.Text = $_.Exception.Message; Set-Link 'Off' }
    }
}
$script:Report = { param($text) $script:Ui.Body.Text = $text; Wait-Gently 0.05 }
function Invoke-Primary {
    switch ($script:Prompt) {
        'Close' { $script:CloseAnyway = $true; $script:Ui.Window.Close(); return }
        'Remove' { Invoke-Removal; return }
    }
    $share = $script:Config.Role -eq 'Share'
    switch ($script:Mode) {
        'Setup' { Invoke-RelayAction 'Setting up' "Setup didn't finish" { Install-Relay $script:Report; Update-AdapterList } }
        'Restart' { & "$env:SystemRoot\System32\shutdown.exe" /r /t 0 }
        'Off' {
            if (-not $share) { Invoke-RelayAction 'Connecting' "Couldn't connect" { Enable-Relay $script:Report } }
            elseif ($script:Ui.Devices.Items.Count -eq 0) { Invoke-RelayAction 'Checking' "Couldn't check for adapters" { Update-AdapterList } }
            else { Invoke-RelayAction 'Starting' "Couldn't start sharing" { Save-RelayConfig; Start-Sharing $script:Report } }
        }
        'On' {
            if ($share) { Invoke-RelayAction 'Stopping' "Couldn't stop sharing" { Stop-Sharing $script:Report } }
            else { Invoke-RelayAction 'Switching back' "Couldn't switch back" { Disable-Relay $script:Report } }
        }
    }
}
function Set-Role([string]$Role) {
    $script:Config.Role = $Role
    $script:Problem = $null
    Save-RelayConfig
    Invoke-RelayAction 'Checking' "Couldn't read the Bluetooth status" { Update-AdapterList }
}
function Confirm-Close($Event) {
    if ($script:CloseAnyway) { return }
    if ($script:Busy) { $Event.Cancel = $true; return }
    if ($script:Mode -ne 'On') { return }
    $Event.Cancel = $true
    $script:Prompt = 'Close'
    $v = Get-RelayView (Get-RelayStatus)
    $v.Secondary = 'Keep open'; $v.Primary = 'Close anyway'
    if ($script:Config.Role -eq 'Share') { $v.Title = 'Close while still sharing?'; $v.Body = 'This computer may go to sleep and drop the link. To stop sharing properly, keep the window open and press Stop sharing.' }
    else { $v.Title = 'Close while still connected?'; $v.Body = "The link stays up. Open Bluetooth Relay again when you want to end it." + $(if ($v.Primary -and $script:Config.LocalBluetoothIds) { " Until then, this computer's own Bluetooth stays off." }) }
    Show-View $v
}

function New-PlainView([string]$Title, [string]$Body, [string]$Primary, [string]$Secondary) {
    @{ Title = $Title; Body = $Body; Link = 'Off'; Primary = $Primary; Quiet = $true; Secondary = $Secondary; Problem = $false; Here = ''; There = '' }
}
function Show-RemovalPrompt {
    $script:Prompt = 'Remove'
    $driver = if (@(Get-InstalledDrivers).Count -gt 0) { ' and the driver it installed' }
    Show-View (New-PlainView 'Remove Bluetooth Relay?' "This removes the app$driver. Your own Bluetooth is turned back on first if it's off." 'Remove' 'Cancel')
    $script:Ui.ChangeRole.Visibility = 'Collapsed'
}
function Invoke-Removal {
    $ui = $script:Ui
    $script:Busy = $true
    Show-View (New-PlainView 'Removing' '' 'Remove' '')
    $ui.Primary.IsEnabled = $false
    Set-Link 'Busy'
    try {
        $restart = @(Get-InstalledDrivers) -contains 'Use'
        Uninstall-Relay $script:Report
        $script:Prompt = 'Close'
        $next = if ($restart) { 'Restart this computer when convenient to finish removing the driver.' } else { 'You can close this window.' }
        Show-View (New-PlainView 'Bluetooth Relay was removed' $next 'Close' '')
    }
    catch {
        $v = New-PlainView "Couldn't remove Bluetooth Relay" $_.Exception.Message 'Try again' 'Cancel'
        $v.Problem = $true
        Show-View $v
    }
    finally { $script:Busy = $false; $ui.Primary.IsEnabled = $true }
}

$script:Config = Read-RelayConfig
if ($NoGui) { return }

# ---------------------------------------------------------------- Start
$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    try { Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`"$(if ($Uninstall) { ' -Uninstall' })" }
    catch { Write-Verbose 'The administrator prompt was declined.' }
    return
}

# One window at a time. A second launch just brings the first one forward.
$first = $false
$script:Mutex = New-Object System.Threading.Mutex $true, 'Global\BluetoothRelay', ([ref]$first)
if (-not $first) { [void](New-Object -ComObject WScript.Shell).AppActivate('Bluetooth Relay'); return }

try {
    Initialize-Native
    [void][BluetoothRelay.Native]::SetCurrentProcessExplicitAppUserModelID('BluetoothRelay')
    $script:Ui = New-RelayWindow
    $script:Ui.Primary.Add_Click({ Invoke-Primary })
    $script:Ui.Secondary.Add_Click({
            if ($script:Prompt -eq 'Remove') { $script:CloseAnyway = $true; $script:Ui.Window.Close(); return }
            $script:Prompt = $null
            Update-RelayWindow
        })
    $script:Ui.RoleShare.Add_Click({ Set-Role 'Share' })
    $script:Ui.RoleUse.Add_Click({ Set-Role 'Use' })
    $script:Ui.ChangeRole.Add_Click({ Set-Role $(if ($script:Config.Role -eq 'Share') { 'Use' } else { 'Share' }) })
    $script:Ui.Devices.Add_SelectionChanged({
            if (-not $script:Busy -and $script:Ui.Devices.SelectedItem) {
                $script:Config.SharedAdapterId = $script:Ui.Devices.SelectedItem.Id
                Update-RelayWindow
            }
        })
    $script:Ui.Window.Add_Closing({ param($s, $e) Confirm-Close $e })
    $script:Ui.Window.Add_ContentRendered({
            if ($Uninstall -or -not $script:Config.Role) { return }
            Invoke-RelayAction 'Checking' "Couldn't read the Bluetooth status" { Update-AdapterList }
            if ($script:Mode -eq 'On' -and $script:Config.Role -eq 'Share') { Set-KeepAwake $true }
        })
    if ($Uninstall) { Show-RemovalPrompt }
    elseif ($script:Config.Role) { Show-View (New-PlainView 'Checking' '' '' '') }
    else { Show-RoleChoice }
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(5)
    $timer.Add_Tick({
            if ($script:Busy -or $script:Mode -notin 'On', 'Off') { return }
            try { Update-RelayWindow } catch { $script:Ui.Body.Text = $_.Exception.Message }
        })
    $timer.Start()
    [void]$script:Ui.Window.ShowDialog()
    $timer.Stop()
}
catch {
    Add-Type -AssemblyName PresentationFramework
    [void][System.Windows.MessageBox]::Show($_.Exception.Message, 'Bluetooth Relay', 'OK', 'Error')
}
