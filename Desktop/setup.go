package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base32"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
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
	addr     netip.Addr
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
		chosen := v4
		if !chosen.IsValid() {
			chosen = v6
		}
		if chosen.IsValid() && !self[chosen] {
			row := fmt.Sprintf("%s (%s)", name, chosen)
			if !peer.Online {
				row += " — offline"
			}
			out = append(out, rosterEntry{row: row, addr: chosen, online: peer.Online})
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
	actionShare    = "Share Tailscale invite"
	actionOpen     = "Open Tailscale invite link"
	actionRegister = "Open roosync:// links with this app"
)

func guiEntryRoot() error {
	err := chooseDevicesGUI()
	if err != nil {
		zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
	}
	return err
}

func actionOnlyRoster() error {
	for {
		rows := []string{actionShare, actionOpen, actionRegister}
		selections, err := zenity.ListMultiple(
			"Syncthing is not reachable, but these actions still work.",
			rows,
			zenity.Title("RooSync Pairing"),
			zenity.Width(520),
			zenity.Height(240),
			zenity.CheckList(),
			zenity.OKLabel("Continue"),
			zenity.CancelLabel("Done"),
		)
		if err != nil {
			if errors.Is(err, zenity.ErrCanceled) {
				return nil
			}
			return fmt.Errorf("the action list dialog failed: %w", err)
		}
		if len(selections) == 0 {
			continue
		}
		for _, row := range selections {
			switch row {
			case actionShare:
				if err := guiShareInvite(); err != nil {
					zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
				}
			case actionOpen:
				if err := guiOpenInvite(); err != nil {
					zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
				}
			case actionRegister:
				if err := registerURLHandler(); err != nil {
					zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
				} else {
					zenity.Info("roosync:// invite links now open with this app for your user.", zenity.Title("RooSync Pairing"))
				}
			}
		}
	}
}

func buildRoster(client *restClient) ([]rosterEntry, error) {
	known, byID, err := knownDeviceEntries(client)
	if err != nil {
		return nil, err
	}
	var entries []rosterEntry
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
			if pinned[peer.addr.String()] {
				continue
			}
			entries = append(entries, peer)
		}
	}
	entries = append(entries,
		rosterEntry{row: actionShare, action: actionShare},
		rosterEntry{row: actionOpen, action: actionOpen},
		rosterEntry{row: actionRegister, action: actionRegister},
	)
	return entries, nil
}

func chooseDevicesGUI() error {
	client, err := openLocalSyncthing()
	if err != nil {
		zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
		return actionOnlyRoster()
	}
	for {
		entries, err := buildRoster(client)
		if err != nil {
			return err
		}
		rows := make([]string, len(entries))
		byRow := map[string]rosterEntry{}
		for i, entry := range entries {
			rows[i] = entry.row
			byRow[entry.row] = entry
		}
		selections, err := zenity.ListMultiple(
			"Which devices do you want to connect?\nCheck one or more, then Continue to review them and choose their folders.",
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
			case actionShare:
				if err := guiShareInvite(); err != nil {
					zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
				}
			case actionOpen:
				if err := guiOpenInvite(); err != nil {
					zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
				}
			case actionRegister:
				if err := registerURLHandler(); err != nil {
					zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
				} else {
					zenity.Info("roosync:// invite links now open with this app for your user.", zenity.Title("RooSync Pairing"))
				}
			default:
				if err := processRosterEntry(client, entry); err != nil {
					zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
				}
			}
		}
	}
}

