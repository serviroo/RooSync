$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Root = $PSScriptRoot
$leaf = Split-Path $Root -Leaf
if ($leaf -cnotmatch '^RooSyncLane-[0-9a-f]{16}$') { throw "refusing: run root $Root is not a RooSyncLane run directory" }
$full = [IO.Path]::GetFullPath($Root).TrimEnd('\')
if ([IO.Path]::GetFullPath((Split-Path $full -Parent)).TrimEnd('\') -cne [IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\')) { throw "refusing: run root $full is not a direct child of the signing user's own profile" }
$boot = @(Get-Disk | Where-Object IsBoot)
$zero = Get-Disk -Number 0
if ($env:COMPUTERNAME -ine 'CS2-GEN4' -or $boot.Count -ne 1 -or $boot[0].FriendlyName -cne 'HP SSD FX700 1TB' -or $zero.OperationalStatus -ne 'Offline') {
    throw "refusing: this is not the disposable test Windows"
}

$EXE = Join-Path $Root 'roosync.exe'
$ENGINE = Join-Path $Root 'roosync-engine.exe'
$DRIVER = Join-Path $Root 'uiadriver.exe'
$resultsPath = Join-Path $Root 'results.txt'
$pidFile = Join-Path $Root 'app.pid'
foreach ($f in @($EXE, $ENGINE, $DRIVER)) { if (-not (Test-Path $f)) { throw "missing staged binary $f" } }

$lane = 'fixture'
function Emit($line) {
    [IO.File]::AppendAllText($resultsPath, ($line -replace '[^\x20-\x7E]', '?') + "`r`n", [Text.Encoding]::ASCII)
}
function green($name) { Emit "GREEN $name" }
function Quote-Arg($a) { '"' + ($a -replace '"', '\"') + '"' }
function Start-Owned($exe, [string[]]$arglist, $envmap) {
    $si = New-Object System.Diagnostics.ProcessStartInfo
    $si.FileName = $exe
    $si.Arguments = ($arglist | ForEach-Object { Quote-Arg $_ }) -join ' '
    $si.UseShellExecute = $false
    foreach ($k in $envmap.Keys) { $si.EnvironmentVariables[$k] = $envmap[$k] }
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $si
    [void]$p.Start()
    return $p
}
function apikey($hdir) {
    [xml]$cfg = Get-Content (Join-Path $hdir 'config.xml')
    return $cfg.configuration.gui.apikey
}
function rest($hdir, $port, $path, $method = 'GET', $body = $null) {
    $key = apikey $hdir
    if (-not $key) { throw "no api key in $hdir" }
    $args = @{ Uri = "http://127.0.0.1:$port/rest/$path"; Headers = @{ 'X-API-Key' = $key }; Method = $method; TimeoutSec = 8 }
    if ($body) { $args.ContentType = 'application/json'; $args.Body = $body }
    Invoke-RestMethod @args
}
function Wait-Until($seconds, [scriptblock]$probe) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        $hit = & $probe
        if ($hit -isnot [bool]) { throw "probe did not return a boolean: $($probe.ToString().Trim() -replace '\s+',' ')" }
        if ($hit) { return }
        Start-Sleep -Milliseconds 400
    }
    throw "timed out after ${seconds}s: $($probe.ToString().Trim() -replace '\s+',' ')"
}
function Wait-Rest($hdir, $port, $seconds = 30) {
    Wait-Until $seconds { try { rest $hdir $port 'system/status' | Out-Null; $true } catch { $false } }
}
function drv {
    param([Parameter(ValueFromRemainingArguments = $true)]$rest)
    $out = & $DRIVER @rest 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "driver $($rest -join ' ') failed: $($out.Trim())" }
}
function Wait-TextGone($text, $seconds) {
    Wait-Until $seconds {
        & $DRIVER wait_text $text 2 2>$null | Out-Null
        [bool]($LASTEXITCODE -ne 0)
    }
}
function Set-PinnedApp($proc) {
    [IO.File]::WriteAllText($pidFile, "$($proc.Id)", [Text.Encoding]::ASCII)
}
function Find-OwnedAppProcess($cmdPart) {
    $hits = @(Get-CimInstance Win32_Process -Filter "Name='roosync.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -eq $EXE -and $_.CommandLine -like "*$cmdPart*" })
    if ($hits.Count -gt 1) { throw "ambiguous: $($hits.Count) processes match $cmdPart" }
    if ($hits.Count -eq 0) { return $null }
    return $hits[0]
}
function Stop-OwnedHandle($proc) {
    if ($proc -and -not $proc.HasExited) { $proc.Kill(); $proc.WaitForExit(10000) | Out-Null }
}
$script:uiProc = $null
function Close-Ui {
    if ($script:uiProc) { Stop-OwnedHandle $script:uiProc; $script:uiProc = $null }
    if (Test-Path $pidFile) { Remove-Item $pidFile -Force }
}
function Open-Ui($hdir, $stateName) {
    Close-Ui
    $script:uiProc = Start-Owned $EXE @() @{ STHOMEDIR = $hdir; ROOSYNC_STATE_DIR = (Join-Path $Root $stateName); STNODEFAULTFOLDER = '1'; STNORESTART = '1' }
    Set-PinnedApp $script:uiProc
    Wait-Until 15 {
        & $DRIVER wait_window 3 2>$null | Out-Null
        [bool]($LASTEXITCODE -eq 0)
    }
}

$ALPHA = Join-Path $Root 'alpha'
$BETA = Join-Path $Root 'beta'
$FRESH = Join-Path $Root 'freshhome'
$AHOME = Join-Path $Root 'agenthome'
$APORT = 18511; $BPORT = 18512; $FPORT = 18513; $AGPORT = 18514
$privateLabel = "Private $leaf"
$ownedEngineProcs = @()
$agentProc = $null
$classRegisteredByUs = $false
$runKeyByUs = $false

try {
    if (Get-CimInstance Win32_Process -Filter "Name='roosync.exe' or Name='roosync-engine.exe'" -ErrorAction SilentlyContinue) {
        throw 'refusing: roosync processes are already running; clean them manually after inspection'
    }
    foreach ($k in @('STHOMEDIR', 'ROOSYNC_STATE_DIR', 'STNODEFAULTFOLDER', 'STNORESTART')) {
        if ([Environment]::GetEnvironmentVariable($k, 'Process')) { throw "refusing: ambient $k is set in the lane environment" }
    }
    foreach ($port in @($APORT, $BPORT, $FPORT, $AGPORT, 22100, 22101, 22102, 22103)) {
        $inuse = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
        if ($inuse) { throw "refusing: port $port already has a listener" }
    }
    if (Test-Path 'HKCU:\Software\Classes\roosync') { throw 'refusing: an roosync:// class registration already exists' }
    $runKey = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue
    if ($runKey -and $runKey.PSObject.Properties.Name -contains 'RooSync') { throw 'refusing: a RooSync Run value already exists' }
    $pathsOut = (& $ENGINE paths 2>$null | Out-String)
    $defaultCfg = $null
    if ($pathsOut -match '(?m)^\s*Configuration file\s*:?\s*$\r?\n^\s*(\S.+?)\s*$') { $defaultCfg = $Matches[1] }
    elseif ($pathsOut -match '(?m)Configuration file\s*:?\s*(\S.+?)\s*$') { $defaultCfg = $Matches[1] }
    if (-not $defaultCfg) { $defaultCfg = Join-Path $env:LOCALAPPDATA 'Syncthing\config.xml' }
    if (Test-Path $defaultCfg) { throw "refusing: a default syncthing configuration exists at $defaultCfg; shell activation cannot be isolated safely" }
    $tsip = (& 'C:\Program Files\Tailscale\tailscale.exe' ip -4 2>$null | Select-Object -First 1)
    if (-not $tsip) { throw 'refusing: no signed-in Tailscale ipv4 on this machine' }
    $tsip = $tsip.Trim()
    if ($tsip -notmatch '^100\.(\d+)\.\d+\.\d+$' -or [int]$Matches[1] -lt 64 -or [int]$Matches[1] -gt 127) { throw "refusing: tailscale address $tsip is not inside 100.64.0.0/10" }

    foreach ($spec in @(@($ALPHA, $APORT, "tcp://${tsip}:22101"), @($BETA, $BPORT, "tcp://${tsip}:22100"), @($FRESH, $FPORT, 'tcp://127.0.0.1:22102'), @($AHOME, $AGPORT, 'tcp://127.0.0.1:22103'))) {
        $hdir = $spec[0]; $gport = $spec[1]; $listen = $spec[2]
        New-Item -ItemType Directory -Force -Path $hdir | Out-Null
        $genEnv = @{ STNODEFAULTFOLDER = '1'; STNORESTART = '1' }
        $gen = Start-Owned $ENGINE @('generate', "--home=$hdir") $genEnv
        $gen.WaitForExit(30000) | Out-Null
        if (-not (Test-Path (Join-Path $hdir 'config.xml'))) { throw "engine generate produced no config in $hdir" }
        $cfgPath = Join-Path $hdir 'config.xml'
        $cfg = New-Object System.Xml.XmlDocument
        $cfg.PreserveWhitespace = $true
        $cfg.Load($cfgPath)
        foreach ($xn in @($cfg.ChildNodes)) {
            if ($xn.NodeType -eq [Xml.XmlNodeType]::Whitespace -or $xn.NodeType -eq [Xml.XmlNodeType]::SignificantWhitespace) { [void]$cfg.RemoveChild($xn) }
        }
        if (@($cfg.configuration.SelectNodes('folder')).Count -ne 0) { throw "generated config in $hdir already carries folders" }
        $cfg.configuration.gui.address = "127.0.0.1:$gport"
        $opts = $cfg.configuration.options
        $opts.listenAddress = $listen
        $opts.relaysEnabled = 'false'
        $opts.natEnabled = 'false'
        $opts.globalAnnounceEnabled = 'false'
        $opts.localAnnounceEnabled = 'false'
        $xopt = New-Object Xml.XmlWriterSettings
        $xopt.Indent = $false
        $xopt.NewLineHandling = [Xml.NewLineHandling]::Entitize
        $xw = [Xml.XmlWriter]::Create($cfgPath, $xopt)
        try { $cfg.Save($xw) } finally { $xw.Dispose() }
    }
    $engineEnv = @{ STNODEFAULTFOLDER = '1'; STNORESTART = '1' }
    $alphaEngine = Start-Owned $ENGINE @('serve', "--home=$ALPHA", '--no-browser') $engineEnv
    $betaEngine = Start-Owned $ENGINE @('serve', "--home=$BETA", '--no-browser') $engineEnv
    $ownedEngineProcs = @($alphaEngine, $betaEngine)
    Wait-Rest $ALPHA $APORT
    Wait-Rest $BETA $BPORT
    $ALPHAID = (rest $ALPHA $APORT 'system/status').myID
    $BETAID = (rest $BETA $BPORT 'system/status').myID
    if (-not $ALPHAID -or -not $BETAID -or $ALPHAID -eq $BETAID) { throw 'refusing: alpha and beta device IDs are empty or identical' }
    foreach ($spec in @(@($ALPHA, $APORT, $ALPHAID), @($BETA, $BPORT, $BETAID))) {
        $df = rest $spec[0] $spec[1] 'config/defaults/folder'
        $selfdev = @($df.devices | Where-Object { $null -ne $_ -and $_.deviceID -eq $spec[2] })
        if ($selfdev.Count -ne 1) { throw "default folder template does not carry exactly one self device entry for $($spec[2])" }
        if ($selfdev[0].encryptionPassword -isnot [string] -or $selfdev[0].encryptionPassword.Length -ne 0) { throw 'default folder template contains an unexpected self encryption password' }
    }
    rest $BETA $BPORT 'config/devices' 'POST' (@{ deviceID = $ALPHAID; name = 'alpha'; addresses = @("tcp://${tsip}:22101") } | ConvertTo-Json -Compress) | Out-Null
    foreach ($f in @(@{ id = 'folder-one'; label = 'Design files' }, @{ id = 'folder-two'; label = $privateLabel })) {
        $data = Join-Path $Root ("data-" + $f.id)
        New-Item -ItemType Directory -Force -Path $data | Out-Null
        rest $ALPHA $APORT 'config/folders' 'POST' (@{ id = $f.id; label = $f.label; path = $data; devices = @(@{ deviceID = $ALPHAID }) } | ConvertTo-Json -Compress -Depth 4) | Out-Null
    }

    $lane = 'fresh profile and start sync'
    Open-Ui $FRESH 'state-fresh'
    drv wait_text 'Start sync' 12
    drv click 'Start sync'
    Wait-Rest $FRESH $FPORT 30
    $FRESHID = (rest $FRESH $FPORT 'system/status').myID
    if (-not $FRESHID -or $FRESHID -eq $ALPHAID -or $FRESHID -eq $BETAID) { throw 'fresh profile device ID is empty or collides' }
    green 'fresh profile and start sync'
    try { rest $FRESH $FPORT 'system/shutdown' 'POST' | Out-Null } catch { }
    Close-Ui

    $lane = 'tailscale detection'
    Open-Ui $ALPHA 'state-alpha'
    drv wait_text 'Nearby on Tailscale' 20
    green 'tailscale detection'

    $lane = 'pairing and folder sharing'
    drv click 'Settings'
    drv wait_text 'Invite links' 10
    drv click 'Open invite links with RooSync'
    $expectedCmd = '"{0}" open "%1"' -f $EXE
    Wait-Until 10 {
        $cmd = $null
        try { $cmd = (Get-Item 'HKCU:\Software\Classes\roosync\shell\open\command' -ErrorAction Stop).GetValue('') } catch { }
        if ($cmd -is [string]) { [bool]($cmd -ceq $expectedCmd) } else { [bool]$false }
    }
    $classRegisteredByUs = $true
    Close-Ui
    $invite = "roosync://pair/v1?id=$BETAID&endpoint=${tsip}:22100"
    $preDevs = @(rest $ALPHA $APORT 'config/devices')
    if (@($preDevs | Where-Object { $_.deviceID -eq $BETAID }).Count -ne 0) { throw 'beta present in alpha config before any consent' }
    $preFolders = @(rest $ALPHA $APORT 'config/folders')
    foreach ($fid in @('folder-one', 'folder-two')) {
        if (@($preFolders | Where-Object { $_.id -eq $fid }).Count -ne 1) { throw "expected exactly one $fid row before pairing" }
    }
    $oldEnv = @{}
    foreach ($k in @('STHOMEDIR', 'ROOSYNC_STATE_DIR', 'STNODEFAULTFOLDER', 'STNORESTART')) {
        $oldEnv[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
    }
    [Environment]::SetEnvironmentVariable('STHOMEDIR', $ALPHA, 'Process')
    [Environment]::SetEnvironmentVariable('ROOSYNC_STATE_DIR', (Join-Path $Root 'state-alpha'), 'Process')
    [Environment]::SetEnvironmentVariable('STNODEFAULTFOLDER', '1', 'Process')
    [Environment]::SetEnvironmentVariable('STNORESTART', '1', 'Process')
    try { Start-Process $invite -ErrorAction Stop } catch { throw "OS could not resolve the registered roosync:// handler: $_" }
    foreach ($k in $oldEnv.Keys) { [Environment]::SetEnvironmentVariable($k, $oldEnv[$k], 'Process') }
    Wait-Until 15 { [bool](Find-OwnedAppProcess $BETAID) }
    $reviewCim = Find-OwnedAppProcess $BETAID
    if (-not $reviewCim) { throw 'review process lost after it appeared' }
    $review = Get-Process -Id $reviewCim.ProcessId -ErrorAction Stop
    if ($review.Path -ne $EXE) { throw 'review process image is not the staged binary' }
    Set-PinnedApp $review
    drv wait_window 10
    drv wait_text 'Connect with this device' 10
    drv wait_text $BETAID 5
    drv click 'Cancel'
    Wait-Until 8 {
        $devs = rest $ALPHA $APORT 'config/devices'
        [bool](@($devs | Where-Object { $_.deviceID -eq $BETAID }).Count -eq 0)
    }
    Wait-TextGone 'Connect with this device' 8
    drv click 'Folders'
    drv wait_text $privateLabel 10
    drv click 'Devices'
    drv type 'Paste invite link' $invite
    drv click 'Review pasted invite'
    drv wait_text 'Connect with this device' 10
    drv wait_text $BETAID 5
    drv click 'Connect'
    Wait-Until 10 {
        $devs = rest $ALPHA $APORT 'config/devices'
        [bool](@($devs | Where-Object { $_.deviceID -eq $BETAID }).Count -eq 1)
    }
    $entryRows = @((rest $ALPHA $APORT 'config/devices') | Where-Object { $_.deviceID -eq $BETAID })
    if ($entryRows.Count -ne 1) { throw 'beta entry count is not exactly one after connect' }
    $entry = $entryRows[0]
    $addr = @($entry.addresses)
    if ($addr.Count -ne 1 -or $addr[0] -cne "tcp://${tsip}:22100") { throw "endpoint pin is $($addr -join ',')" }
    $nets = @($entry.allowedNetworks)
    if ($nets.Count -ne 1 -or $nets[0] -cne "${tsip}/32") { throw "allowedNetworks is $($nets -join ',')" }
    if ($entry.autoAcceptFolders) { throw 'autoAcceptFolders true' }
    if ($entry.introducer) { throw 'introducer true' }
    $before = @(rest $ALPHA $APORT 'config/folders')
    foreach ($fid in @('folder-one', 'folder-two')) {
        $rows = @($before | Where-Object { $_.id -eq $fid })
        if ($rows.Count -ne 1) { throw "expected exactly one $fid row" }
        if (@($rows[0].devices | Where-Object { $_.deviceID -eq $BETAID }).Count -ne 0) { throw "$fid shared with beta before any explicit selection" }
    }
    drv wait_text 'Share Design files' 10
    drv click 'Share Design files'
    drv click 'Share'
    Wait-Until 10 {
        $folders = rest $ALPHA $APORT 'config/folders'
        $rows = @($folders | Where-Object { $_.id -eq 'folder-one' })
        [bool]($rows.Count -eq 1 -and @($rows[0].devices | Where-Object { $_.deviceID -eq $BETAID }).Count -eq 1)
    }
    $folders = @(rest $ALPHA $APORT 'config/folders')
    $two = @($folders | Where-Object { $_.id -eq 'folder-two' })
    if ($two.Count -ne 1) { throw 'expected exactly one folder-two row after sharing' }
    if (@($two[0].devices | Where-Object { $_.deviceID -eq $BETAID }).Count -ne 0) { throw 'folder-two shared with beta without selection' }
    Stop-OwnedHandle $review
    green 'pairing and folder sharing'

    $lane = 'presence and rename'
    Open-Ui $ALPHA 'state-alpha'
    drv click 'Devices'
    drv wait_text 'Connected' 45
    $disp = ((rest $ALPHA $APORT 'config/devices') | Where-Object { $_.deviceID -eq $BETAID }).name
    if (-not $disp) { throw 'beta entry has no display name' }
    drv click "More actions for $disp"
    drv clickprefix 'Rename'
    drv type 'Device name' 'Bench Box'
    drv click 'Save'
    Wait-Until 10 { [bool]((rest $ALPHA $APORT "config/devices/$BETAID").name -eq 'Bench Box') }
    green 'presence and rename'

    $lane = 'speeds'
    drv click 'Settings'
    drv wait_text 'Upload speed' 10
    drv invokeprefix 'Change upload speed'
    drv wait_text 'Gentle, 1 MB/s' 6
    drv click 'Gentle, 1 MB/s'
    Wait-Until 10 { [bool]((rest $ALPHA $APORT 'config/options').maxSendKbps -eq 1024) }
    drv invokeprefix 'Change download speed'
    drv wait_text 'Custom...' 6
    drv click 'Custom...'
    drv wait_text 'Kilobytes' 8
    drv type 'Custom speed in KB/s' '2048'
    drv click 'Set'
    Wait-Until 10 { [bool]((rest $ALPHA $APORT 'config/options').maxRecvKbps -eq 2048) }
    green 'speeds'

    $lane = 'lan restrict and restore'
    $preOpts = rest $ALPHA $APORT 'config/options'
    $preShape = @($preOpts.globalAnnounceEnabled, $preOpts.relaysEnabled, $preOpts.natEnabled)
    $priorNets = @((rest $ALPHA $APORT "config/devices/$BETAID").allowedNetworks)
    drv click 'Toggle only sync on this network'
    Wait-Until 10 {
        $nets = @((rest $ALPHA $APORT "config/devices/$BETAID").allowedNetworks)
        [bool]($nets.Count -eq 2 -and $nets[0] -ceq '!0.0.0.0/0' -and $nets[1] -ceq '!::/0')
    }
    Wait-Until 10 {
        $opts = rest $ALPHA $APORT 'config/options'
        [bool]($opts.globalAnnounceEnabled -eq $false -and $opts.relaysEnabled -eq $false -and $opts.natEnabled -eq $false)
    }
    drv click 'Toggle only sync on this network'
    Wait-Until 10 {
        $nets = @((rest $ALPHA $APORT "config/devices/$BETAID").allowedNetworks)
        [bool]($nets.Count -eq $priorNets.Count -and (($nets -join '|') -ceq ($priorNets -join '|')))
    }
    Wait-Until 10 {
        $opts = rest $ALPHA $APORT 'config/options'
        [bool]($opts.globalAnnounceEnabled -eq $preShape[0] -and $opts.relaysEnabled -eq $preShape[1] -and $opts.natEnabled -eq $preShape[2])
    }
    green 'lan restrict and restore'

    $lane = 'schedule pause'
    drv invokeprefix 'When to sync'
    drv wait_text 'During set hours' 6
    drv click 'During set hours'
    drv click 'Edit hours'
    drv wait_text 'Until' 8
    $now = Get-Date
    $startH = $now.AddHours(2); $endH = $now.AddHours(3)
    if ($startH.Day -ne $now.Day) { $startH = $now.AddHours(-3); $endH = $now.AddHours(-2) }
    drv type 'From, 24-hour, for example 23:00' $startH.ToString('HH:mm')
    drv type 'Until' $endH.ToString('HH:mm')
    drv click 'Save'
    Wait-Until 12 {
        $folders = @(rest $ALPHA $APORT 'config/folders')
        $paused = @($folders | Where-Object { $_.paused -eq $true })
        [bool]($folders.Count -ge 2 -and $paused.Count -eq $folders.Count)
    }
    green 'schedule pause'
    drv invokeprefix 'When to sync'
    drv wait_text 'Anytime' 5
    drv click 'Anytime'
    Wait-Until 10 {
        $folders = @(rest $ALPHA $APORT 'config/folders')
        [bool](@($folders | Where-Object { $_.paused -eq $true }).Count -eq 0)
    }

    $lane = 'login item on and off'
    $expectedRun = '"{0}" agent' -f $EXE
    drv click 'Toggle start at sign-in'
    Wait-Until 10 {
        $rk = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue
        if (-not ($rk -and $rk.PSObject.Properties.Name -contains 'RooSync')) { [bool]$false }
        else { [bool]($rk.RooSync -ceq $expectedRun) }
    }
    $runKeyByUs = $true
    drv click 'Toggle start at sign-in'
    Wait-Until 10 {
        $rk = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue
        [bool](-not ($rk -and $rk.PSObject.Properties.Name -contains 'RooSync'))
    }
    $runKeyByUs = $false
    green 'login item on and off'

    $lane = 'firewall banner and allow'
    $enginePlain = $ENGINE
    $existing = Get-NetFirewallRule -Direction Inbound -Action Allow -ErrorAction SilentlyContinue | ForEach-Object {
        $app = $_ | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue
        if ($app -and $app.Program -eq $enginePlain) { $_ }
    }
    if ($existing) { throw 'an inbound allow rule for this exact engine already exists before the lane' }
    drv click 'Devices'
    drv wait_text 'Allow RooSync through Windows Firewall' 15
    drv click 'Allow RooSync through Windows Firewall'
    Wait-Until 45 {
        $hit = Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -ErrorAction SilentlyContinue | ForEach-Object {
            $app = $_ | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue
            if ($app -and $app.Program -eq $enginePlain) { $_ }
        }
        [bool]([bool]$hit)
    }
    Wait-TextGone 'Allow RooSync through Windows Firewall' 15
    green 'firewall banner and allow'
    Close-Ui

    $lane = 'agent restarts a killed engine'
    $agentState = Join-Path $Root 'state-agent'
    $agentProc = Start-Owned $EXE @('agent') @{ STHOMEDIR = $AHOME; ROOSYNC_STATE_DIR = $agentState; STNODEFAULTFOLDER = '1'; STNORESTART = '1' }
    Wait-Rest $AHOME $AGPORT 40
    $agentMyId = (rest $AHOME $AGPORT 'system/status').myID
    if (-not $agentMyId) { throw 'agent profile device ID is empty' }
    foreach ($id in @($ALPHAID, $BETAID, $FRESHID)) { if ($agentMyId -eq $id) { throw 'agent profile device ID collides with another fixture profile' } }
    $pidPath = Join-Path $agentState 'engine.pid'
    Wait-Until 10 { [bool](Test-Path $pidPath) }
    $oldPid = [int](Get-Content $pidPath -Raw).Trim()
    $engineProc = Get-CimInstance Win32_Process -Filter "ProcessId=$oldPid"
    if (-not $engineProc) { throw "engine.pid $oldPid is not a live process" }
    if ($engineProc.ExecutablePath -ne $ENGINE) { throw "engine.pid $oldPid image is $($engineProc.ExecutablePath), not our engine" }
    if ($engineProc.ParentProcessId -ne $agentProc.Id) { throw "engine $oldPid parent is $($engineProc.ParentProcessId), not our agent $($agentProc.Id)" }
    if ($engineProc.CommandLine -notlike "*serve*--home*$AHOME*--no-browser*") { throw "engine $oldPid command line is not our unique home: $($engineProc.CommandLine)" }
    Wait-Until 20 {
        $conns = @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $AGPORT -State Listen -ErrorAction SilentlyContinue)
        [bool]($conns.Count -eq 1 -and $conns[0].OwningProcess -eq $oldPid)
    }
    Stop-Process -Id $oldPid -Force -ErrorAction Stop
    Wait-Until 20 {
        if (-not (Test-Path $pidPath)) { [bool]$false }
        else {
            $candidate = [int](Get-Content $pidPath -Raw).Trim()
            [bool]($candidate -ne $oldPid)
        }
    }
    $newPid = [int](Get-Content $pidPath -Raw).Trim()
    if (Get-Process -Id $oldPid -ErrorAction SilentlyContinue) { throw "original engine $oldPid still running" }
    $newProc = Get-CimInstance Win32_Process -Filter "ProcessId=$newPid"
    if (-not $newProc) { throw "replacement engine $newPid is not a live process" }
    if ($newProc.ExecutablePath -ne $ENGINE) { throw "replacement engine image is $($newProc.ExecutablePath)" }
    if ($newProc.ParentProcessId -ne $agentProc.Id) { throw "replacement engine parent is not our agent" }
    if ($newProc.CommandLine -notlike "*serve*--home*$AHOME*--no-browser*") { throw 'replacement engine command line is not our unique home' }
    Wait-Until 40 {
        $conns = @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $AGPORT -State Listen -ErrorAction SilentlyContinue)
        if (-not ($conns.Count -eq 1 -and $conns[0].OwningProcess -eq $newPid)) { [bool]$false }
        else {
            try {
                $st = rest $AHOME $AGPORT 'system/status'
                [bool]($st.myID -eq $agentMyId)
            } catch { [bool]$false }
        }
    }
    $afterId = (rest $AHOME $AGPORT 'system/status').myID
    if ($afterId -ne $agentMyId) { throw 'device ID changed across the engine restart' }
    green 'agent restarts a killed engine'
    exit 0
} catch {
    Emit ("FAIL {0}: {1}" -f $lane, ($_.Exception.Message -replace '\s+', ' '))
    exit 1
} finally {
    Close-Ui
    if ($agentProc) { Stop-OwnedHandle $agentProc }
    foreach ($spec in @(@($ALPHA, $APORT), @($BETA, $BPORT), @($FRESH, $FPORT), @($AHOME, $AGPORT))) {
        try { rest $spec[0] $spec[1] 'system/shutdown' 'POST' | Out-Null } catch { }
    }
    foreach ($p in $ownedEngineProcs) { Stop-OwnedHandle $p }
    try {
        if ($classRegisteredByUs -and (Test-Path 'HKCU:\Software\Classes\roosync')) {
            $cmd = (Get-Item 'HKCU:\Software\Classes\roosync\shell\open\command' -ErrorAction SilentlyContinue).GetValue('')
            if ($cmd -ceq ('"{0}" open "%1"' -f $EXE)) {
                Remove-Item 'HKCU:\Software\Classes\roosync' -Recurse -Force
            }
        }
    } catch { }
    try {
        if ($runKeyByUs) {
            $rk = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue
            if ($rk -and $rk.PSObject.Properties.Name -contains 'RooSync' -and $rk.RooSync -ceq ('"{0}" agent' -f $EXE)) {
                Remove-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'RooSync'
            }
        }
    } catch { }
}
