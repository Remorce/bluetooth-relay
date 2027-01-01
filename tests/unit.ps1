# Simulated tests. Nothing is installed and no Bluetooth device is changed.
#   unit.ps1 -Part download | network | logic     (no -Part runs them all)
param([string]$Part)
$app = Join-Path (Split-Path $PSScriptRoot) 'BluetoothRelay.ps1'
$script:fails = 0
function Check($name, $ok) { if ($ok) { "PASS $name" } else { "FAIL $name"; $script:fails++ } }
$errors = $null
[void][Management.Automation.Language.Parser]::ParseFile($app, [ref]$null, [ref]$errors)
Check 'script parses' ($errors.Count -eq 0)
. $app -NoGui
$work = Join-Path ([IO.Path]::GetTempPath()) ('relay-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory $work)
$script:DataDir = Join-Path $work 'data'
$script:ConfigPath = Join-Path $script:DataDir 'config.json'
$script:Config = New-RelayConfig
$quiet = { }

if (-not $Part -or $Part -eq 'download') {
    '--- official downloads (checked, never run)'
    foreach ($k in $script:Packages.Keys) {
        $file = Save-Package $script:Packages[$k] $work
        Check "$k matches its fingerprint and is signed" ((Get-AuthenticodeSignature $file).Status -eq 'Valid')
    }
    $bad = $script:Packages.ShareAMD64.Clone(); $bad.Hash = 'ff'
    $m = ''; try { Save-Package $bad $work } catch { $m = $_.Exception.Message }
    Check 'a changed file is rejected' ($m -match 'fingerprint' -and -not (Test-Path (Join-Path $work $bad.File)))
}

if (-not $Part -or $Part -eq 'network') {
    '--- finding the other computer'
    $servers = @{ mixed = 43240; empty = 43241; hostile = 43242 }.GetEnumerator() | ForEach-Object {
        Start-Process python -PassThru -WindowStyle Hidden -ArgumentList "`"$PSScriptRoot\fake_adapter.py`" --mode $($_.Key) --port $($_.Value) --seconds 60"
    }
    try {
        $script:Port = 43242; [void](Wait-Until { $null -ne (Get-RemoteAdapters '127.0.0.1') } 15)
        $h = Get-RemoteAdapters '127.0.0.1'
        Check 'malformed adapter names are ignored' (($h -join ',') -eq '1-1.4')
        $script:Port = 43240; $a = Get-RemoteAdapters '127.0.0.1'
        Check 'only Bluetooth adapters are listed' (($a -join ',') -eq '2-3,2-10')
        $script:Config.SharerAddress = '127.0.0.1'
        Check 'the last address is tried first' ((Find-Sharer $quiet) -eq '127.0.0.1')
        $script:Port = 43241; $e = Get-RemoteAdapters '127.0.0.1'
        Check 'sharing nothing differs from not being there' ($null -ne $e -and @($e).Count -eq 0)
        $script:Port = 43299; Check 'nothing there gives null' ($null -eq (Get-RemoteAdapters '127.0.0.1'))
    }
    finally { $servers | Stop-Process -Force -ErrorAction SilentlyContinue }
    $script:Config.SharerAddress = '1.2.3.4 --evil'
    $m = ''; try { [void](Find-Sharer $quiet) } catch { $m = $_.Exception.Message }
    Check 'a full scan that finds nothing explains itself' ($m -match "wasn't found")
}

if (-not $Part -or $Part -eq 'logic') {
    '--- basics'
    $script:Config.Role = 'Use'; $script:Config.LocalBluetoothIds = @('one'); Save-RelayConfig
    $back = Read-RelayConfig
    Check 'settings survive a round trip' ($back.Role -eq 'Use' -and @($back.LocalBluetoothIds).Count -eq 1)
    $script:Config.LocalBluetoothIds = @(); Save-RelayConfig
    Check 'an empty adapter list survives too' (@((Read-RelayConfig).LocalBluetoothIds).Count -eq 0)
    $t = Invoke-Tool "$env:SystemRoot\System32\cmd.exe" '/c echo hi& echo bad 1>&2& exit 3'
    Check 'tool output and exit code are captured' ($t.Output -eq 'hi' -and $t.Error -eq 'bad' -and $t.Code -eq 3)

    '--- installing and removing, simulated'
    $script:InstallDir = Join-Path $work 'pf'; $script:UninstallKey = 'HKCU:\Software\BluetoothRelayTest-' + [guid]::NewGuid().ToString('N')
    function Get-ShortcutPaths { Join-Path $work 'Relay.lnk' }
    $keptRemoveDriver = ${function:Remove-Driver}; $script:removed = @()
    function Remove-Driver([string]$Role) { $script:removed += "<$Role>" }
    $script:Config.Role = 'Use'; Install-App
    Check 'the app is copied, with a shortcut and a Settings entry' ((Test-AppInstalled) -and (Test-Path (Get-ShortcutPaths)) -and (Get-ItemProperty $script:UninstallKey).UninstallString -match '-Uninstall$')
    Check 'a driver that was already there is not claimed' (@(Get-InstalledDrivers).Count -eq 0)
    function Test-ToolInstalled { $false }
    Uninstall-Relay $quiet
    Check 'so uninstalling leaves it alone' ($script:removed.Count -eq 0)
    Check 'and nothing of the app is left' (-not (Test-Path $script:InstallDir) -and -not (Test-Path $script:UninstallKey) -and -not (Test-Path (Get-ShortcutPaths)) -and -not (Test-Path $script:DataDir))
    Install-App; Set-ItemProperty $script:UninstallKey -Name InstalledDrivers -Value ([string[]]@('Share', 'Use')) -Type MultiString; Uninstall-Relay $quiet
    Check 'drivers the app added are removed' (($script:removed -join '') -eq '<Share><Use>')
    ${function:Remove-Driver} = $keptRemoveDriver
    Check 'uninstall commands with and without options are understood' ((Get-ProgramPath '"C:\A b\un.exe" /LOG') -eq 'C:\A b\un.exe' -and (Get-ProgramPath '"C:\A b\un.exe"') -eq 'C:\A b\un.exe' -and (Get-ProgramPath 'C:\A b\un.exe /LOG') -eq 'C:\A b\un.exe')
    $m = ''; try { Remove-Driver '' } catch { $m = 'refused' }; Check 'an unknown driver name is refused' ($m -eq 'refused')

    '--- reading this computer''s adapters'
    $script:radios = @()
    function Get-PnpDevice { param($Class, $InstanceId, [switch]$PresentOnly) $script:radios | Where-Object { -not $InstanceId -or $_.InstanceId -eq $InstanceId } }
    function Radio($id, $code = 0) { [pscustomobject]@{ InstanceId = $id; Status = $(if ($code) { 'Error' } else { 'OK' }); ConfigManagerErrorCode = $code } }
    Check 'no adapter' ((Get-LocalBluetoothState) -eq 'None' -and @(Find-LocalBluetooth).Count -eq 0)
    $script:radios = @((Radio 'USB\A'), (Radio 'PCI\B'), (Radio 'USB\C' 22), (Radio 'BTH\MS_BTHLE\1'))
    Check 'several adapters: only working radios are picked' ((@(Find-LocalBluetooth) -join ',') -eq 'USB\A,PCI\B')
    $script:changed = @()
    function Disable-PnpDevice { param($InstanceId, [switch]$Confirm) $script:changed += "off $InstanceId" }
    function Enable-PnpDevice { param($InstanceId, [switch]$Confirm) $script:changed += "on $InstanceId" }
    $script:Config.LocalBluetoothIds = @('USB\A', 'PCI\B', 'USB\GONE')
    Set-LocalBluetooth $false; Set-LocalBluetooth $true
    Check 'all are switched, unplugged ones skipped' (($script:changed -join ',') -eq 'off USB\A,off PCI\B,on USB\A,on PCI\B')
    $script:port = 'usbip://10.0.0.5:3240/2-3'
    function Get-ToolPath { 'C:\fake\tool.exe' }
    function Invoke-Tool([string]$Exe, [string]$Arguments, [int]$TimeoutSeconds) { [pscustomobject]@{ Ok = $true; Output = $script:port; Error = ''; Code = 0 } }
    Check 'own adapters are not taken for the remote one' (-not (Test-RemoteBluetooth))
    $script:radios += Radio 'USB\REMOTE'; Check 'the remote one is recognised' (Test-RemoteBluetooth)
    $script:port = ''; Check 'a dongle plugged in here is not remote' (-not (Test-RemoteBluetooth))

    '--- receiving, simulated'
    $script:log = @(); $script:ownOn = $true; $script:hasOwn = $true; $script:remoteOn = $false; $script:attachOk = $true; $script:appears = $true
    $script:modeText = 'low-latency'; $script:remote = @('2-3'); $script:toolDead = $false; $script:enableOk = $true
    function Test-ToolInstalled { $true }
    function Test-AppInstalled { $true }
    function Find-LocalBluetooth { if ($script:hasOwn) { 'USB\OWN' } }
    function Disable-RemotePowerSaving { $script:log += 'awake' }
    function Set-LocalBluetooth([bool]$Enabled) { $script:log += "own=$Enabled"; if ($Enabled -and -not $script:enableOk) { throw 'enable failed' }; $script:ownOn = $Enabled }
    function Get-LocalBluetoothState { if (-not $script:hasOwn) { 'None' } elseif ($script:ownOn) { 'On' } else { 'Off' } }
    function Test-RemoteBluetooth { $script:remoteOn }
    function Find-Sharer { '10.0.0.5' }
    function Get-RemoteAdapters { return , $script:remote }
    function Result($ok, $out = '', $err = '') { [pscustomobject]@{ Ok = $ok; Output = $out; Error = $err; Code = [int](-not $ok) } }
    function Invoke-Tool([string]$Exe, [string]$Arguments, [int]$TimeoutSeconds) {
        if ($script:toolDead) { throw 'tool dead' }
        $script:log += $Arguments
        if ($Arguments -like 'attach -r*') { if ($script:attachOk) { $script:remoteOn = $script:appears; return Result $true 'ok' }; return Result $false '' 'refused' }
        if ($Arguments -eq 'port') { return Result $true "-> mode: $script:modeText" }
        if ($Arguments -like 'detach*') { $script:remoteOn = $false }
        return Result $true
    }
    $script:Config = New-RelayConfig; $script:Config.Role = 'Use'; $script:Config.WaitSeconds = 1
    Enable-Relay $quiet
    Check 'start swaps the adapters' (-not $ownOn -and $remoteOn -and (Get-RelayStatus).Mode -eq 'On')
    Check 'it always attaches in low-latency mode' ($log -contains 'attach -r 10.0.0.5 -b 2-3 --receive-mode low-latency')
    Check 'power saving is turned off for it' ($log -contains 'awake')
    Check 'own Bluetooth goes off first' ($log[0] -eq 'own=False')
    Check 'the swap is saved for after a crash' ((Read-RelayConfig).Engaged -and (Read-RelayConfig).LocalBluetoothIds -contains 'USB\OWN')
    Disable-Relay $quiet
    Check 'stop restores it and forgets the swap' ($ownOn -and -not $remoteOn -and -not (Read-RelayConfig).Engaged -and (Get-RelayStatus).Mode -eq 'Off')
    $remote = @('2-3', '2-10'); $log = @(); Enable-Relay $quiet; Check 'two shared adapters: the first is used' ($log -contains 'attach -r 10.0.0.5 -b 2-3 --receive-mode low-latency'); Disable-Relay $quiet
    function Attempt { $script:log = @(); $script:m = ''; try { Enable-Relay $quiet } catch { $script:m = $_.Exception.Message } }
    $remote = @(); Attempt; Check 'nothing shared: own Bluetooth is never touched' ($m -match 'Press Share Bluetooth there' -and -not ($log -match 'own='))
    $remote = @('2-3'); $attachOk = $false; Attempt; Check 'refused: put back' ($ownOn -and $m -match 'refused' -and $m -match 'back on')
    $attachOk = $true; $appears = $false; Attempt; Check 'never appears: put back' ($ownOn -and $m -match 'in time')
    $appears = $true; $modeText = 'zero-copy'; Attempt; Check 'unsafe mode: disconnected and put back' ($ownOn -and -not $remoteOn -and $m -match 'unsafe')
    $modeText = 'low-latency'; Enable-Relay $quiet; $toolDead = $true; $remoteOn = $false; Disable-Relay $quiet; Check 'stop works even if the tool is broken' $ownOn; $toolDead = $false
    Enable-Relay $quiet; $enableOk = $false; try { Disable-Relay $quiet } catch { $m = $_.Exception.Message }
    Check 'a failed restore can be retried' ($script:Config.Engaged -and (Get-RelayStatus).Mode -eq 'On'); $enableOk = $true; Disable-Relay $quiet; Check 'and then succeeds' ($ownOn -and -not $script:Config.Engaged)
    $hasOwn = $false; $log = @(); Enable-Relay $quiet; Check 'no Bluetooth of its own: still connects' ($remoteOn -and -not ($log -match 'own=')); Disable-Relay $quiet
    $attachOk = $false; Attempt; Check 'and a failure makes no claim about it' ($m -match 'refused' -and $m -notmatch 'back on'); $attachOk = $true; $hasOwn = $true
    $script:Config.InstalledAtBoot = Get-BootStamp; Check 'asks for a restart after installing the driver' ((Get-RelayStatus).Mode -eq 'Restart'); $script:Config.InstalledAtBoot = ''

    '--- the window, simulated'
    $script:Ui = New-RelayWindow 'Light'
    function Refresh { Update-AdapterList; Update-RelayWindow }
    Refresh; Check 'idle' ($Ui.Headline.Text -eq 'Ready to connect' -and $Ui.LinkState -eq 'Off')
    $attachOk = $false; Invoke-Primary; Check 'a failure shows in the window' ($Ui.Headline.Text -match "Couldn't connect" -and $Ui.Body.Text -match 'refused' -and $Ui.Primary.IsEnabled)
    Update-RelayWindow; Check 'and stays until the next action' ($Ui.Headline.Text -match "Couldn't connect")
    $attachOk = $true; Invoke-Primary; Check 'retrying works' ($Ui.Headline.Text -eq 'Using remote Bluetooth' -and $Ui.LinkState -eq 'On' -and $Ui.Primary.Content -eq 'Switch back')
    $e = New-Object ComponentModel.CancelEventArgs; Confirm-Close $e; Check 'closing while on asks first, and Enter keeps it open' ($e.Cancel -and $Ui.Secondary.Content -eq 'Keep open' -and $Ui.Secondary.IsDefault -and -not $Ui.Primary.IsDefault)
    $script:Prompt = $null; $remoteOn = $false; Refresh; Check 'a lost link shows' ($Ui.Headline.Text -eq 'Link lost')
    Invoke-Primary; Check 'switching back works' ($ownOn -and $Ui.Headline.Text -eq 'Ready to connect')
    Show-RemovalPrompt; Check 'removal asks first, and Enter cancels' ($Ui.Headline.Text -match '^Remove' -and $Ui.Secondary.IsDefault); $script:Prompt = $null

    '--- sharing, simulated'
    $script:Config.Role = 'Share'; $script:guid = $null; $script:client = $null; $script:visible = $true; $script:extra = $false
    function Get-BluetoothUsbIds { if ($script:visible) { 'VID_8087&PID_0026' }; if ($script:extra) { 'VID_0A12&PID_0001' } }
    function Get-Service { [pscustomobject]@{ Status = 'Running' } }
    function Invoke-Tool([string]$Exe, [string]$Arguments, [int]$TimeoutSeconds) {
        $script:log += $Arguments
        if ($Arguments -eq 'state') {
            $devices = @(
                @{ BusId = '1-4'; ClientIPAddress = $null; Description = 'USB Camera'; InstanceId = 'USB\VID_1111&PID_2222\5&1'; PersistedGuid = $null },
                @{ BusId = '2-3'; ClientIPAddress = $script:client; Description = 'Built-in Bluetooth'; InstanceId = 'USB\VID_8087&PID_0026\5&2'; PersistedGuid = $script:guid },
                @{ BusId = $null; ClientIPAddress = $null; Description = 'Old'; InstanceId = 'USB\VID_8087&PID_0026\x'; PersistedGuid = 'g' })
            if ($script:extra) { $devices += @{ BusId = '3-1'; ClientIPAddress = $null; Description = 'Dongle'; InstanceId = 'USB\VID_0A12&PID_0001\9'; PersistedGuid = $null } }
            return Result $true (@{ Devices = $devices } | ConvertTo-Json -Depth 4)
        }
        if ($Arguments -like 'bind*') { $script:guid = 'abc' }
        if ($Arguments -like 'unbind*') { $script:guid = $null }
        if ($Arguments -like 'detach*') { $script:client = $null }
        return Result $true
    }
    $script:extra = $true; $script:Ui = New-RelayWindow 'Dark'; Refresh
    Check 'two adapters: asks which one' ($Ui.AdapterPanel.Visibility -eq 'Visible' -and -not $Ui.Primary.IsEnabled -and $Ui.Headline.Text -eq 'Choose an adapter')
    $script:extra = $false; Refresh; Check 'one adapter: picked, no dropdown' ($Ui.AdapterPanel.Visibility -eq 'Collapsed' -and $script:Config.SharedAdapterId -eq 'USB\VID_8087&PID_0026\5&2')
    $log = @(); Start-Sharing $quiet; Check 'start shares it' ($log -contains 'bind --busid 2-3' -and (Get-RelayStatus).Mode -eq 'On')
    $client = '10.0.0.9'; $visible = $false; Check 'it is tracked while in use remotely' ((Get-RelayStatus).There -match '10.0.0.9')
    Stop-Sharing $quiet; $visible = $true; Check 'stop releases it' ($null -eq $guid -and $null -eq $client -and (Get-RelayStatus).Mode -eq 'Off')
}
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
"failures: $script:fails"
exit [int]($script:fails -gt 0)