func processRosterEntry(client *restClient, entry rosterEntry) error {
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
	endpoint := netip.AddrPortFrom(entry.addr, 22000)
	if discovered, ok := discoveryEndpoint(client, entry.addr); ok {
		endpoint = discovered
	}
	invite, err := resolveTailnetPeer(client, endpoint)
	if err != nil {
		raw, pickErr := zenity.Entry(
			fmt.Sprintf("Could not reach Syncthing at %s.\nIf that device uses a different sync port, enter it here.", endpoint),
			zenity.Title("Syncthing port"),
		)
		if pickErr != nil {
			return err
		}
		portNum, scanErr := strconv.ParseUint(strings.TrimSpace(raw), 10, 16)
		if scanErr != nil || portNum == 0 {
			return fmt.Errorf("%q is not a valid port", strings.TrimSpace(raw))
		}
		endpoint = netip.AddrPortFrom(entry.addr, uint16(portNum))
		invite, err = resolveTailnetPeer(client, endpoint)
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

type folderEntry struct {
	ID      string            `json:"id"`
	Label   string            `json:"label"`
	Path    string            `json:"path"`
	Devices []json.RawMessage `json:"devices"`
}

func folderDeviceID(raw json.RawMessage) string {
	var entry struct {
		DeviceID string `json:"deviceID"`
	}
	if json.Unmarshal(raw, &entry) == nil {
		if canonical, err := pairing.CanonicalDeviceID(entry.DeviceID); err == nil {
			return canonical
		}
	}
	return ""
}

func folderConfigPath(id string) string {
	return "/rest/config/folders/" + url.PathEscape(id)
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
		for _, raw := range folder.Devices {
			if folderDeviceID(raw) == canonical {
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
	data, err := client.do("GET", "/rest/config/folders", nil)
	if err != nil {
		return err
	}
	var folders []folderEntry
	if err := json.Unmarshal(data, &folders); err != nil {
		return fmt.Errorf("the Syncthing GUI returned an unexpected folder list: %w", err)
	}
	rows := folderRows(folders, canonical)
	staged := map[string]bool{}
	seenPaths := map[string]bool{}
	for _, r := range rows {
		seenPaths[r.folder.Path] = true
	}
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
				if seenPaths[path] {
					for _, r := range rows {
						if r.folder.Path == path {
							staged[r.key] = true
						}
					}
				} else {
					key := "new:" + path
					row := folderRow{
						folder:  folderEntry{Path: path},
						row:     fmt.Sprintf("%s — %s [new folder]", filepath.Base(path), path),
						key:     key,
						newPath: true,
					}
					rows = append(rows, row)
					seenPaths[path] = true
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
	unlock, err := lockPairing(client.lockPath())
	if err != nil {
		return fmt.Errorf("cannot serialize sharing writes: %w", err)
	}
	var shared []string
	var failures []string
	for _, r := range chosen {
		if err := shareStagedFolder(client, canonical, r); err != nil {
			failures = append(failures, fmt.Sprintf("%s: %v", r.row, err))
		} else {
			shared = append(shared, r.row)
		}
	}
	unlock()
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

func shareStagedFolder(client *restClient, canonical string, r folderRow) error {
	if _, err := client.do("GET", deviceConfigPath(canonical), nil); err != nil {
		return fmt.Errorf("the device is not configured in Syncthing anymore")
	}
	folderID := r.folder.ID
	if r.newPath {
		existing, err := client.do("GET", "/rest/config/folders", nil)
		if err != nil {
			return err
		}
		var folders []folderEntry
		if err := json.Unmarshal(existing, &folders); err != nil {
			return err
		}
		for _, folder := range folders {
			if folder.Path == r.folder.Path {
				folderID = folder.ID
				break
			}
		}
		if folderID == "" {
			folderID = newFolderID(folders)
			defaults, err := client.do("GET", "/rest/config/defaults/folder", nil)
			if err != nil {
				return err
			}
			var value map[string]any
			if err := json.Unmarshal(defaults, &value); err != nil {
				return err
			}
			value["id"] = folderID
			value["label"] = filepath.Base(r.folder.Path)
			value["path"] = r.folder.Path
			value["devices"] = []map[string]string{{"deviceID": canonical}}
			body, err := json.Marshal(value)
			if err != nil {
				return err
			}
			if _, err := client.do("POST", "/rest/config/folders", body); err != nil {
				return err
			}
			return verifyFolderShared(client, folderID, canonical, r.folder.Path)
		}
	}
	data, err := client.do("GET", folderConfigPath(folderID), nil)
	if err != nil {
		return err
	}
	var live folderEntry
	if err := json.Unmarshal(data, &live); err != nil {
		return err
	}
	if live.Path != r.folder.Path {
		return fmt.Errorf("the folder %s now points at %s instead of %s; refusing to share a changed item", folderID, live.Path, r.folder.Path)
	}
	for _, raw := range live.Devices {
		if folderDeviceID(raw) == canonical {
			return nil
		}
	}
	deviceRaw, err := json.Marshal(map[string]string{"deviceID": canonical})
	if err != nil {
		return err
	}
	live.Devices = append(live.Devices, deviceRaw)
	patch, err := json.Marshal(map[string]any{"devices": live.Devices})
	if err != nil {
		return err
	}
	if _, err := client.do("PATCH", folderConfigPath(folderID), patch); err != nil {
		return err
	}
	return verifyFolderShared(client, folderID, canonical, r.folder.Path)
}

func verifyFolderShared(client *restClient, folderID, canonical, path string) error {
	data, err := client.do("GET", folderConfigPath(folderID), nil)
	if err != nil {
		return err
	}
	var saved folderEntry
	if err := json.Unmarshal(data, &saved); err != nil {
		return err
	}
	if saved.Path != path {
		return fmt.Errorf("the saved folder %s no longer has the expected path", folderID)
	}
	for _, raw := range saved.Devices {
		if folderDeviceID(raw) == canonical {
			return nil
		}
	}
	return fmt.Errorf("the folder %s did not save the share with the device", folderID)
}

func newFolderID(existing []folderEntry) string {
	used := map[string]bool{}
	for _, folder := range existing {
		used[folder.ID] = true
	}
	for {
		candidate := "roosync-" + strings.ToLower(rand.Text())
		if !used[candidate] {
			return candidate
		}
	}
}
