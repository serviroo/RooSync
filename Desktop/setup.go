package main

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base32"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ncruces/zenity"
	"github.com/rooindustries/roosync/core/pairing"
)

type rosterEntry struct {
	row      string
	deviceID string
	addrs    []netip.Addr
	online   bool
	known    bool
	action   string
}

func tailscaleRosterPeers(status tailscaleStatus, own []netip.Addr) []rosterEntry {
	self := map[netip.Addr]bool{}
	for _, addr := range own {
		self[addr] = true
	}
	var out []rosterEntry
	for _, peer := range status.Peers {
		name := strings.TrimSuffix(peer.DNSName, ".")
		if name == "" {
			name = peer.HostName
		}
		var v4, v6 netip.Addr
		for _, raw := range peer.TailscaleIPs {
			addr, err := netip.ParseAddr(raw)
			if err != nil || !pairing.ValidNodeAddr(addr) {
				continue
			}
			if addr.Is4() && !v4.IsValid() {
				v4 = addr
			}
			if addr.Is6() && !v6.IsValid() {
				v6 = addr
			}
		}
		var addrs []netip.Addr
		if v4.IsValid() {
			addrs = append(addrs, v4)
		}
		if v6.IsValid() {
			addrs = append(addrs, v6)
		}
		isSelf := false
		for _, addr := range addrs {
			if self[addr] {
				isSelf = true
			}
		}
		if len(addrs) > 0 && !isSelf {
			row := fmt.Sprintf("%s (%s)", name, addrs[0])
			if len(addrs) > 1 {
				row += fmt.Sprintf(" +%d", len(addrs)-1)
			}
			if !peer.Online {
				row += " - offline"
			}
			out = append(out, rosterEntry{row: row, addrs: addrs, online: peer.Online})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].row < out[j].row })
	return out
}

func knownDeviceEntries(client *restClient) ([]rosterEntry, map[string]deviceConfig, error) {
	data, err := client.do("GET", "/rest/config/devices", nil)
	if err != nil {
		return nil, nil, err
	}
	var devices []deviceConfig
	if err := json.Unmarshal(data, &devices); err != nil {
		return nil, nil, fmt.Errorf("the Syncthing GUI returned an unexpected device list: %w", err)
	}
	status, err := getSystemStatus(client)
	if err != nil {
		return nil, nil, err
	}
	localID, _ := pairing.CanonicalDeviceID(status.MyID)
	byID := map[string]deviceConfig{}
	var out []rosterEntry
	for _, device := range devices {
		canonical, err := pairing.CanonicalDeviceID(device.DeviceID)
		if err != nil || canonical == localID {
			continue
		}
		byID[canonical] = device
		name := device.Name
		if name == "" {
			name = canonical
		}
		out = append(out, rosterEntry{
			row:      fmt.Sprintf("%s — already paired (%s)", name, pairing.Invite{ID: canonical}.Fingerprint()),
			deviceID: canonical,
			known:    true,
		})
	}
	return out, byID, nil
}

const (
	actionShare        = "Share Tailscale invite"
	actionOpen         = "Open Tailscale invite link"
	actionRegister     = "Open roosync:// links with this app"
	actionRetry        = "Retry the Syncthing connection"
	actionStartSync    = "Start sync"
	actionSwitchEngine = "Switch this profile to RooSync"
	actionLoginItem    = "Start RooSync when I sign in"
	actionSeeStatus    = "See folder status"
	actionRenameDevice = "Rename a device"
	actionNameComputer = "Name this computer"
	actionSettings     = "Settings"
	actionLoginItemActive = "RooSync starts when you sign in"
	actionInstallTS    = "Install Tailscale"
	actionSigninTS     = "Sign in to Tailscale"
)

