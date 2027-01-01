# The real thing in both directions, with real drivers: Linux (in WSL) shares its Bluetooth with
# Windows, then Windows shares with Linux. Only the Bluetooth adapters themselves are pretend.
# Installs drivers, so it only runs on a throwaway GitHub runner.
param([string]$Distro = 'Ubuntu-24.04')
if (-not $env:GITHUB_ACTIONS) { throw 'This installs real drivers. It only runs on GitHub Actions.' }
$root = Split-Path $PSScriptRoot
. (Join-Path $root 'BluetoothRelay.ps1') -NoGui
$env:WSL_UTF8 = '1'
$script:fails = 0
function Check($name, $ok) { if ($ok) { "PASS $name" } else { "FAIL $name"; $script:fails++ } }
function Attempt([scriptblock]$Do) { try { & $Do; '' } catch { $_.Exception.Message } }
$say = { param($t) Write-Host "     $t" }
function Linux([string]$Command, [int]$Seconds = 120) {
    Write-Host "     linux> $Command"
    $r = Invoke-Tool "$env:SystemRoot\System32\wsl.exe" "-d $Distro -u root -- bash -lc `"$Command`"" $Seconds
    if ($r.Output + $r.Error) { Write-Host (("$($r.Output)`n$($r.Error)".Trim() -split "`n" | ForEach-Object { "     | $_" }) -join "`n") }
    return $r
}
$repo = '/mnt/' + $root.Substring(0, 1).ToLower() + $root.Substring(2).Replace('\', '/')
$r = Linux 'uname -r; python3 --version; systemctl is-system-running --wait; true'
$stage = Start-Process wsl.exe -PassThru -WindowStyle Hidden -ArgumentList "-d $Distro -u root -- python3 -B -u $repo/tests/linux_stage.py" -RedirectStandardOutput "$env:RUNNER_TEMP\stage.txt" -RedirectStandardError "$env:RUNNER_TEMP\stage-errors.txt"
[void](Wait-Until { (Get-Content "$env:RUNNER_TEMP\stage.txt" -Raw) -match 'plugged in' } 60)
Get-Content "$env:RUNNER_TEMP\stage.txt", "$env:RUNNER_TEMP\stage-errors.txt"
Check 'Linux has a Bluetooth adapter to share' ((Get-Content "$env:RUNNER_TEMP\stage.txt" -Raw) -match 'plugged in hci')
$linuxAddress = ((Linux 'hostname -I').Output -split ' ')[0]

'--- Linux shares, Windows uses it'
Check 'Linux shares' ((Linux "python3 $repo/linux/bluetooth-relay install && bluetooth-relay share").Ok)
$script:Config.Role = 'Use'
$m = Attempt { Install-Relay $say }; Check "the Windows driver installs ($m)" (-not $m)
Check 'the Windows app sees what Linux shares' (((Get-RemoteAdapters $linuxAddress) -join ',') -eq '1-1')
$script:Config.SharerAddress = $linuxAddress
foreach ($round in 1, 2) {
    $m = Attempt { Enable-Relay $say }
    Check "round ${round}: Windows uses Linux's Bluetooth ($m)" (-not $m -and (Test-RemoteBluetooth))
    Get-PnpDevice -Class Bluetooth -PresentOnly -ErrorAction SilentlyContinue | ForEach-Object { "     $($_.Status)  $($_.FriendlyName)" }
    Check 'Linux shows who is using it' ((Linux 'bluetooth-relay status').Output -match 'In use by')
    $r = Invoke-Tool (Get-Command python).Source "-B `"$PSScriptRoot\ble_client.py`"" 120
    "$($r.Output)`n$($r.Error)".Trim() -split "`n" | ForEach-Object { "     $_" }
    Check "round ${round}: a Bluetooth LE device works through it" $r.Ok
    $m = Attempt { Disable-Relay $say }
    Check "round ${round}: and lets go again ($m)" (-not $m -and -not (Test-RemoteBluetooth))
}
Check 'Linux takes its adapter back' ((Linux 'bluetooth-relay stop; sleep 3; bluetooth-relay status').Output -match 'hci')

'--- Windows shares, Linux uses it'
# Windows needs an adapter of its own to share, so plug a pretend one into it.
$tool = Get-ToolPath
$server = Start-Process python -PassThru -WindowStyle Hidden -ArgumentList "-B `"$PSScriptRoot\fake_adapter.py`" --port 4241 --seconds 900 --device"
Start-Sleep 3
$r = Invoke-Tool $tool '--tcp-port 4241 attach -r 127.0.0.1 -b 1-1 --receive-mode low-latency'; "     $($r.Output) $($r.Error)"
Check 'Windows has an adapter to share' ([bool](Wait-Until { Find-LocalBluetooth } 60))
$script:Config.Role = 'Share'
$m = Attempt { Install-Relay $say }; Check "the Windows sharing service installs ($m)" (-not $m)
$adapters = @(Get-ShareableAdapters); $adapters | Out-String
if ($adapters.Count -gt 0) {
    $script:Config.SharedAdapterId = $adapters[0].Id
    $m = Attempt { Start-Sharing $say }; Check "Windows shares it ($m)" (-not $m -and (Get-RelayStatus).Mode -eq 'On')
    $windowsAddress = ((Linux 'ip route show default').Output -split ' ')[2]
    foreach ($round in 1, 2) {
        $r = Linux "bluetooth-relay use $windowsAddress"
        Check "round ${round}: Linux uses Windows' Bluetooth" ($r.Ok)
        if (-not $r.Ok) { [void](Linux 'dmesg | tail -30') }
        Check 'Windows shows it in use' ((Get-RelayStatus).Linked)
        Check "round ${round}: a Bluetooth LE device works through it" ((Linux "python3 -B $repo/tests/ble_client.py").Ok)
        Check "round ${round}: and switches back" ((Linux 'bluetooth-relay stop').Ok)
    }
    $m = Attempt { Stop-Sharing $say }; Check "Windows stops sharing ($m)" (-not $m -and (Get-RelayStatus).Mode -eq 'Off')
}
else { Check 'Windows lists the adapter as shareable' $false }
if ($script:fails) { [void](Linux 'dmesg | grep -i bluetooth | tail -20; tail -60 /tmp/fake-4240.log; systemctl status bluetooth --no-pager | tail -5') }
$server, $stage | Stop-Process -Force -ErrorAction SilentlyContinue
"failures: $script:fails"
exit [int]($script:fails -gt 0)
