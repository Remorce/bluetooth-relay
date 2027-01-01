# Installs the real drivers, uses them against a pretend adapter, and removes them again.
# This changes the computer and could crash it, so it only runs on a throwaway GitHub runner.
param([Parameter(Mandatory)][ValidateSet('Share', 'Use')][string]$Role)
if (-not $env:GITHUB_ACTIONS) { throw 'This installs real drivers. It only runs on GitHub Actions.' }
$root = Split-Path $PSScriptRoot
. (Join-Path $root 'BluetoothRelay.ps1') -NoGui
$script:fails = 0
function Check($name, $ok) { if ($ok) { "PASS $name" } else { "FAIL $name"; $script:fails++ } }
function Attempt([scriptblock]$Do) { try { & $Do; '' } catch { $_.Exception.Message } }
$say = { param($t) Write-Host "     $t" }
$os = Get-CimInstance Win32_OperatingSystem
"$($os.Caption) $($os.Version) $env:PROCESSOR_ARCHITECTURE"
$script:Config.Role = $Role
$rootsBefore = @(Get-ChildItem Cert:\LocalMachine\Root, Cert:\LocalMachine\TrustedPublisher | ForEach-Object PSPath)

$m = Attempt { Install-Relay $say }
Check "installs ($m)" (-not $m -and (Test-Installed))
Check 'the app remembers that it added the driver' ((Get-InstalledDrivers) -contains $Role)
if (-not (Test-ToolInstalled)) { exit 1 }