func buildRoster(client *restClient) ([]rosterEntry, error) {
	known, byID, err := knownDeviceEntries(client)
	if err != nil {
		return nil, err
	}
	connected := fetchConnections(client)
	lastSeen := fetchLastSeen(client)
	now := time.Now()
	for i, entry := range known {
		if entry.deviceID != "" {
			known[i].row = entry.row + " — " + devicePresence(entry.deviceID, connected, lastSeen, now)
		}
	}
	var entries []rosterEntry
	if _, tsErr := tailscaleState(); tsErr != nil {
		var missing *tailscaleMissingError
		if errors.As(tsErr, &missing) {
			entries = append(entries, rosterEntry{row: actionInstallTS, action: actionInstallTS})
		}
	} else if status, tsErr := tailscaleState(); tsErr == nil && status.BackendState != "Running" {
		entries = append(entries, rosterEntry{row: actionSigninTS, action: actionSigninTS})
	}
	entries = append(entries, known...)
	if tailscale, tsErr := tailscaleState(); tsErr == nil {
		own, _ := ownTailscaleAddrs(tailscale)
		pinned := map[string]bool{}
		for _, device := range byID {
			for _, address := range device.Addresses {
				hostport := strings.TrimPrefix(address, "tcp://")
				if host, _, err := net.SplitHostPort(hostport); err == nil {
					if parsed, err := netip.ParseAddr(host); err == nil {
						pinned[parsed.String()] = true
					}
				}
			}
		}
		for _, peer := range tailscaleRosterPeers(tailscale, own) {
			covered := false
			for _, addr := range peer.addrs {
				if pinned[addr.String()] {
					covered = true
				}
			}
			if covered {
				continue
			}
			entries = append(entries, peer)
		}
	}
	entries = append(entries,
		rosterEntry{row: actionSeeStatus, action: actionSeeStatus},
		rosterEntry{row: actionRenameDevice, action: actionRenameDevice},
		rosterEntry{row: actionNameComputer, action: actionNameComputer},
		rosterEntry{row: actionSettings, action: actionSettings},
		rosterEntry{row: actionShare, action: actionShare},
		rosterEntry{row: actionOpen, action: actionOpen},
		rosterEntry{row: actionRegister, action: actionRegister},
	)
	if agentRegistered() {
		entries = append(entries, rosterEntry{row: actionLoginItemActive, action: actionLoginItemActive})
	} else {
		entries = append(entries, rosterEntry{row: actionLoginItem, action: actionLoginItem})
	}
	return entries, nil
}

func loginItemEntry() rosterEntry {
	if agentRegistered() {
		return rosterEntry{row: actionLoginItemActive, action: actionLoginItemActive}
	}
	return rosterEntry{row: actionLoginItem, action: actionLoginItem}
}

func restReachableNow(client *restClient) bool {
	probe := *client
	probe.http = loopbackOnlyClient()
	probe.http.Timeout = 2 * time.Second
	probe.http.Transport = client.http.Transport
	_, err := probe.do("GET", "/rest/system/status", nil)
	return err == nil
}

