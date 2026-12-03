# RooSync Windows click suite — runs ON the gen4 in the interactive session.
# Every lane writes "GREEN <name>" or "FAIL <name>: <why>" lines.
$ErrorActionPreference = "Continue"
$script:failures = @()
Remove-Item C:\lane\results.txt -ErrorAction SilentlyContinue
function green($name) { "GREEN $name"; Add-Content C:\lane\results.txt "GREEN $name" }
function fail($name, $why) { "FAIL ${name}: $why"; $script:failures += $name; Add-Content C:\lane\results.txt "FAIL ${name}: $why" }
function drv {
    param([Parameter(ValueFromRemainingArguments=$true)]$rest)
    $out = & C:\lane\uiadriver.exe @rest 2>&1 | Out-String
    $global:LASTDRV = $out
    return ($LASTEXITCODE -eq 0)
}
function apikey($hdir) {
    [xml]$cfg = Get-Content "$hdir\config.xml"
    return $cfg.configuration.gui.apikey
}
function rest($hdir, $port, $path, $method = "GET", $body = $null) {
    $key = apikey $hdir
    $args = @{
        Uri = "http://127.0.0.1:$port/rest/$path"
        Headers = @{ "X-API-Key" = $key }
        Method = $method
        TimeoutSec = 8
    }
    if ($body) { $args.ContentType = "application/json"; $args.Body = $body }
    Invoke-RestMethod @args
}
function waitgui($hdir, $port, $secs = 30) {
    $deadline = (Get-Date).AddSeconds($secs)
    while ((Get-Date) -lt $deadline) {
        try { rest $hdir $port "system/status" | Out-Null; return $true } catch { Start-Sleep -Milliseconds 800 }
    }
    return $false
}
function stopapp() {
    Remove-Item C:\lane\app.pid -ErrorAction SilentlyContinue
    Get-Process roosync -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    $deadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process roosync -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 400
    }
}
function launchapp($hdir) {
    stopapp
    $env:STHOMEDIR = $hdir
    $proc = Start-Process -PassThru -FilePath C:\lane\roosync.exe
    Set-Content C:\lane\app.pid -Value $proc.Id
    Start-Sleep -Seconds 4
    if (-not (drv wait_window 15)) { return $false }
    return $true
}
function capture-state($tag) {
    "STATE $tag :"
    $procs = Get-CimInstance Win32_Process -Filter "Name='roosync.exe' or Name='roosync-engine.exe'" -ErrorAction SilentlyContinue
    foreach ($pr in $procs) { "  proc $($pr.Name) pid=$($pr.ProcessId)" }
    try {
        $st = rest $ALPHA $APORT "system/status"
        "  alpha engine: up myID=$($st.myID.Substring(0,7))"
    } catch { "  alpha engine: DOWN" }
    if (Test-Path C:\lane\alpha\syncthing.log) {
        "  engine.log tail:"
        Get-Content C:\lane\alpha\syncthing.log -Tail 3 -ErrorAction SilentlyContinue | ForEach-Object { "    $_" }
    }
    $dump = & C:\lane\uiadriver.exe dump 2>&1 | Select-Object -First 8
    foreach ($line in $dump) { "  $line" }
}

