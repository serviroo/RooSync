#!/usr/bin/env bash
set -euo pipefail

measure() {
	engine=$1 order=$2 route=$3 profile=$4 relay=$5
	[[ $(readlink /proc/self/ns/net) != "$6" ]] || exit 1
	umask 077
	work=$(mktemp -d "${TMPDIR:-/tmp}/roosync-measure.XXXXXXXX")
	pids=()
	trap '
		if ((${#pids[@]})); then
			kill "${pids[@]}" 2>/dev/null || :
			wait "${pids[@]}" 2>/dev/null || :
		fi
		rm -rf -- "${work:?}"
	' EXIT
	export HOME="$work" XDG_CONFIG_HOME="$work/config" XDG_STATE_HOME="$work/state"
	unset STGUIAPIKEY STGUIADDRESS STHOMEDIR STCONFDIR STDATADIR
	ip link set lo mtu 1500 up
	mkdir "$work/source" "$work/target"

	die() { printf '%s\n' "$*" >&2; exit 1; }
	clock_ms() {
		read -r uptime _ </proc/uptime
		now=$((10#${uptime%.*} * 1000 + 10#${uptime#*.} * 10))
	}
	api() {
		local port=$1 path=$2
		shift 2
		curl --noproxy '*' -fsS --max-time 10 -H @"$work/$port/header" \
			-H 'Content-Type: application/json' "$@" "http://127.0.0.1:$port/rest/$path"
	}
	start() {
		local port=$1 listener=$2 home="$work/$1"
		"$engine" generate --home="$home" --no-port-probing >"$work/$port.log" 2>&1
		sed -i -E \
			-e "s#<address>127.0.0.1:8384</address>#<address>127.0.0.1:$port</address>#" \
			-e "s#<listenAddress>[^<]*</listenAddress>#<listenAddress>$listener</listenAddress>#" \
			-e 's#<(globalAnnounceEnabled|localAnnounceEnabled|natEnabled)>true</[^>]+>#<\1>false</\1>#' \
			-e 's#<progressUpdateIntervalS>[^<]+#<progressUpdateIntervalS>1#' "$home/config.xml"
		sed -n 's/.*<apikey>\([^<]*\)<\/apikey>.*/X-API-Key: \1/p' "$home/config.xml" >"$home/header"
		"$engine" serve --home="$home" --no-browser --no-restart >>"$work/$port.log" 2>&1 &
		pids+=("$!")
		api "$port" system/ping --retry 6 --retry-connrefused --retry-max-time 30 -o /dev/null
	}
	shape() {
		local port=$1
		shift
		tc qdisc add dev lo root handle 1: prio bands 3 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
		tc qdisc add dev lo parent 1:3 handle 30: netem "$@"
		tc filter add dev lo parent 1: protocol ip prio 1 u32 match ip protocol 6 0xff \
			match ip sport "$port" 0xffff flowid 1:3
		if [[ $route == direct ]]; then
			tc filter add dev lo parent 1: protocol ip prio 2 u32 match ip protocol 6 0xff \
				match ip dport "$port" 0xffff flowid 1:3
		fi
	}
	source_port=18384
	target_port=18385
	metered_port=0 metered_bytes=null allowed_at=0 allowed_progress=null
	sync_port=22001
	listener="tcp://127.0.0.1:$sync_port"
	expected=tcp
	if [[ $route == relay ]]; then
		sync_port=22067
		listener="relay://127.0.0.1:$sync_port"
		expected=relay
		mkdir "$work/relay"
		"$relay" -pools= -status-srv= -listen="127.0.0.1:$sync_port" -keys="$work/relay" >"$work/relay.log" 2>&1 &
		pids+=("$!")
	fi
	start "$source_port" "$listener"
	start "$target_port" tcp://127.0.0.1:22002
	sender=$(api "$source_port" system/status | jq -er .myID)
	receiver=$(api "$target_port" system/status | jq -er .myID)
	[[ $sender != "$receiver" ]] || die "Expected two different devices"
	add_peer() {
		api "$1" config/devices -d "$(jq -nc --arg id "$2" --arg addr "$3" --argjson pause "$4" \
			'{deviceID:$id,addresses:[$addr],paused:$pause,compression:"never",autoAcceptFolders:false}')" >/dev/null
	}
	add_peer "$source_port" "$receiver" dynamic false
	add_peer "$target_port" "$sender" "$listener" true
	ethtool -K lo tso off gso off gro off >&2
	video_mib=32
	folder_type=sendreceive
	password=
	cuts=0
	case "$profile" in
		healthy) ;;
		metered-download) metered_port=$target_port ;;
		metered-upload) metered_port=$source_port ;;
		slow) video_mib=2048; shape "$sync_port" rate 128kbit ;;
		latency) shape "$sync_port" delay 250ms ;;
		loss5) shape "$sync_port" loss 5% ;;
		loss10) shape "$sync_port" loss 10% ;;
		combined) shape "$sync_port" delay 250ms loss 5% ;;
		resume|resume-refused|encrypted)
			cuts=2
			if [[ $profile == encrypted ]]; then
				folder_type=receiveencrypted
				password=$(openssl rand -hex 16)
			fi
			api "$source_port" config/options -X PATCH \
				-d '{"limitBandwidthInLan":true,"maxSendKbps":1024}' >/dev/null
			;;
	esac
	dd if=/dev/zero bs=1M count="$video_mib" status=none |
		openssl enc -aes-128-ctr -K 00000000000000000000000000000000 -iv 00000000000000000000000000000000 \
			-out "$work/source/Video.mov"
	printf '%04096d' 1 >"$work/source/Note.md"
	(cd "$work/source" && sha256sum Note.md Video.mov) >"$work/hashes"
	useful=$((video_mib * 1048576 + 4096))
	add_folder() {
		local data
		data=$(jq -nc --arg path "$work/$2" --arg peer "$3" --arg type "$4" --arg order "$5" --arg pw "$6" \
			'{id:"bench",path:$path,type:$type,order:$order,devices:[{deviceID:$peer,encryptionPassword:$pw}]}')
		api "$1" config/folders --data-binary @- <<<"$data" >/dev/null
	}
	add_folder "$source_port" source "$receiver" sendreceive random "$password"
	add_folder "$target_port" target "$sender" "$folder_type" "$order" ""
	if ((metered_port)); then
		api "$metered_port" 'roosync/v1/folder?folder=bench' -X PATCH -d '{"rooDataSaver":true}' >/dev/null
		api "$metered_port" roosync/v1/network -d '{"metered":true,"usable":true,"changed":true}' >/dev/null
	fi
	api "$source_port" 'db/scan?folder=bench' -X POST >/dev/null
	api "$source_port" 'db/status?folder=bench' | jq -e --argjson size "$useful" \
		'.localFiles == 2 and .localBytes == $size' >/dev/null || die "Source scan did not include both files"
	pause="system/pause?device=$sender"
	resume="system/resume?device=$sender"
	connections() { api "$target_port" system/connections; }
	network_blocks() {
		curl --noproxy '*' -fsS --max-time 10 -H @"$work/$target_port/header" "http://127.0.0.1:$target_port/metrics" |
			awk '$1 == "syncthing_model_folder_processed_bytes_total{folder=\"bench\",source=\"network\"}" {bytes=$2}
				END {printf "%.0f", bytes+0}'
	}
	initial=$(connections | jq -er .total.inBytesTotal)
	nft add table ip roosync
	nft 'add chain ip roosync output { type filter hook output priority 0; policy accept; }'
	nft add counter ip roosync shaped
	nft add rule ip roosync output tcp sport "$sync_port" counter name shaped
	if [[ $route == direct ]]; then
		nft add rule ip roosync output tcp dport "$sync_port" counter name shaped
	fi
	link_bytes() {
		nft -j list counter ip roosync shaped | jq -er '.nftables[] | .counter.bytes // empty'
	}
	cursor=0
	events() {
		local result
		result=$(api "$target_port" "events?since=$cursor&timeout=${1:-1}&events=DeviceConnected,DeviceDisconnected,DownloadProgress,ItemFinished,StateChanged")
		clock_ms
		cursor=$(jq -r --argjson last "$cursor" '.[-1].id // $last' <<<"$result")
	}
	events 0
	if [[ $profile != encrypted ]]; then
		mkfifo "$work/observe"
		LC_ALL=C inotifywait -t 1800 -e moved_to,close_write --include '/Note[.]md$' \
			--format %f "$work/target" >"$work/observe" 2>&1 &
		pids+=("$!")
		exec 3<"$work/observe"
		while read -r line <&3 && [[ $line != "Watches established." ]]; do
			[[ $line == "Setting up watches." ]] || die "Could not watch the recipient: $line"
		done
		[[ $line == "Watches established." ]] || die "Recipient watcher stopped"
		(
			read -r file <&3
			[[ $file == Note.md ]]
			cmp "$work/source/Note.md" "$work/target/Note.md"
			clock_ms
			printf '%d\n' "$now" >"$work/opened"
			mv "$work/opened" "$work/readable"
		) &
		pids+=("$!")
		exec 3<&-
	fi
	clock_ms
	started=$now last_progress=$now deadline=$((now + 1800000))
	connected=0 first_note=null previous=0 longest_gap=0 recovery='[]' interrupted=0 reconnected=0 lifted=
	at_note=0 stalled=0
	api "$target_port" "$resume" -X POST >/dev/null
	for ((;;)); do
		events
		if [[ $profile == resume-refused ]] && ((interrupted && now-interrupted > 30000)); then
			die "No renewed progress within 30s of resume"
		fi
		((now < deadline)) || die "Transfer timed out: $route $profile $order"
		stats=$(connections)
		kind=$(jq -r --arg id "$sender" '.connections[$id] | if .connected then .type else "" end' <<<"$stats")
		if [[ -n $kind ]]; then
			[[ $kind == "$expected"-* ]] || die "Transfer used the wrong route: $kind"
			if ((connected == 0)); then connected=$now last_progress=$now; fi
			if ((interrupted && !reconnected)); then reconnected=$now; fi
		fi
		status=$(api "$target_port" 'db/status?folder=bench')
		done_bytes=$(network_blocks)
		clock_ms
		if [[ $first_note == null && -s $work/readable ]]; then
			read -r readable <"$work/readable"
			first_note=$((readable - started))
			at_note=$done_bytes
		fi
		if ((metered_port && !allowed_at)); then
			((done_bytes <= 4096)) || die "Large file progressed on a metered route"
			((now < started + 90000)) || die "Small change did not arrive on the metered route"
			if [[ $first_note != null ]] && ((now - started - first_note >= 5000)); then
				api "$metered_port" 'roosync/v1/transfers?folder=bench' |
					jq -e '.metered and .dataSaver and any(.files[]; .name=="Video.mov" and .state=="deferred")
						and (.peers | length == 1) and all(.peers[]; .state!="confirmed")' >/dev/null || die "Deferred file not reported as pending"
				[[ $(network_blocks) == 4096 ]] || die "Unexpected payload on the metered route"
				metered_bytes=$(connections | jq -er --argjson initial "$initial" '.total.inBytesTotal - $initial')
				clock_ms
				allowed_at=$now
				api "$metered_port" roosync/v1/network -d '{"metered":false,"usable":true,"changed":true}' >/dev/null
			fi
		elif ((allowed_at && done_bytes > 4096)) && [[ $allowed_progress == null ]]; then
			allowed_progress=$((now - allowed_at))
		fi
		if [[ -n $kind ]] && ((done_bytes > previous)); then
			gap=$((now - last_progress))
			if ((gap > longest_gap)); then longest_gap=$gap; fi
			if ((gap > 2000)); then stalled=$((stalled + gap - 2000)); fi
			if ((interrupted)); then
				recovery=$(jq -c --argjson connect "$((reconnected - interrupted))" --argjson progress "$((now - reconnected))" \
					'. + [{reconnectMs:$connect,connectedToNewProgressMs:$progress}]' <<<"$recovery")
				interrupted=0 reconnected=0
			fi
			previous=$done_bytes last_progress=$now
		fi
		if [[ -n $kind ]] && ((cuts > 0 && interrupted == 0 && previous >= (3 - cuts) * 8388608)); then
			api "$target_port" "$pause" -X POST >/dev/null
			cut_deadline=$((now + 30000))
			until connections | jq -e --arg id "$sender" '.connections[$id].connected == false' >/dev/null; do
				events
				((now < cut_deadline)) || die "Peer did not disconnect"
			done
			previous=$(network_blocks)
			if [[ $profile == resume-refused && $cuts -eq 1 ]]; then
				api "$source_port" "system/pause?device=$receiver" -X POST >/dev/null
				start_line=$(wc -l <"$work/$target_port.log")
			fi
			clock_ms
			interrupted=$now cuts=$((cuts - 1))
			api "$target_port" "$resume" -X POST >/dev/null
			if [[ $profile == resume-refused && $cuts -eq 0 ]]; then
				until tail -n +$((start_line+1)) "$work/$target_port.log" | grep -F "Failed to exchange Hello" >/dev/null; do
					events
					((now < interrupted + 15000)) || die "Missing first refused hello"
				done
				api "$source_port" "system/resume?device=$receiver" -X POST >/dev/null
				printf "peer available again after failed dial at %dms\n" "$((now-interrupted))" >&2
			fi
			continue
		fi
		if [[ $profile == slow && $first_note != null && -z $lifted ]] && ((previous > at_note + 1048576)); then
			lifted=$((now - started))
			tc qdisc del dev lo root
		fi
		if [[ -n $kind && ( $profile == encrypted || $first_note != null ) ]] && jq -e '.localFiles == 2 and .needTotalItems == 0 and .state == "idle" and .errors == 0' \
			<<<"$status" >/dev/null; then
			break
		fi
	done
	finished=$((now - started))
	transmitted=$(link_bytes)
	((transmitted >= useful)) || die "Missing link traffic on $route"
	received=$(connections | jq -er .total.inBytesTotal)
	received=$((received - initial))
	reused=$(api "$target_port" svc/report | jq -er '.blockStats.reused // 0')
	pulled=$(network_blocks)
	((pulled > 0)) || die "Missing network block count"
	repeated=null
	verified="$work/target"
	if [[ $profile == encrypted ]]; then
		verified="$work/plain"
		mkdir "$verified"
		FOLDER_PASSWORD="$password" "$engine" decrypt --to="$verified" "$work/target" >&2
	else
		[[ $first_note != null ]] || die "Note could not be opened"
		((pulled >= useful)) || die "Incomplete block counters"
		repeated=$((pulled - useful))
	fi
	(cd "$verified" && sha256sum --check --status "$work/hashes") || die "Content mismatch"
	[[ $profile != slow || -n $lifted ]] || die "No sustained video progress after the note opened at 128 Kbps"
	[[ $metered_port == 0 || $allowed_progress != null ]] || die "No video progress after the metered period"
	if ((metered_port)); then
		((allowed_progress <= 30000)) || die "Video progress took too long after unmetering"
	fi
	if [[ $profile == resume || $profile == resume-refused || $profile == encrypted ]]; then
		[[ $(jq length <<<"$recovery") == 2 ]] || die "Did not observe two resumptions"
		[[ $profile == encrypted || $reused -gt 0 ]] || die "No verified partial blocks reused"
	fi
	jq -n --arg engine "$(sha256sum "$engine" | cut -d' ' -f1)" --arg order "$order" --arg route "$route" \
		--arg profile "$profile" --argjson connect "$((connected - started))" --argjson note "$first_note" \
		--argjson elapsed "$finished" --argjson lift "${lifted:-null}" --argjson useful "$useful" \
		--argjson pulled "$pulled" --argjson repeated "$repeated" \
		--argjson transmitted "$transmitted" --argjson stalled "$stalled" \
		--argjson metered "$metered_bytes" --argjson allowed "$allowed_progress" \
		--argjson received "$received" --argjson gap "$longest_gap" --argjson reuse "$reused" --argjson recovery "$recovery" \
		--argjson atNote "$at_note" \
		'{engine:$engine,order:$order,route:$route,profile:$profile,connectedMs:$connect,noteReadableMs:$note,
		  sampledBlockBytesAtNote: (if $note == null then null else $atNote end),
		  completedMs:$elapsed,rateLimitLiftedMs:$lift,usefulBytes:$useful,inboundProtocolBytes:$received,
		  networkBlockBytes:$pulled,repeatedBlockBytes:$repeated,extraProtocolBytes:($received-$useful),
		  linkIpBytes:$transmitted,extraLinkIpBytes:($transmitted-$useful),
		  longestProgressGapMs:$gap,progressGapTimeBeyond2sMs:$stalled,reusedBlockUnits:$reuse,
		  meteredInboundProtocolBytes:$metered,unmeteredToVideoProgressMs:$allowed,interruptions:$recovery,sha256Verified:true}'
}

usage() {
	printf '%s\n' "Usage: bash $0 ENGINE random|smallestFirst direct|relay healthy|slow|latency|loss5|loss10|resume|resume-refused|encrypted|combined|metered-download|metered-upload [STRELAYSRV]" >&2
	exit 2
}
[[ $# == 4 || $# == 5 ]] || usage
[[ -x $1 && -f $1 && ( $2 == random || $2 == smallestFirst ) ]] || usage
[[ ( $3 == direct && $# == 4 ) || ( $3 == relay && -x ${5:-} && -f ${5:-} ) ]] || usage
case "$4" in healthy|slow|latency|loss5|loss10|resume|resume-refused|encrypted|combined|metered-download|metered-upload) ;; *) usage ;; esac
export -f measure
unshare --user --map-root-user --net bash -euo pipefail -c 'measure "$@"' _ \
	"$(realpath "$1")" "$2" "$3" "$4" "${5:-}" "$(readlink /proc/self/ns/net)"
