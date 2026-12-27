# Checks a built Gilded.exe on a Windows machine (used by the tests workflow):
#   1. Microsoft Defender finds nothing in the file
#   2. the app starts, installs the addon and downloads prices into a pretend WoW folder, and
#      its window loads, all with Defender's live protection on
# A picture of the window is saved as window.png.
# Defender's settings are changed for this machine, so run it only on a throwaway one.
param([Parameter(Mandatory)][string]$Exe)
$ErrorActionPreference = "Stop"
$Exe = (Resolve-Path $Exe).Path
Write-Host "$Exe  $((Get-FileHash $Exe).Hash)"

# GitHub's machines exclude every drive and switch live protection off: undo that, as on a home PC
(Get-MpPreference).ExclusionPath | Where-Object { $_ } | ForEach-Object { Remove-MpPreference -ExclusionPath $_ }
Set-MpPreference -DisableRealtimeMonitoring $false -DisableBehaviorMonitoring $false `
    -SubmitSamplesConsent NeverSend   # never upload the file anywhere
Start-Sleep 10
$cmd = "$env:ProgramFiles\Windows Defender\MpCmdRun.exe"
& $cmd -SignatureUpdate | Out-Host
Get-MpComputerStatus | Select-Object AntivirusSignatureVersion, RealTimeProtectionEnabled, BehaviorMonitorEnabled | Format-List | Out-Host
& $cmd -Scan -ScanType 3 -File $Exe -DisableRemediation | Out-Host
$scan = $LASTEXITCODE
if ($scan -ne 0) { Write-Host "::error::Microsoft Defender flagged or could not scan $Exe (exit code $scan)"; exit 1 }

$addon = "C:\World of Warcraft\_forever_\Interface\AddOns\Gilded"
New-Item -ItemType Directory -Force (Split-Path $addon) | Out-Null
$log = "$env:APPDATA\Gilded\gilded.log"
Remove-Item $log -ErrorAction SilentlyContinue
$app = Start-Process $Exe -PassThru
$loaded = $false
foreach ($i in 1..60) {
    Start-Sleep 1
    if ((Test-Path $log) -and (Select-String -Path $log -Pattern "window loaded" -Quiet)) { $loaded = $true; break }
    if ($app.HasExited) { break }
}
if (-not $app.HasExited) { Start-Sleep 25 }   # the price download, and time for Defender to object
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$area = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$pic = New-Object System.Drawing.Bitmap $area.Width, $area.Height
[System.Drawing.Graphics]::FromImage($pic).CopyFromScreen($area.Location, [System.Drawing.Point]::Empty, $area.Size)
$pic.Save("$PWD\window.png")
if (Test-Path $log) { Get-Content $log | Out-Host }
$app.Refresh()
$exited = $app.HasExited
$title = if ($exited) { "" } else { $app.MainWindowTitle }
if (-not $exited) { Stop-Process -Id $app.Id }
Get-MpThreatDetection | Format-List ThreatID, Resources, InitialDetectionTime | Out-Host
$threats = @(Get-MpThreat)
$threats | Format-List ThreatName, SeverityID, Resources | Out-Host
if ($threats.Count) { Write-Host "::error::Microsoft Defender flagged the running app"; exit 1 }
if ($exited -or -not $loaded -or $title -ne "Gilded") { Write-Host "::error::the window didn't open (exited: $exited, loaded: $loaded, title: '$title')"; exit 1 }
$prices = Get-Content "$addon\Data\SyncData.lua" -TotalCount 5 -ErrorAction SilentlyContinue | Out-String
if (-not (Test-Path "$addon\Gilded.toc") -or $prices -notmatch "GildedSyncData = \{") { Write-Host "::error::the addon or its prices weren't written"; exit 1 }
Write-Host "OK: nothing found, the addon was installed and the window opened."
