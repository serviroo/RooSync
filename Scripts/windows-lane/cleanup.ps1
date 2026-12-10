param([Parameter(Mandatory = $true)][string]$RunId)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if ($RunId -cnotmatch '^[0-9a-f]{16}$') { throw "refusing: run id '$RunId' is not 16 lowercase hex characters" }
$boot = @(Get-Disk | Where-Object IsBoot)
$zero = Get-Disk -Number 0
if ($env:COMPUTERNAME -ine 'CS2-GEN4' -or $boot.Count -ne 1 -or $boot[0].FriendlyName -cne 'HP SSD FX700 1TB' -or $zero.OperationalStatus -ne 'Offline') {
    throw 'refusing: this is not the disposable test Windows'
}
$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$interactive = (Get-CimInstance Win32_ComputerSystem).UserName
if (-not $interactive) { throw 'refusing: no interactive user is signed in' }
if (($interactive -split '\\')[-1] -cne ($me -split '\\')[-1]) { throw "refusing: ssh identity $me differs from the interactive user $interactive" }

$root = Join-Path $env:USERPROFILE "RooSyncLane-$RunId"
$full = [IO.Path]::GetFullPath($root).TrimEnd('\')
if ([IO.Path]::GetFullPath((Split-Path $full -Parent)).TrimEnd('\') -cne [IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\')) {
    throw "refusing: $full is not a direct child of the signing user's own profile"
}
$taskName = "RooSyncLane-$RunId"
$exePath = Join-Path $full 'roosync.exe'
$engPath = Join-Path $full 'roosync-engine.exe'
$drvPath = Join-Path $full 'uiadriver.exe'
$runnerPath = Join-Path $full 'runner.ps1'
$problems = @()

$task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($task) {
    $verified = $false
    try {
        if (@($task.Actions).Count -ne 1) { throw "task $taskName has more than one action" }
        $action = $task.Actions[0]
        if ($action.Execute -cne 'powershell.exe') { throw "task $taskName action executable is $($action.Execute)" }
        $expectedArgs = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $runnerPath
        if ($action.Arguments -cne $expectedArgs) { throw "task $taskName action arguments are not the owned runner" }
        if ($task.Principal.LogonType -ne 'Interactive' -or $task.Principal.RunLevel -ne 'Limited') { throw "task $taskName principal is not the limited interactive one" }
        $interactiveSid = ([System.Security.Principal.NTAccount]$interactive).Translate([System.Security.Principal.SecurityIdentifier]).Value
        $ownerId = $task.Principal.UserId
        $ownerSid = $ownerId
        if ($ownerId -cnotmatch '^S-1-') {
            $ownerSid = ([System.Security.Principal.NTAccount]$ownerId).Translate([System.Security.Principal.SecurityIdentifier]).Value
        }
        if ($ownerSid -cne $interactiveSid) { throw "task $taskName owner sid $ownerSid is not the signed-in user's sid $interactiveSid" }
        $verified = $true
    } catch {
        $problems += "task verification failed: $($_.Exception.Message)"
    }
    if ($verified) {
        if ((Get-ScheduledTask -TaskName $taskName).State -eq 'Running') {
            Stop-ScheduledTask -TaskName $taskName -ErrorAction Stop
            $deadline = (Get-Date).AddSeconds(20)
            while ((Get-Date) -lt $deadline -and (Get-ScheduledTask -TaskName $taskName).State -eq 'Running') {
                Start-Sleep -Milliseconds 500
            }
            if ((Get-ScheduledTask -TaskName $taskName).State -eq 'Running') { $problems += "task $taskName did not stop" }
        }
        try {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
        } catch {
            $problems += "could not unregister the verified task: $($_.Exception.Message)"
        }
    }
}

$ownedImages = @($exePath, $engPath, $drvPath)
foreach ($round in 1, 2) {
    $mine = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        ($ownedImages -contains $_.ExecutablePath) -or
        ($_.Name -match '^powershell|pwsh' -and $_.CommandLine -and $_.CommandLine.Contains($runnerPath))
    })
    if ($mine.Count -eq 0) { break }
    foreach ($p in $mine) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
}
$left = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
    ($ownedImages -contains $_.ExecutablePath) -or
    ($_.Name -match '^powershell|pwsh' -and $_.CommandLine -and $_.CommandLine.Contains($runnerPath))
})
if ($left.Count -ne 0) { $problems += "$($left.Count) owned staged processes are still running" }

try {
    $rules = @(Get-NetFirewallRule -Direction Inbound -ErrorAction Stop | ForEach-Object {
        $app = $_ | Get-NetFirewallApplicationFilter -ErrorAction Stop
        if ($app -and $app.Program -ceq $engPath) { $_ }
    })
    foreach ($rule in $rules) {
        if ($rule.DisplayName -cne 'RooSync') {
            $problems += "firewall rule '$($rule.DisplayName)' uses the owned engine path but is not the owned RooSync rule; refusing to touch it"
        }
    }
    if (-not ($problems | Where-Object { $_ -like 'firewall rule*' })) {
        foreach ($rule in $rules) {
            if ($rule.DisplayName -ceq 'RooSync') {
                $rule | Remove-NetFirewallRule -ErrorAction Stop
            }
        }
        $after = @(Get-NetFirewallRule -Direction Inbound -ErrorAction Stop | ForEach-Object {
            $app = $_ | Get-NetFirewallApplicationFilter -ErrorAction Stop
            if ($app -and $app.Program -ceq $engPath) { $_ }
        })
        if ($after.Count -ne 0) { $problems += "firewall rules for the owned engine survived removal" }
    }
} catch {
    $problems += "firewall cleanup failed: $($_.Exception.Message)"
}

if (Test-Path 'HKCU:\Software\Classes\roosync') {
    try {
        $cmd = (Get-Item 'HKCU:\Software\Classes\roosync\shell\open\command' -ErrorAction Stop).GetValue('')
        if ($cmd -ceq ('"{0}" open "%1"' -f $exePath)) {
            Remove-Item 'HKCU:\Software\Classes\roosync' -Recurse -Force -ErrorAction Stop
        } else {
            $problems += 'the roosync:// class registration is foreign; refusing to remove it'
        }
    } catch {
        $problems += "scheme cleanup failed: $($_.Exception.Message)"
    }
}
$rk = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue
if ($rk -and $rk.PSObject.Properties.Name -contains 'RooSync') {
    if ($rk.RooSync -ceq ('"{0}" agent' -f $exePath)) {
        try {
            Remove-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'RooSync' -ErrorAction Stop
        } catch {
            $problems += "Run value cleanup failed: $($_.Exception.Message)"
        }
    } else {
        $problems += 'the RooSync Run value is foreign; refusing to remove it'
    }
}

if ($problems.Count -eq 0 -and (Test-Path $full)) {
    $item = Get-Item $full -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        $problems += 'run root is a reparse point; refusing to delete it'
    } else {
        try {
            Remove-Item $full -Recurse -Force -ErrorAction Stop
        } catch {
            $problems += "could not remove the run root: $($_.Exception.Message)"
        }
        if (Test-Path $full) { $problems += 'run root survived deletion' }
    }
}

if ($problems.Count -ne 0) {
    foreach ($p in $problems) { [Console]::Error.WriteLine("cleanup problem: $p") }
    throw 'cleanup incomplete; run root retained'
}
'cleaned'