func chooseDevicesGUI() error {
	client, clientErr := openLocalSyncthing()
	errorShown := false
	agentRegistered := false
	for {
		var entries []rosterEntry
		intro := "Which devices do you want to connect?\nCheck one or more, then Continue to review them and choose their folders."
		state := "ok"
		if clientErr != nil {
			state = "noconfig"
			if configPath, pathErr := syncthingConfigPath(); pathErr == nil {
				if _, statErr := os.Stat(configPath); statErr != nil {
					state = "down"
				}
			}
		} else if !restReachableNow(client) {
			state = "down"
		} else if err := requireRooSync(client); err != nil {
			if code, ok := restStatusOf(err); ok && code == 404 {
				state = "stock"
			} else if strings.Contains(err.Error(), "profile extension") {
				state = "stock"
			}
		}
		switch state {
		case "noconfig":
			if !errorShown {
				zenity.Error(clientErr.Error(), zenity.Title("RooSync Pairing"))
				errorShown = true
			}
			intro = "Syncthing is not reachable; only these actions work while it is down."
			entries = []rosterEntry{
				{row: actionRetry, action: actionRetry},
				{row: actionRegister, action: actionRegister},
			}
		case "down":
			intro = "Sync is not running on this device. Pick an action, then Continue."
			entries = []rosterEntry{
				{row: actionStartSync, action: actionStartSync},
				loginItemEntry(),
				{row: actionRegister, action: actionRegister},
			}
		case "stock":
			intro = "This device runs a plain syncthing on the existing profile. RooSync pairing needs the RooSync engine on the same profile."
			entries = []rosterEntry{
				{row: actionSwitchEngine, action: actionSwitchEngine},
				loginItemEntry(),
				{row: actionRegister, action: actionRegister},
			}
		default:
			built, err := buildRoster(client)
			if err != nil {
				if !errorShown {
					zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
					errorShown = true
				}
				intro = "The Syncthing daemon did not answer; only these actions work while it is down."
				entries = []rosterEntry{
					{row: actionStartSync, action: actionStartSync},
					{row: actionRegister, action: actionRegister},
				}
			} else {
				entries = built
				if !agentRegistered {
					agentRegistered = true
					if err := registerAgent(); err != nil {
						fmt.Fprintf(os.Stderr, "roosync-pair: agent registration: %v\n", err)
					}
				}
			}
		}
		rows := make([]string, len(entries))
		byRow := map[string]rosterEntry{}
		for i, entry := range entries {
			rows[i] = entry.row
			byRow[entry.row] = entry
		}
		selections, err := zenity.ListMultiple(
			intro,
			rows,
			zenity.Title("Choose devices"),
			zenity.Width(680),
			zenity.Height(420),
			zenity.CheckList(),
			zenity.OKLabel("Continue"),
			zenity.CancelLabel("Done"),
		)
		if err != nil {
			if errors.Is(err, zenity.ErrCanceled) {
				return nil
			}
			return fmt.Errorf("the device list dialog failed: %w", err)
		}
		if len(selections) == 0 {
			continue
		}
		for _, row := range selections {
			entry := byRow[row]
			switch entry.action {
			case actionRetry:
				fresh, freshErr := openLocalSyncthing()
				client, clientErr = fresh, freshErr
				errorShown = false
				continue
			case actionStartSync:
				if actErr := ensureEngineRunning(); actErr != nil {
					zenity.Error(actErr.Error(), zenity.Title("RooSync Pairing"))
				} else {
					client, clientErr = openLocalSyncthing()
					errorShown = false
				}
				continue
			case actionSwitchEngine:
				if actErr := switchProfileToRooSync(client); actErr != nil {
					zenity.Error(actErr.Error(), zenity.Title("RooSync Pairing"))
				} else {
					client, clientErr = openLocalSyncthing()
					errorShown = false
				}
				continue
			}
			if actErr := dispatchRosterRow(client, entry); actErr != nil {
				zenity.Error(actErr.Error(), zenity.Title("RooSync Pairing"))
			}
		}
	}
}

func switchProfileToRooSync(client *restClient) error {
	confirm := zenity.Question(
		"This signs out nothing and deletes nothing. The plain syncthing now running on this profile stops, and the RooSync engine starts on the same profile with the same devices, folders and settings.\n\nSwitch this profile to RooSync?",
		zenity.Title("Switch to RooSync?"),
		zenity.OKLabel("Switch"),
		zenity.Width(560),
	)
	if confirm != nil {
		if errors.Is(confirm, zenity.ErrCanceled) {
			return nil
		}
		return fmt.Errorf("the switch confirmation failed: %w", confirm)
	}
	config, err := loadLocalGUIConfig()
	if err != nil {
		return err
	}
	client.do("POST", "/rest/system/shutdown", nil)
	waitForPortFree(config, 15*time.Second)
	if restAlive(config) {
		return fmt.Errorf("the running syncthing did not stop when asked through its own REST; refusing to start a second daemon on the same profile")
	}
	if _, err := startEngine(config.ConfigDir); err != nil {
		return err
	}
	return waitForREST(config, 30*time.Second)
}

