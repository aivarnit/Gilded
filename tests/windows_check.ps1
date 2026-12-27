# Checks a built Gilded.exe on a Windows machine (used by the tests workflow):
#   1. Microsoft Defender finds nothing in the file
#   2. the app starts and its window loads
# Defender's settings are changed for this machine, so run it only on a throwaway one.
param([Parameter(Mandatory)][string]$Exe)
$ErrorActionPreference = "Stop"
$Exe = (Resolve-Path $Exe).Path
Write-Host "$Exe  $((Get-FileHash $Exe).Hash)"

Set-MpPreference -SubmitSamplesConsent NeverSend   # never upload the file anywhere
$cmd = "$env:ProgramFiles\Windows Defender\MpCmdRun.exe"
& $cmd -SignatureUpdate | Out-Host
Get-MpComputerStatus | Select-Object AntivirusSignatureVersion, RealTimeProtectionEnabled, BehaviorMonitorEnabled | Format-List | Out-Host
& $cmd -Scan -ScanType 3 -File $Exe -DisableRemediation | Out-Host
$scan = $LASTEXITCODE
if ($scan -ne 0) { Write-Host "::error::Microsoft Defender flagged or could not scan $Exe (exit code $scan)"; exit 1 }

$log = "$env:APPDATA\Gilded\gilded.log"
Remove-Item $log -ErrorAction SilentlyContinue
$app = Start-Process $Exe -PassThru
$loaded = $false
foreach ($i in 1..60) {
    Start-Sleep 1
    if ((Test-Path $log) -and (Select-String -Path $log -Pattern "window loaded" -Quiet)) { $loaded = $true; break }
    if ($app.HasExited) { break }
}
if (-not $app.HasExited) { Start-Sleep 5 }   # give Defender time to object to what it does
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
Write-Host "OK: nothing found, and the window opened."
