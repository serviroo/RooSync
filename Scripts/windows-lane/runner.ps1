$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$leaf = Split-Path $Root -Leaf
if ($leaf -cnotmatch '^RooSyncLane-([0-9a-f]{16})$') { [Console]::Error.WriteLine("refusing: $Root is not a RooSyncLane run directory"); exit 2 }
$runId = $Matches[1]
$full = [IO.Path]::GetFullPath($Root).TrimEnd('\')
if ([IO.Path]::GetFullPath((Split-Path $full -Parent)).TrimEnd('\') -cne [IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\')) { [Console]::Error.WriteLine('refusing: run root is not a direct child of the user profile'); exit 2 }
$boot = @(Get-Disk | Where-Object IsBoot)
$zero = Get-Disk -Number 0
if ($env:COMPUTERNAME -ine 'CS2-GEN4' -or $boot.Count -ne 1 -or $boot[0].FriendlyName -cne 'HP SSD FX700 1TB' -or $zero.OperationalStatus -ne 'Offline') { [Console]::Error.WriteLine('refusing: not the disposable test Windows'); exit 2 }
$code = 1
try {
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $Root 'lane-runner.ps1') *>&1 | Out-File (Join-Path $Root 'log.txt') -Encoding utf8
    $code = $LASTEXITCODE
} catch {
    $_ | Out-String | Out-File (Join-Path $Root 'log.txt') -Encoding utf8
    $code = 1
}
$cleanupFailed = $false
try {
    Get-CimInstance Win32_Process -Filter "Name='roosync.exe' or Name='roosync-engine.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -ceq (Join-Path $full 'roosync.exe') -or $_.ExecutablePath -ceq (Join-Path $full 'roosync-engine.exe') } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
} catch { $cleanupFailed = $true }
if ($code -eq 0 -and $cleanupFailed) { $code = 1 }
try {
    $tmp = Join-Path $Root 'done.txt.tmp'
    [IO.File]::WriteAllText($tmp, "$runId $code`r`n", [Text.Encoding]::ASCII)
    [IO.File]::Move($tmp, (Join-Path $Root 'done.txt'))
} catch { exit 1 }
exit $code
