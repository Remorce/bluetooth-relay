# Opens the real window and presses its real buttons. Runs a temporary copy with its own
# settings folder and no administrator prompt. Installing is replaced by a pretend failure.
param([string]$SaveTo)
$root = Split-Path $PSScriptRoot
$dir = Join-Path ([IO.Path]::GetTempPath()) ('relay-window-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory $dir)
$s = [IO.File]::ReadAllText("$root\BluetoothRelay.ps1").Replace("`r`n", "`n")
function Swap($a, $b) { if (-not $s.Contains($a)) { throw "missing: $a" }; $script:s = $s.Replace($a, $b) }
Swap "Join-Path `$env:LOCALAPPDATA 'BluetoothRelay'" "Join-Path `$PSScriptRoot 'data'"
Swap 'if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {' 'if ($false) {'
Swap "Join-Path `$env:ProgramFiles '" "Join-Path `$PSScriptRoot 'pf\"
Swap "function Install-Relay([scriptblock]`$Report) {" "function Install-Relay([scriptblock]`$Report) {`n    & `$Report 'Downloading...'; Wait-Gently 2; throw 'Simulated download failure.'"
Swap 'Global\BluetoothRelay' ('Local\' + (Split-Path $dir -Leaf))
Swap 'WindowStartupLocation="CenterScreen"' 'WindowStartupLocation="Manual" Left="40" Top="40" ShowActivated="False"'
[IO.File]::WriteAllText("$dir\BluetoothRelay.ps1", $s); Copy-Item "$root\BluetoothRelay.ico" $dir
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing
Add-Type -Namespace E -Name W -MemberDefinition '[DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint f); [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, int[] r);'
$A = [Windows.Automation.AutomationElement]; $T = [Windows.Automation.TreeScope]
$script:fails = 0
function Open-App($extra) {
    $script:p = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$dir\BluetoothRelay.ps1`" $extra"
    $c = New-Object Windows.Automation.AndCondition (New-Object Windows.Automation.PropertyCondition $A::ProcessIdProperty, $p.Id), (New-Object Windows.Automation.PropertyCondition $A::NameProperty, 'Bluetooth Relay')
    $script:win = $null
    foreach ($i in 1..80) { $script:win = $A::RootElement.FindFirst($T::Children, $c); if ($win) { break }; Start-Sleep -Milliseconds 250 }
    if (-not $win) { throw 'the window never appeared' }
}
function Find($id) { $win.FindFirst($T::Descendants, (New-Object Windows.Automation.PropertyCondition $A::AutomationIdProperty, $id)) }
function Press($id) { (Find $id).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Title { $h = Find 'Headline'; if ($h) { $h.Current.Name } }
function Await($n, [scriptblock]$test) {
    foreach ($i in 1..60) { if (& $test) { "PASS $n"; return }; Start-Sleep -Milliseconds 150 }
    "FAIL $n (title: $(Title))"; $script:fails++
}
function Snap($n) {
    if (-not $SaveTo) { return }
    Start-Sleep -Milliseconds 400; $r = New-Object int[] 4; $h = [IntPtr]$win.Current.NativeWindowHandle; [void][E.W]::GetWindowRect($h, $r)
    $b = New-Object Drawing.Bitmap ($r[2] - $r[0]), ($r[3] - $r[1]); $g = [Drawing.Graphics]::FromImage($b); $d = $g.GetHdc(); [void][E.W]::PrintWindow($h, $d, 2); $g.ReleaseHdc($d); $b.Save("$SaveTo\$n.png")
}
try {
    Open-App ''
    Await 'first run asks what this computer should do' { Find 'RoleUse' }; Snap 'role'
    Press 'RoleUse'; Await 'receiving: setup screen' { (Title) -eq 'Set up remote Bluetooth' }; Snap 'setup'
    Press 'ChangeRole'; Await 'the choice can be changed' { (Title) -eq 'Set up sharing' }
    Press 'ChangeRole'; Await 'and changed back' { (Title) -eq 'Set up remote Bluetooth' }
    Press 'Primary'; Await 'busy while working, button off' { (Title) -eq 'Setting up' -and -not (Find 'Primary').Current.IsEnabled }; Snap 'busy'
    Await 'a failure shows in the window' { (Title) -match "Setup didn't finish" -and (Find 'Body').Current.Name -match 'Simulated' -and (Find 'Primary').Current.IsEnabled }
    Await 'the choice was saved' { (Get-Content "$dir\data\config.json" -Raw | ConvertFrom-Json).Role -eq 'Use' }
    $second = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$dir\BluetoothRelay.ps1`""
    Await 'a second launch steps aside' { $second.HasExited }
    $win.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close(); Await 'it closes' { $p.HasExited }
    Open-App '-Uninstall'
    Await 'uninstall asks first' { (Title) -eq 'Remove Bluetooth Relay?' }; Snap 'remove'
    Press 'Secondary'; Await 'cancel leaves everything alone' { $p.HasExited -and (Test-Path "$dir\data\config.json") }
}
finally { foreach ($x in $p, $second) { if ($x -and -not $x.HasExited) { $x.Kill() } }; Start-Sleep -Milliseconds 300; Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
"failures: $script:fails"
exit [int]($script:fails -gt 0)