func dispatchRosterRow(client *restClient, entry rosterEntry) error {
	switch entry.action {
	case actionShare:
		return guiShareInvite()
	case actionSeeStatus:
		return guiFolderStatus(client)
	case actionRenameDevice:
		return renameDeviceGUI(client)
	case actionNameComputer:
		return nameThisComputerGUI(client)
	case actionSettings:
		return settingsGUI(client)
	case actionOpen:
		return guiOpenInvite()
	case actionRegister:
		if err := registerURLHandler(); err != nil {
			return err
		}
		zenity.Info("roosync:// invite links now open with this app for your user.", zenity.Title("RooSync Pairing"))
		return nil
	case actionLoginItem:
		if err := registerAgent(); err != nil {
			return err
		}
		zenity.Info("RooSync now starts when you sign in, and keeps sync running in the background.", zenity.Title("RooSync Pairing"))
		return nil
	case actionLoginItemActive:
		confirm := zenity.Question(
			"RooSync currently starts when you sign in and keeps sync running in the background. Turn this off?",
			zenity.Title("RooSync Pairing"),
			zenity.OKLabel("Turn off"),
			zenity.Width(480),
		)
		if confirm != nil {
			if errors.Is(confirm, zenity.ErrCanceled) {
				return nil
			}
			return confirm
		}
		if err := unregisterAgent(); err != nil {
			return err
		}
		zenity.Info("RooSync no longer starts when you sign in.", zenity.Title("RooSync Pairing"))
		return nil
	case actionInstallTS:
		if err := openURL(tailscaleDownloadURL()); err != nil {
			return err
		}
		return pollTailscaleReady("Install Tailscale with the official package, sign in and connect. This window closes itself once Tailscale is connected.")
	case actionSigninTS:
		if err := tailscaleSignIn(); err != nil {
			return err
		}
		return pollTailscaleReady("Finish signing in to Tailscale in the browser or app. This window closes itself once Tailscale is connected.")
	default:
		if client == nil {
			return fmt.Errorf("Syncthing is not reachable; use %q first", actionStartSync)
		}
		return processRosterEntry(client, entry)
	}
}

func processRosterEntry(client *restClient, entry rosterEntry) error {
	if err := requireRooSync(client); err != nil {
		return err
	}
	if entry.known {
		return chooseFolders(client, entry.deviceID, entry.row)
	}
	if !entry.online {
		zenity.Info("That device is offline in Tailscale right now; connect it and try again.", zenity.Title("RooSync Pairing"))
		return nil
	}
	tailscale, tsErr := tailscaleState()
	if tsErr != nil {
		return fmt.Errorf("Tailscale state is required to reach a tailnet peer: %w", tsErr)
	}
	if _, tsErr := ownTailscaleAddrs(tailscale); tsErr != nil {
		return fmt.Errorf("this device has no active tailnet address: %w", tsErr)
	}
	invite, err := resolveTailnetIdentity(client, entry.addrs, 22000, true)
	if err != nil {
		raw, pickErr := zenity.Entry(
			fmt.Sprintf("Could not reach Syncthing at %s on the default port.\nIf that device uses a different sync port, enter it here.", entry.addrs[0]),
			zenity.Title("Syncthing port"),
		)
		if pickErr != nil {
			if errors.Is(pickErr, zenity.ErrCanceled) {
				return nil
			}
			return err
		}
		portNum, scanErr := strconv.ParseUint(strings.TrimSpace(raw), 10, 16)
		if scanErr != nil || portNum == 0 {
			return fmt.Errorf("%q is not a valid port", strings.TrimSpace(raw))
		}
		invite, err = resolveTailnetIdentity(client, entry.addrs, uint16(portNum), false)
		if err != nil {
			return err
		}
	}
	if err := refuseSelfInvite(client, invite); err != nil {
		return err
	}
	return reviewAndApplyGUI(client, invite)
}

func discoveryEndpoint(client *restClient, addr netip.Addr) (netip.AddrPort, bool) {
	data, err := client.do("GET", "/rest/system/discovery", nil)
	if err != nil {
		return netip.AddrPort{}, false
	}
	var discovered map[string]struct {
		Addresses []string `json:"addresses"`
	}
	if err := json.Unmarshal(data, &discovered); err != nil {
		return netip.AddrPort{}, false
	}
	for _, entry := range discovered {
		for _, raw := range entry.Addresses {
			hostport, ok := strings.CutPrefix(raw, "tcp://")
			if !ok {
				continue
			}
			parsed, err := netip.ParseAddrPort(hostport)
			if err != nil || parsed.Addr() != addr || parsed.Port() == 0 {
				continue
			}
			return parsed, true
		}
	}
	return netip.AddrPort{}, false
}

func tailnetCandidates(addrs []netip.Addr, discovered map[netip.Addr]netip.AddrPort, port uint16, useDiscovery bool) []netip.AddrPort {
	var candidates []netip.AddrPort
	seen := map[netip.AddrPort]bool{}
	for _, addr := range addrs {
		if useDiscovery {
			if ep, ok := discovered[addr]; ok && !seen[ep] {
				seen[ep] = true
				candidates = append(candidates, ep)
			}
		}
		ep := netip.AddrPortFrom(addr, port)
		if !seen[ep] {
			seen[ep] = true
			candidates = append(candidates, ep)
		}
	}
	return candidates
}

