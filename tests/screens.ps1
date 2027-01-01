# Draws the window's states, with made-up data, onto one picture for looking them over.
#   screens.ps1 -Theme Light | Dark [-Readme]     (-Readme draws the pair used in README.md)
param([string]$Theme = 'Light', [switch]$Readme)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
function Save-Png($bmp, $path) { $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder; $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp)); $f = [IO.File]::Create($path); $enc.Save($f); $f.Close() }
$root = Split-Path $PSScriptRoot
. (Join-Path $root 'BluetoothRelay.ps1') -NoGui
$script:Config = New-RelayConfig
$tiles = @()
function Shot([string]$Role, [scriptblock]$Setup) {
    $script:Config.Role = $Role
    $script:Ui = New-RelayWindow $Theme
    $w = $script:Ui.Window; $w.WindowStartupLocation = 'Manual'; $w.Left = -4000; $w.Top = -4000; $w.ShowInTaskbar = $false; $w.ShowActivated = $false
    & $Setup; $w.Show(); Wait-Gently 0.55
    $g = $w.Content; $W2 = 460; $H2 = [int]($g.ActualHeight + 42)
    $v = New-Object Windows.Media.DrawingVisual; $dc = $v.RenderOpen()
    $dc.DrawRectangle($w.Background, $null, (New-Object Windows.Rect 0, 0, $W2, $H2))
    $dc.DrawRectangle((New-Object Windows.Media.VisualBrush $g -Property @{ Stretch = 'None' }), $null, (New-Object Windows.Rect 28, 18, $g.ActualWidth, $g.ActualHeight)); $dc.Close()
    $r = New-Object Windows.Media.Imaging.RenderTargetBitmap ($W2 * 1.5), ($H2 * 1.5), 144, 144, ([Windows.Media.PixelFormats]::Pbgra32); $r.Render($v)
    $script:tiles += , @{ B = $r; H = $H2 }; $w.Close()
}
function V($mode, $linked, $here, $there, $n = 1, $chosen = $true) { Get-RelayView @{ Own = $here -notmatch '^No '; Mode = $mode; Linked = $linked; Here = $here; There = $there } $n $chosen }
function Extras($text) { $script:Ui.ChangeRole.Content = $text; $script:Ui.ChangeRole.Visibility = 'Visible' }
function NoExtras { $script:Ui.ChangeRole.Visibility = 'Collapsed' }
if ($Readme) {
    Shot 'Share' { Show-View (V 'On' $true 'Bluetooth in use remotely' '192.168.1.20'); NoExtras }
    Shot 'Use' { Show-View (V 'On' $true 'Own Bluetooth off' 'Connected'); NoExtras }
}
else {
    Shot '' { Show-RoleChoice }
    Shot 'Use' { Show-View (V 'Setup' $false 'Not set up' ''); Extras "Share this computer's Bluetooth instead" }
    Shot 'Use' { Show-View (V 'Off' $false 'Own Bluetooth on' 'Not connected'); Extras "Share this computer's Bluetooth instead" }
    Shot 'Use' { Show-View (V 'Off' $false 'Own Bluetooth off' 'Not connected'); $script:Ui.Headline.Text = 'Connecting'; $script:Ui.Body.Text = 'Waiting for Windows to set it up. The first time can take a minute or two...'; $script:Ui.Primary.IsEnabled = $false; Set-Link 'Busy'; $script:Ui.ChangeRole.Visibility = 'Hidden' }
    Shot 'Use' { Show-View (V 'On' $true 'Own Bluetooth off' 'Connected'); NoExtras }
    Shot 'Use' { $v = V 'Off' $false 'Own Bluetooth on' 'Not connected'; $v.Title = "Couldn't connect"; $v.Problem = $true; $v.Body = "The other computer wasn't found. Check that it's on, on the same home network, and that Share Bluetooth has been pressed there.`n`nA VPN is running on this computer. Allow LAN connections in its settings, or turn it off, and try again."; Show-View $v; Extras "Share this computer's Bluetooth instead" }
    Shot 'Share' { Show-View (V 'Off' $false 'Bluetooth not shared' 'Not connected' 2 $true); $script:Ui.AdapterPanel.Visibility = 'Visible'; [void]$script:Ui.Devices.Items.Add([pscustomobject]@{ Label = 'Intel(R) Wireless Bluetooth(R)  [2-3]' }); $script:Ui.Devices.SelectedIndex = 0; Extras "Use another computer's Bluetooth instead" }
    Shot 'Share' { Show-View (V 'On' $false 'Bluetooth shared' 'Not connected'); NoExtras }
    Shot 'Share' { $v = V 'On' $true 'Bluetooth in use remotely' '10.0.0.9'; $v.Title = 'Close while still sharing?'; $v.Body = 'This computer may go to sleep and drop the link. To stop sharing properly, keep the window open and press Stop sharing.'; $v.Primary = 'Close anyway'; $v.Secondary = 'Keep open'; Show-View $v; NoExtras }
    Shot 'Use' { Show-View (V 'Off' $false 'No Bluetooth of its own' 'Not connected'); Extras "Share this computer's Bluetooth instead" }
    Shot 'Use' { Show-View (V 'On' $true 'No Bluetooth of its own' 'Connected'); NoExtras }
    Shot 'Use' { Show-RemovalPrompt; NoExtras }
}
$cols = [math]::Min(3, $tiles.Count)
$rowH = @(for ($i = 0; $i -lt $tiles.Count; $i += $cols) { ($tiles[$i..($i + $cols - 1)] | ForEach-Object { $_.H } | Measure-Object -Maximum).Maximum })
$v = New-Object Windows.Media.DrawingVisual; $dc = $v.RenderOpen(); $tw = $cols * 480 + 20; $th = ($rowH | Measure-Object -Sum).Sum + 20 * ($rowH.Count + 1)
$dc.DrawRectangle($(if ($Readme) { [Windows.Media.Brushes]::Transparent } else { [Windows.Media.Brushes]::Gray }), $null, (New-Object Windows.Rect 0, 0, $tw, $th)); $y = 20
for ($i = 0; $i -lt $tiles.Count; $i++) { $c = $i % $cols; $r = [math]::Floor($i / $cols); if ($i -gt 0 -and $c -eq 0) { $y += $rowH[$r - 1] + 20 }; $dc.DrawImage($tiles[$i].B, (New-Object Windows.Rect (20 + $c * 480), $y, 460, $tiles[$i].H)) }
$dc.Close(); $r = New-Object Windows.Media.Imaging.RenderTargetBitmap ([int]($tw * 1.25)), ([int]($th * 1.25)), 120, 120, ([Windows.Media.PixelFormats]::Pbgra32); $r.Render($v)
$folder = Join-Path $root $(if ($Readme) { 'docs' } else { 'out' }); [void](New-Item -ItemType Directory -Force $folder)
Save-Png $r (Join-Path $folder "$(if ($Readme) { 'window' } else { 'sheet' })-$($Theme.ToLower()).png"); "$Theme done, $($tiles.Count) states"