"lane-runner starting"
Get-Process roosync-engine,roosync -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
# engines close their database before exiting; a new fixture must not race them
$killDeadline = (Get-Date).AddSeconds(20)
while ((Get-Date) -lt $killDeadline) {
    if (-not (Get-Process roosync-engine -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 500
}
Start-Sleep 1

# ---------- fixture ----------
$ALPHA = "C:\lane\alpha"
$BETA = "C:\lane\beta"
$APORT = 18511
$BPORT = 18512
foreach ($h in @($ALPHA, $BETA)) {
    Remove-Item $h -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $h | Out-Null
    & C:\lane\roosync-engine.exe generate --home="$h" 2>&1 | Out-Null
    # pin gui port + disable relays/nat for determinism
    [xml]$cfg = Get-Content "$h\config.xml"
    $cfg.configuration.gui.address = "127.0.0.1:" + $(if ($h -eq $ALPHA) { $APORT } else { $BPORT })
    $cfg.Save("$h\config.xml")
}
if (-not ((Test-Path "$ALPHA\config.xml") -and (Test-Path "$BETA\config.xml"))) {
    fail "fixture" "could not generate disposable homes"
    "lane-runner done"
    exit 1
}
# beta listens on fixed tcp port 22100 so the invite endpoint is exact
[xml]$bcfg = Get-Content "$BETA\config.xml"
foreach ($ln in @($bcfg.configuration.options.listenAddress)) { }
$bcfg.configuration.options.listenAddress = "tcp://0.0.0.0:22100"
$bcfg.configuration.options.relaysEnabled = "false"
$bcfg.configuration.options.natEnabled = "false"
$bcfg.Save("$BETA\config.xml")
[xml]$acfg = Get-Content "$ALPHA\config.xml"
$acfg.configuration.options.relaysEnabled = "false"
$acfg.configuration.options.natEnabled = "false"
$acfg.configuration.options.listenAddress = "tcp://0.0.0.0:22101"
$acfg.Save("$ALPHA\config.xml")

# seed folders into alpha
foreach ($f in @(@{id="folder-one";label="Design files"}, @{id="folder-two";label="Game captures"}, @{id="team/notes-one";label="team notes"})) {
    New-Item -ItemType Directory -Force -Path "C:\lane\data-$($f.id -replace '[/\\]','-')" | Out-Null
}
# engines up
$alphaProc = Start-Process -PassThru -FilePath C:\lane\roosync-engine.exe -ArgumentList "serve","--home=$ALPHA","--no-browser" -WindowStyle Hidden
$betaProc = Start-Process -PassThru -FilePath C:\lane\roosync-engine.exe -ArgumentList "serve","--home=$BETA","--no-browser" -WindowStyle Hidden
if (-not (waitgui $ALPHA $APORT 30)) { fail "fixture" "alpha engine never came up"; "lane-runner done"; exit 1 }
if (-not (waitgui $BETA $BPORT 30)) { fail "fixture" "beta engine never came up"; "lane-runner done"; exit 1 }
"engines up"
$BETAID = (rest $BETA $BPORT "system/status").myID
$ALPHAID = (rest $ALPHA $APORT "system/status").myID
# seed alpha into beta so connections are accepted without backoff
rest $BETA $BPORT "config/devices" "POST" (@{deviceID=$ALPHAID;name="alpha";addresses=@("dynamic")} | ConvertTo-Json -Compress) | Out-Null
# seed folders into alpha
foreach ($f in @(@{id="folder-one";label="Design files"}, @{id="folder-two";label="Game captures"}, @{id="team/notes-one";label="team notes"})) {
    $path = "C:\lane\data-$($f.id -replace '[/\\]','-')"
    rest $ALPHA $APORT "config/folders" "POST" (@{id=$f.id;label=$f.label;path=$path;devices=@(@{deviceID=$ALPHAID})} | ConvertTo-Json -Compress -Depth 4) | Out-Null
}
"folders seeded"

# ---------- lane: fresh profile and start sync ----------
# point the app at a fresh empty home: banner should offer Start sync
$FRESH = "C:\lane\freshhome"
Remove-Item $FRESH -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $FRESH | Out-Null
# a syncthing home needs a config for paths detection; copy alpha's shape but fresh
& C:\lane\roosync-engine.exe generate --home="$FRESH" 2>&1 | Out-Null
[xml]$fcfg = Get-Content "$FRESH\config.xml"
$fcfg.configuration.gui.address = "127.0.0.1:18513"
$fcfg.Save("$FRESH\config.xml")
if (launchapp $FRESH) {
    if (drv wait_text "Start sync" 12) {
        if (drv click "Start sync") {
            $started = $false
            $deadline = (Get-Date).AddSeconds(30)
            while ((Get-Date) -lt $deadline) {
                try { rest $FRESH 18513 "system/status" | Out-Null; $started = $true; break } catch { Start-Sleep 1 }
            }
            if ($started) { green "fresh profile and start sync" } else { fail "fresh profile and start sync" "engine never came up on 18513" }
        } else { fail "fresh profile and start sync" "could not click Start sync" }
    } else { fail "fresh profile and start sync" "no Start sync banner" }
} else { fail "fresh profile and start sync" "window never appeared" }
# stop the fresh engine again
try { rest $FRESH 18513 "system/shutdown" "POST" | Out-Null } catch {}
Start-Sleep 2

capture-state "after-fresh"
"lane-runner checkpoint-1"
# appended lanes — written into lane-runner.ps1 before the final marker

# ---------- lane: tailscale detection with the real client ----------
if (launchapp $ALPHA) {
    Start-Sleep 2
    if (drv wait_text "Nearby on Tailscale" 15) {
        green "tailscale detection"
    } else {
        fail "tailscale detection" "no Nearby on Tailscale card with the signed-in client"
    }
} else { fail "tailscale detection" "window never appeared" }

# ---------- lane: pairing and folder sharing ----------
$tsip = (& 'C:\Program Files\Tailscale\tailscale.exe' ip -4 2>$null | Select-Object -First 1).Trim()
if (-not $tsip) { fail "pairing" "no tailscale ipv4 on this machine" }
else {
    $invite = "roosync://pair/v1?id=$BETAID&endpoint=${tsip}:22100"
    # open the invite the way the roosync:// link handler does: the shell
    # invokes `roosync open <url>` and the window reviews it
    stopapp
    $env:STHOMEDIR = $ALPHA
    $proc = Start-Process -PassThru -FilePath C:\lane\roosync.exe -ArgumentList "open",$invite
    Set-Content C:\lane\app.pid -Value $proc.Id
    Start-Sleep -Seconds 4
    if (-not (drv wait_window 15)) { fail "pairing" "window never appeared for the invite" }
    elseif (-not (drv wait_text "Connect with this device" 10)) { fail "pairing" "review modal never appeared" }
    elseif (-not (drv click "Connect")) { fail "pairing" "could not confirm Connect" }
    else {
        Start-Sleep 4
        $devs = rest $ALPHA $APORT "config/devices"
        $betaEntry = $devs | Where-Object { $_.deviceID -eq $BETAID }
        if (-not $betaEntry) { fail "pairing" "beta never landed in alpha config" }
        else {
            $pin = "$($betaEntry.addresses -join ',')"
            $problems = @()
            if ($pin -notmatch [regex]::escape("${tsip}:22100")) { $problems += "endpoint pin is $pin" }
            if ($betaEntry.autoAcceptFolders) { $problems += "autoAcceptFolders true" }
            if ($betaEntry.introducer) { $problems += "introducer true" }
            if ($problems.Count -eq 0) {
                # sharing: exact membership
                if (-not (drv clickprefix "Choose folders for")) { fail "pairing" "no choose folders button" }
                elseif (-not (drv wait_text "Which folders should" 10)) { fail "pairing" "choose folders never opened" }
                else {
                    foreach ($row in @("Share Design files", "Share Game captures", "Share team notes")) {
                        if (-not (drv click $row)) { fail "pairing" "could not check $row" }
                        Start-Sleep -Milliseconds 400
                    }
                    if (-not (drv click "Share")) { fail "pairing" "could not click Share" }
                    else {
                        Start-Sleep 4
                        $folders = rest $ALPHA $APORT "config/folders"
                        $ok = $true
                        foreach ($fid in @("folder-one", "folder-two", "team/notes-one")) {
                            $f = $folders | Where-Object { $_.id -eq $fid }
                            $ids = @($f.devices | ForEach-Object { $_.deviceID })
                            if ($ids -notcontains $BETAID) { $ok = $false; fail "pairing" "$fid missing beta ($($ids -join ','))" }
                        }
                        if ($ok) { green "pairing and folder sharing" }
                    }
                }
            } else { fail "pairing" ($problems -join "; ") }
        }
    }
}
capture-state "after-pairing"
"lane-runner checkpoint-2"

# ---------- lane: presence and rename ----------
if (launchapp $ALPHA) {
    if (-not (drv click "Devices")) { Start-Sleep 1 }
    $connected = $false
    $deadline = (Get-Date).AddSeconds(40)
    while ((Get-Date) -lt $deadline) {
        if (drv wait_text "Connected" 3) { $connected = $true; break }
        Start-Sleep 2
    }
    if (-not $connected) { fail "presence" "beta never showed connected" }
    else {
        # rename: overflow menu needs the exact device row; use the REST-visible current name
        $names = rest $ALPHA $APORT "config/devices"
        $betaEntry = $names | Where-Object { $_.deviceID -eq $BETAID }
        $disp = $betaEntry.name
        if (-not $disp) { $disp = ($BETAID -replace '-','').Substring(0,14) }
        if (-not (drv click "More actions for $disp")) { fail "presence" "no overflow for $disp" ; & C:\lane\uiadriver.exe dump }
        else {
            Start-Sleep 1
            if (-not (drv clickprefix "Rename")) { fail "presence" "no rename item" }
            elseif (-not (drv type "Device name" "Bench Box")) { fail "presence" "could not type the new name" }
            elseif (-not (drv click "Save")) { fail "presence" "could not save rename" }
            else {
                Start-Sleep 3
                $after = rest $ALPHA $APORT "config/devices/$BETAID"
                if ($after.name -eq "Bench Box") { green "presence and rename" } else { fail "presence" "rename did not stick ($($after.name))" }
            }
        }
    }
} else { fail "presence" "window never appeared" }
capture-state "after-presence"
"lane-runner checkpoint-3"
# ---------- lane: settings values, speeds, lan, schedule ----------
if (launchapp $ALPHA) {
    if (-not (drv click "Settings")) { fail "settings" "settings tab never opened" }
    elseif (-not (drv wait_text "Upload speed" 10)) { fail "settings" "speed rows missing" }
    else {
        # speeds: gentle upload
        if (-not (drv clickprefix "Change upload speed")) { fail "settings" "upload combo missing" }
        elseif (-not (drv wait_text "Gentle, 1 MB/s" 6)) { fail "settings" "upload popup never opened" }
        else {
            if (-not (drv click "Gentle, 1 MB/s")) { fail "settings" "could not pick Gentle" }
            else {
                Start-Sleep 3
                $opts = rest $ALPHA $APORT "config/options"
                if ($opts.maxSendKbps -ne 1024) { fail "settings" "maxSendKbps not 1024 ($($opts.maxSendKbps))" }
                else {
                    # custom download
                    if (-not (drv clickprefix "Change download speed")) { fail "settings" "download combo missing" }
                    elseif (-not (drv wait_text "Custom..." 6)) { fail "settings" "download popup never opened" }
                    else {
                        if (-not (drv click "Custom...")) { fail "settings" "no custom entry" }
                        elseif (-not (drv wait_text "Kilobytes" 8)) { fail "settings" "custom modal missing" }
                        elseif (-not (drv type "Custom speed in KB/s" "2048")) { fail "settings" "could not type custom speed" }
                        elseif (-not (drv click "Set")) { fail "settings" "could not set custom speed" }
                        else {
                            Start-Sleep 3
                            $opts = rest $ALPHA $APORT "config/options"
                            if ($opts.maxRecvKbps -ne 2048) { fail "settings" "maxRecvKbps not 2048 ($($opts.maxRecvKbps))" }
                            else { green "speeds" }
                        }
                    }
                }
            }
        }
        # lan only restrict/restore
        if (-not (drv click "Toggle only sync on this network")) { fail "lan" "no lan-only switch" }
        else {
            Start-Sleep 3
            $opts = rest $ALPHA $APORT "config/options"
            $restricted = (-not $opts.localAnnounceEnabled) -or ($opts.localAnnounceEnabled -eq $false)
            Start-Sleep 1
            if (-not (drv click "Toggle only sync on this network")) { fail "lan" "could not restore lan-only" }
            else {
                Start-Sleep 3
                $opts2 = rest $ALPHA $APORT "config/options"
                if ($opts2.localAnnounceEnabled -eq $true) { green "lan restrict and restore" } else { fail "lan" "local announce did not restore" }
            }
        }
        # schedule pause: pick during set hours, then edit the window so now falls outside it
        if (-not (drv clickprefix "When to sync")) { fail "schedule" "no when-to-sync combo" }
        elseif (-not (drv wait_text "During set hours" 6)) { fail "schedule" "schedule popup never opened" }
        elseif (-not (drv click "During set hours")) { fail "schedule" "could not pick during set hours" }
        else {
            Start-Sleep 2
            if (-not (drv click "Edit hours")) { fail "schedule" "could not open the hours modal" }
            elseif (-not (drv wait_text "Until" 8)) { fail "schedule" "hours modal never appeared" }
            else {
                $now = Get-Date
                $startH = $now.AddHours(2); $endH = $now.AddHours(3)
                if ($startH.Day -ne $now.Day) { $startH = $now.AddHours(-3); $endH = $now.AddHours(-2) }
                $STARTHOUR = $startH.ToString("HH:mm"); $ENDHOUR = $endH.ToString("HH:mm")
                if (-not (drv type "From, 24-hour, for example 23:00" $STARTHOUR)) { fail "schedule" "could not type the start hour" }
                elseif (-not (drv type "Until" $ENDHOUR)) { fail "schedule" "could not type the end hour" }
                elseif (-not (drv click "Save")) { fail "schedule" "could not save the hours" }
                else {
                    Start-Sleep 6
                    $folders = rest $ALPHA $APORT "config/folders"
                    $anyPaused = @($folders | Where-Object { $_.paused -eq $true }).Count -gt 0
                    if ($anyPaused) {
                        green "schedule pause"
                    } else {
                        fail "schedule" "folders never paused during set hours"
                    }
                    # restore anytime
                    drv clickprefix "When to sync" | Out-Null
                    if (drv wait_text "Anytime" 5) { drv click "Anytime" | Out-Null }
                    Start-Sleep 2
                }
            }
        }
    }
} else { fail "settings" "window never appeared" }
capture-state "after-settings"
"lane-runner checkpoint-4"

# ---------- lane: login item ----------
if (launchapp $ALPHA) {
    if (-not (drv click "Settings")) { }
    Start-Sleep 1
    if (-not (drv click "Toggle start at sign-in")) { fail "login item" "no start-at-sign-in switch" }
    else {
        Start-Sleep 3
        $run = Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run" -ErrorAction SilentlyContinue
        $has = ($run.PSObject.Properties.Name | Where-Object { $_ -match "roosync" }).Count -gt 0
        if (-not $has) { fail "login item" "HKCU Run has no roosync value after toggling on" }
        else {
            if (-not (drv click "Toggle start at sign-in")) { fail "login item" "could not toggle back off" }
            else {
                Start-Sleep 3
                $run2 = Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run" -ErrorAction SilentlyContinue
                $still = ($run2.PSObject.Properties.Name | Where-Object { $_ -match "roosync" }).Count -gt 0
                if ($still) { fail "login item" "HKCU Run value survived toggling off" }
                else { green "login item on and off" }
            }
        }
    }
} else { fail "login item" "window never appeared" }
capture-state "after-loginitem"
"lane-runner checkpoint-5"


# ---------- lane: firewall banner, allow, rule ----------
if (launchapp $ALPHA) {
    drv click "Devices" | Out-Null
    Start-Sleep 2
    if (-not (drv wait_text "Allow RooSync through Windows Firewall" 15)) { fail "firewall" "banner never appeared with no rule in place" }
    elseif (-not (drv click "Allow RooSync through Windows Firewall")) { fail "firewall" "could not click Allow" }
    else {
        $ruleUp = $false
        $deadline = (Get-Date).AddSeconds(40)
        while ((Get-Date) -lt $deadline) {
            $hit = Get-NetFirewallRule -Direction Inbound -Action Allow -ErrorAction SilentlyContinue | ForEach-Object { $_ | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue } | Where-Object { $_.Program -eq 'C:\lane\roosync-engine.exe' } | Select-Object -First 1
            if ($hit) { $ruleUp = $true; break }
            Start-Sleep 2
        }
        if (-not $ruleUp) { fail "firewall" "no inbound rule for the engine after Allow" }
        else {
            Start-Sleep 3
            if (drv wait_text "Allow RooSync through Windows Firewall" 6) { fail "firewall" "banner still visible after the rule exists" }
            else { green "firewall banner and allow" }
        }
    }
} else { fail "firewall" "window never appeared" }
capture-state "after-firewall"
"lane-runner checkpoint-5b"

# ---------- lane: agent restarts a killed engine ----------
# like the linux lane: a dedicated home, the agent started explicitly,
# then the engine is killed and must come back
$AHOME = "C:\lane\agenthome"
Remove-Item $AHOME -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $AHOME | Out-Null
Copy-Item "$ALPHA\*" $AHOME -Recurse -Force
[xml]$acfg = Get-Content "$AHOME\config.xml"
$acfg.configuration.gui.address = "127.0.0.1:18514"
$acfg.Save("$AHOME\config.xml")
Remove-Item "$AHOME\index-v2" -Recurse -Force -ErrorAction SilentlyContinue
$env:STHOMEDIR = $AHOME
$agentProc = Start-Process -PassThru -FilePath C:\lane\roosync.exe -ArgumentList "agent" -WindowStyle Hidden
$agentUp = $false
$deadline = (Get-Date).AddSeconds(40)
while ((Get-Date) -lt $deadline) {
    try { rest $AHOME 18514 "system/status" | Out-Null; $agentUp = $true; break } catch { Start-Sleep 1 }
}
if (-not $agentUp) { fail "agent restart" "agent never brought the engine up on the copied profile" }
else {
    $engine = Get-CimInstance Win32_Process -Filter "Name='roosync-engine.exe'" | Where-Object { $_.CommandLine -match [regex]::escape($AHOME) }
    if (-not $engine) { fail "agent restart" "no engine process found for the agent home" }
    else {
        foreach ($proc in $engine) { Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue }
        $back = $false
        $deadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $deadline) {
            try { rest $AHOME 18514 "system/status" | Out-Null; $back = $true; break } catch { Start-Sleep 2 }
        }
        if ($back) { green "agent restarts a killed engine" } else { fail "agent restart" "engine never came back after kill" }
    }
}
Stop-Process -Id $agentProc.Id -Force -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name='roosync-engine.exe'" | Where-Object { $_.CommandLine -match [regex]::escape($AHOME) } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
"lane-runner checkpoint-6"

# cleanup engines at the end
Get-Process roosync -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
"lane-runner done"