func resolveTailnetIdentity(client *restClient, addrs []netip.Addr, port uint16, discovery bool) (pairing.Invite, error) {
	discovered := map[netip.Addr]netip.AddrPort{}
	if discovery {
		for _, addr := range addrs {
			if ep, ok := discoveryEndpoint(client, addr); ok {
				discovered[addr] = ep
			}
		}
	}
	candidates := tailnetCandidates(addrs, discovered, port, discovery)
	var lastErr error
	for _, endpoint := range candidates {
		invite, err := resolveTailnetPeer(client, endpoint)
		if err == nil {
			return invite, nil
		}
		lastErr = err
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("no usable tailnet address")
	}
	return pairing.Invite{}, lastErr
}

func resolveTailnetPeer(client *restClient, endpoint netip.AddrPort) (pairing.Invite, error) {
	var zero pairing.Invite
	if !pairing.ValidNodeAddr(endpoint.Addr()) {
		return zero, fmt.Errorf("%s is not a tailnet address; refusing to identify arbitrary hosts", endpoint.Addr())
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	conn, err := (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, "tcp", endpoint.String())
	if err != nil {
		return zero, fmt.Errorf("no Syncthing listener answered at %s: %w", endpoint, err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(8 * time.Second))
	tlsConn := tls.Client(conn, &tls.Config{
		InsecureSkipVerify: true,
		NextProtos:         []string{"bep/1.0"},
		MinVersion:         tls.VersionTLS13,
	})
	if err := tlsConn.HandshakeContext(ctx); err != nil {
		return zero, fmt.Errorf("the listener at %s did not complete the Syncthing TLS handshake: %w", endpoint, err)
	}
	state := tlsConn.ConnectionState()
	if state.NegotiatedProtocol != "bep/1.0" {
		return zero, fmt.Errorf("the listener at %s is not a Syncthing BEP endpoint (ALPN %q)", endpoint, state.NegotiatedProtocol)
	}
	if len(state.PeerCertificates) != 1 {
		return zero, fmt.Errorf("the listener at %s presented %d certificates instead of one", endpoint, len(state.PeerCertificates))
	}
	sum := sha256.Sum256(state.PeerCertificates[0].Raw)
	rawID := base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(sum[:])
	data, err := client.do("GET", "/rest/svc/deviceid?id="+rawID, nil)
	if err != nil {
		return zero, err
	}
	var converted struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(data, &converted); err != nil {
		return zero, fmt.Errorf("the Syncthing GUI returned an unexpected device ID conversion: %w", err)
	}
	id, err := pairing.CanonicalDeviceID(converted.ID)
	if err != nil {
		return zero, fmt.Errorf("the device at %s did not yield a canonical Syncthing ID: %w", endpoint, err)
	}
	return pairing.Invite{ID: id, Endpoint: endpoint}, nil
}

type folderDeviceEntry struct {
	DeviceID string `json:"deviceID"`
}

type folderEntry struct {
	ID           string              `json:"id"`
	Label        string              `json:"label"`
	Path         string              `json:"path"`
	ResolvedPath string              `json:"resolvedPath"`
	Type         string              `json:"type"`
	Devices      []folderDeviceEntry `json:"devices"`
}

func canonicalOf(raw string) string {
	canonical, err := pairing.CanonicalDeviceID(raw)
	if err != nil {
		return ""
	}
	return canonical
}

func sameResolvedPath(a, b string) bool {
	if a == "" || b == "" {
		return false
	}
	if a == b {
		return true
	}
	sa, errA := os.Stat(a)
	sb, errB := os.Stat(b)
	if errA != nil || errB != nil {
		return false
	}
	return os.SameFile(sa, sb)
}

const chooseAnotherRow = "Choose another folder…"

type folderRow struct {
	folder  folderEntry
	row     string
	key     string
	shared  bool
	newPath bool
}

func folderRows(folders []folderEntry, canonical string) []folderRow {
	var rows []folderRow
	for _, folder := range folders {
		label := folder.Label
		if label == "" {
			label = folder.ID
		}
		shared := false
		for _, entry := range folder.Devices {
			if canonicalOf(entry.DeviceID) == canonical {
				shared = true
				break
			}
		}
		rows = append(rows, folderRow{
			folder: folder,
			row:    fmt.Sprintf("%s — %s [%s]", label, folder.Path, folder.ID),
			key:    "cfg:" + folder.ID,
			shared: shared,
		})
	}
	return rows
}

func chooseFolders(client *restClient, deviceID, displayName string) error {
	canonical, err := pairing.CanonicalDeviceID(deviceID)
	if err != nil {
		return err
	}
	if _, err := client.do("GET", deviceConfigPath(canonical), nil); err != nil {
		return fmt.Errorf("the device %s is not configured in Syncthing anymore", displayName)
	}
	data, err := client.do("GET", "/rest/roosync/v1/folders", nil)
	if err != nil {
		return err
	}
	var folders []folderEntry
	if err := json.Unmarshal(data, &folders); err != nil {
		return fmt.Errorf("the Syncthing GUI returned an unexpected folder list: %w", err)
	}
	rows := folderRows(folders, canonical)
	staged := map[string]bool{}
	for {
		var items []string
		var defaults []string
		byRow := map[string]folderRow{}
		for _, r := range rows {
			if r.shared {
				continue
			}
			items = append(items, r.row)
			byRow[r.row] = r
			if staged[r.key] {
				defaults = append(defaults, r.row)
			}
		}
		items = append(items, chooseAnotherRow)
		intro := fmt.Sprintf("Which folders should %s get?\nCheck folders to share, or pick another folder, then Continue.", displayName)
		var already []string
		for _, r := range rows {
			if r.shared {
				already = append(already, r.row)
			}
		}
		if len(already) > 0 {
			intro += "\nAlready shared: " + strings.Join(already, "; ")
		}
		options := []zenity.Option{
			zenity.Title("Choose folders"),
			zenity.Width(760),
			zenity.Height(460),
			zenity.CheckList(),
			zenity.OKLabel("Continue"),
			zenity.CancelLabel("Not now"),
		}
		if len(defaults) > 0 {
			options = append(options, zenity.DefaultItems(defaults...))
		}
		selections, err := zenity.ListMultiple(intro, items, options...)
		if err != nil {
			if errors.Is(err, zenity.ErrCanceled) {
				return nil
			}
			return fmt.Errorf("the folder list dialog failed: %w", err)
		}
		wantBrowse := false
		next := map[string]bool{}
		for _, row := range selections {
			if row == chooseAnotherRow {
				wantBrowse = true
				continue
			}
			if r, ok := byRow[row]; ok {
				next[r.key] = true
			}
		}
		staged = next
		if wantBrowse {
			path, pickErr := zenity.SelectFile(zenity.Directory(), zenity.Title("Choose a folder to share"))
			if pickErr == nil && path != "" {
				candidate := ""
				matches := 0
				for _, r := range rows {
					if sameResolvedPath(r.folder.ResolvedPath, path) {
						matches++
						candidate = r.key
					}
				}
				switch {
				case matches > 1:
					zenity.Error("That path is bound to more than one configured folder; share it through the existing row instead.", zenity.Title("RooSync Pairing"))
				case matches == 1:
					staged[candidate] = true
				default:
					key := "new:" + path
					row := folderRow{
						folder:  folderEntry{Path: path},
						row:     fmt.Sprintf("%s - %s [new folder]", filepath.Base(path), path),
						key:     key,
						newPath: true,
					}
					rows = append(rows, row)
					staged[key] = true
				}
			}
			continue
		}
		var chosen []folderRow
		for _, r := range rows {
			if staged[r.key] && !r.shared {
				chosen = append(chosen, r)
			}
		}
		if len(chosen) == 0 {
			continue
		}
		var names []string
		for _, r := range chosen {
			names = append(names, r.row)
		}
		shareErr := zenity.Question(
			fmt.Sprintf("Share these %d folder(s) with %s?\n\n%s\n\nNothing else changes.", len(chosen), displayName, strings.Join(names, "\n")),
			zenity.Title("Share folders?"),
			zenity.OKLabel("Share"),
			zenity.Width(640),
		)
		if shareErr != nil {
			if errors.Is(shareErr, zenity.ErrCanceled) {
				continue
			}
			return fmt.Errorf("the share confirmation failed: %w", shareErr)
		}
		return shareChosenFolders(client, canonical, displayName, chosen)
	}
}

func shareChosenFolders(client *restClient, canonical, displayName string, chosen []folderRow) error {
	deviceData, err := client.do("GET", deviceConfigPath(canonical), nil)
	if err != nil {
		return fmt.Errorf("the device %s is not configured in Syncthing anymore", displayName)
	}
	var device deviceConfig
	if err := json.Unmarshal(deviceData, &device); err != nil {
		return fmt.Errorf("the Syncthing GUI returned an unexpected device entry: %w", err)
	}
	passwords := map[string]string{}
	if device.Untrusted {
		var defaultsType string
		for _, r := range chosen {
			folderType := r.folder.Type
			if r.newPath {
				if defaultsType == "" {
					defaults, err := client.do("GET", "/rest/config/defaults/folder", nil)
					if err != nil {
						return err
					}
					var value struct {
						Type string `json:"type"`
					}
					if err := json.Unmarshal(defaults, &value); err != nil {
						return err
					}
					defaultsType = value.Type
				}
				folderType = defaultsType
			}
			if folderType == "receiveencrypted" {
				continue
			}
			label := r.folder.Label
			if label == "" {
				label = filepath.Base(r.folder.Path)
			}
			for {
				pw, pwErr := zenity.Entry(
					"Folder password for "+label,
					zenity.HideText(),
					zenity.Title("Encrypted share"),
				)
				if pwErr != nil {
					if errors.Is(pwErr, zenity.ErrCanceled) {
						return nil
					}
					return fmt.Errorf("the password dialog failed: %w", pwErr)
				}
				if strings.TrimSpace(pw) == "" {
					continue
				}
				passwords[r.key] = pw
				break
			}
		}
	}
	var shared []string
	var failures []string
	for _, r := range chosen {
		if err := shareStagedFolder(client, canonical, device.Untrusted, r, passwords[r.key]); err != nil {
			failures = append(failures, fmt.Sprintf("%s: %v", r.row, err))
		} else {
			shared = append(shared, r.row)
		}
	}
	switch {
	case len(failures) > 0 && len(shared) > 0:
		return fmt.Errorf("shared %d folder(s), but %d failed:\n%s\nReopen the folder list to retry the failed ones.", len(shared), len(failures), strings.Join(failures, "\n"))
	case len(failures) > 0:
		return fmt.Errorf("no folder was shared:\n%s", strings.Join(failures, "\n"))
	default:
		zenity.Info(fmt.Sprintf("Shared %d folder(s) with %s.", len(shared), displayName), zenity.Title("RooSync Pairing"))
		return nil
	}
}

func shareStagedFolder(client *restClient, canonical string, untrusted bool, r folderRow, password string) error {
	request := map[string]any{
		"deviceID":          canonical,
		"expectedUntrusted": untrusted,
	}
	if password != "" {
		request["encryptionPassword"] = password
	}
	if r.newPath {
		request["pickedPath"] = r.folder.Path
	} else {
		request["folderID"] = r.folder.ID
		request["expectedPath"] = r.folder.Path
	}
	body, err := json.Marshal(request)
	if err != nil {
		return err
	}
	data, err := client.do("POST", "/rest/roosync/v1/share", body)
	if err != nil {
		if password != "" {
			if statusErr, ok := err.(*restStatusError); ok {
				return fmt.Errorf("the daemon refused the encrypted share (%s)", statusErr.Status)
			}
		}
		return err
	}
	var saved struct {
		ID   string `json:"id"`
		Path string `json:"path"`
	}
	if err := json.Unmarshal(data, &saved); err != nil || saved.ID == "" {
		return fmt.Errorf("the daemon returned an unexpected share response")
	}
	if !r.newPath {
		if saved.ID != r.folder.ID {
			return fmt.Errorf("the daemon shared folder %s instead of the selected %s", saved.ID, r.folder.ID)
		}
		if saved.Path != r.folder.Path {
			return fmt.Errorf("the daemon reports the shared folder path as %q instead of the selected %q", saved.Path, r.folder.Path)
		}
	}
	return nil
}
