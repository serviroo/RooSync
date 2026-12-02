$laneDir = "C:\lane"
New-Item -ItemType Directory -Force -Path $laneDir | Out-Null
$runner = @'
& C:\lane\payload.ps1 *>&1 | Out-File C:\lane\out.txt -Encoding utf8
"done" | Out-File C:\lane\done.txt -Encoding utf8
'@
Set-Content -Path "$laneDir\runner.ps1" -Value $runner -Encoding utf8
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -File C:\lane\runner.ps1"
$principal = New-ScheduledTaskPrincipal -UserId "serviroo" -LogonType Interactive -RunLevel Highest
$task = New-ScheduledTask -Action $action -Principal $principal
Register-ScheduledTask -TaskName "RooSyncLane" -InputObject $task -Force | Out-Null
"bridge-registered"