if ($Role -eq 'Share') {
    Check 'the sharing service runs' ((Wait-Until { (Get-Service usbipd).Status -eq 'Running' } 20))
    $state = $null; $m = Attempt { $script:state = Get-UsbState }
    Check "its device list can be read ($m)" (-not $m)
    "     USB devices on this runner: $(@($state.Devices).Count), shareable Bluetooth adapters: $(@(Get-ShareableAdapters).Count)"
    $list = Get-RemoteAdapters '127.0.0.1'
    Check 'our own discovery understands the real service' ($null -ne $list -and $list.Count -eq 0)
    Check 'with nothing shared, the window says so' ((Get-RelayStatus).Mode -eq 'Off')
}
else {
    # usbip-win2's development builds add a root certificate whose private key is public, and need
    # Windows' test mode. Make sure the release this app installs does neither.
    $added = @(Get-ChildItem Cert:\LocalMachine\Root, Cert:\LocalMachine\TrustedPublisher | Where-Object { $rootsBefore -notcontains $_.PSPath })
    $added | ForEach-Object { "     new trusted certificate: $($_.PSParentPath -replace '.*\\') $($_.Subject)" }
    Check 'no test certificate is trusted' (-not ($added | Where-Object { $_.PSParentPath -like '*\Root' }) -and -not (Get-ChildItem Cert:\LocalMachine -Recurse | Where-Object { $_.Subject -match 'usbip' }))
    "     Windows test mode: $([string](bcdedit /enum '{current}' | Select-String testsigning))"
    $drivers = Get-ChildItem "$env:SystemRoot\System32\DriverStore\FileRepository\usbip2_*" -Recurse -Include *.sys
    foreach ($d in $drivers) {
        $sig = Get-AuthenticodeSignature $d.FullName
        "     $($d.Name): $($sig.Status), $($sig.SignerCertificate.Subject), issued by $($sig.SignerCertificate.Issuer)"
    }
    Check 'both drivers are signed by Microsoft' ($drivers.Count -ge 2 -and -not ($drivers | Where-Object { $g = Get-AuthenticodeSignature $_.FullName; $g.Status -ne 'Valid' -or $g.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation' }))
    Check 'it asks for a restart' ((Get-RelayStatus).Mode -eq 'Restart')
    $log = Join-Path $env:RUNNER_TEMP 'adapter.log'
    # Not every processor type has these ready-made. Without them, only the adapter itself is tested.
    python -m pip install -q --only-binary :all: bumble bleak
    $device = $LASTEXITCODE -eq 0
    "     Bluetooth LE device available for this test: $device"
    $server = Start-Process python -PassThru -WindowStyle Hidden -ArgumentList "`"$PSScriptRoot\fake_adapter.py`" $(if ($device) { '--device' }) --wakeup --log `"$log`" --seconds 900"
    [void](Wait-Until { $null -ne (Get-RemoteAdapters '127.0.0.1') } 20)
    $tool = Get-ToolPath
    $r = Invoke-Tool $tool 'list -r 127.0.0.1'; "     $($r.Output) $($r.Error)"
    Check 'the real driver can list the pretend adapter' ($r.Output -match '1-1')
    $m = Attempt { Connect-Sharer '127.0.0.1' '1-1' }
    Check "the real driver attaches it in low-latency mode ($m)" (-not $m)
    $p = (Invoke-Tool $tool 'port').Output; $p
    Check 'the driver confirms the mode' ($p -match 'low-latency' -and $p -notmatch 'zero-copy')
    $seen = Wait-Until { Get-PnpDevice -PresentOnly | Where-Object InstanceId -Like 'USB\VID_1209&PID_0001*' } 60
    Check 'Windows sees the USB device' $seen
    Start-Sleep 15
    Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like 'USB\VID_1209*' -or $_.Class -eq 'Bluetooth' } | Format-Table Status, Class, FriendlyName, InstanceId, Problem -AutoSize | Out-String -Width 200
    $works = Test-RemoteBluetooth
    "     Windows started its Bluetooth driver on it: $works"
    Check 'detaching works' (-not (Attempt { Disconnect-Sharer }) -and (Wait-Until { (Invoke-Tool (Get-ToolPath) 'port').Output -notmatch 'usbip://' } 20))

    # Start and stop, exactly as the buttons do it. Without a Bluetooth stack in Windows
    # the right result is a clear failure with everything put back.
    $script:Config.SharerAddress = '127.0.0.1'; $script:Config.WaitSeconds = 60
    foreach ($round in 1..3) {
        $m = Attempt { Enable-Relay $say }
        if ($works) {
            Check "round ${round}: start ($m)" (-not $m -and (Test-RemoteBluetooth))
            Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue | Where-Object InstanceName -Like 'USB\VID_1209*' | ForEach-Object { "     power saving: $($_.Enable)" }
            if ($device) {
                $r = Invoke-Tool (Get-Command python).Source "-B `"$PSScriptRoot\ble_client.py`"" 120
                "$($r.Output)`n$($r.Error)".Trim() -split "`n" | ForEach-Object { "     $_" }
                Check "round ${round}: a Bluetooth LE device works through it" $r.Ok
            }
            $m = Attempt { Disable-Relay $say }; Check "round ${round}: stop ($m)" (-not $m -and -not (Test-RemoteBluetooth))
        }
        else {
            Check "round ${round}: gives up cleanly" ($m -match 'in time' -and -not $script:Config.Engaged -and (Invoke-Tool (Get-ToolPath) 'port').Output -notmatch 'usbip://')
            break
        }
    }
    '--- what Windows asked the adapter'; Get-Content $log | ForEach-Object { ($_ -split ' ', 2)[1] } | Group-Object | Sort-Object Count -Descending | Select-Object -First 60 Count, Name | Format-Table -AutoSize | Out-String
    if ($script:fails) { Get-Content $log -Tail 60 | ForEach-Object { '     ' + $_.Substring(0, [math]::Min(150, $_.Length)) } }
    $server | Stop-Process -Force -ErrorAction SilentlyContinue
}

$tool = Get-ToolPath
$m = Attempt { Uninstall-Relay $say }
Check "uninstalls ($m)" (-not $m)
Check 'the driver is gone' (Wait-Until { -not (Test-Path $tool) } 30)
Check 'the app, shortcuts and settings are gone' (-not (Test-Path $script:InstallDir) -and -not (Test-Path $script:UninstallKey) -and -not (Test-Path $script:DataDir) -and -not (Get-ShortcutPaths | Where-Object { Test-Path $_ }))
"failures: $script:fails"
exit [int]($script:fails -gt 0)
