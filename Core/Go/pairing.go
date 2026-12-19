// Copyright 2026 Roo Industries
// SPDX-License-Identifier: LicenseRef-MITNC-1.0

package roosyncmobile

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"time"

	"slices"

	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/protocol"
	roospairing "github.com/syncthing/syncthing/lib/roospairing"
)

func ValidPairingNodeAddr(addr string) bool {
	parsed, err := netip.ParseAddr(addr)
	if err != nil {
		return false
	}
	return roospairing.ValidNodeAddr(parsed)
}

func IntersectNetworksForLANOnly(rulesCSV string) (string, error) {
	var rules []string
	for _, rule := range strings.Split(rulesCSV, "\n") {
		rule = strings.TrimSpace(rule)
		if rule != "" {
			rules = append(rules, rule)
		}
	}
	out, err := roospairing.IntersectForLANOnly(rules)
	if err != nil {
		return "", err
	}
	return strings.Join(out, "\n"), nil
}

func PairingRuleAllows(rulesCSV string, host string) (bool, error) {
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return false, fmt.Errorf("the host %q is not a numeric address: %w", host, err)
	}
	var rules []string
	for _, rule := range strings.Split(rulesCSV, "\n") {
		rule = strings.TrimSpace(rule)
		if rule != "" {
			rules = append(rules, rule)
		}
	}
	return roospairing.RuleAllows(rules, addr), nil
}

func ParsePairingInvite(raw string) (string, error) {
	invite, err := roospairing.Parse(raw)
	if err != nil {
		return "", err
	}
	canonical, err := ValidatePairingDeviceID(invite.ID)
	if err != nil {
		return "", err
	}
	invite.ID = canonical
	out, err := json.Marshal(map[string]string{
		"id":          invite.ID,
		"endpoint":    invite.Endpoint.String(),
		"address":     invite.Address(),
		"network":     invite.Network(),
		"fingerprint": invite.Fingerprint(),
		"url":         invite.URL(),
	})
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func ValidatePairingDeviceID(id string) (string, error) {
	deviceID, err := protocol.DeviceIDFromString(id)
	if err != nil {
		return "", fmt.Errorf("the device ID checksum is invalid: %w", err)
	}
	canonical := deviceID.String()
	if canonical != id {
		return "", fmt.Errorf("the device ID is not in canonical form")
	}
	return canonical, nil
}

func NormalizeDeviceID(id string) (string, error) {
	deviceID, err := protocol.DeviceIDFromString(id)
	if err != nil {
		return "", fmt.Errorf("the device ID is invalid: %w", err)
	}
	if deviceID == (protocol.DeviceID{}) {
		return "", fmt.Errorf("the device ID is invalid: zero value")
	}
	return deviceID.String(), nil
}

func LocalDeviceID() (string, error) {
	mu.Lock()
	active := current
	mu.Unlock()
	if active == nil {
		return "", fmt.Errorf("Syncthing is not running")
	}
	return protocol.NewDeviceID(active.cert.Certificate[0]).String(), nil
}

func PairingBoundEndpoint(hostsCSV string, statusJSON string) (string, error) {
	var hosts []netip.Addr
	for _, host := range strings.Split(hostsCSV, ",") {
		host = strings.TrimSpace(host)
		if host == "" {
			continue
		}
		addr, err := netip.ParseAddr(host)
		if err != nil {
			return "", fmt.Errorf("the host %q is not a numeric address: %w", host, err)
		}
		hosts = append(hosts, addr)
	}
	var status struct {
		ConnectionServiceStatus map[string]roospairing.ListenerStatus `json:"connectionServiceStatus"`
	}
	if err := json.Unmarshal([]byte(statusJSON), &status); err != nil {
		return "", fmt.Errorf("the system status is not valid JSON: %w", err)
	}
	endpoint, err := roospairing.BoundEndpoint(hosts, status.ConnectionServiceStatus)
	if err != nil {
		return "", err
	}
	return endpoint.String(), nil
}

func PairingApplyDevice(rawInvite string, lanOnly bool, originalRulesJSON string) error {
	mu.Lock()
	active := current
	mu.Unlock()
	if active == nil {
		return fmt.Errorf("Syncthing is not running")
	}
	invite, err := roospairing.Parse(rawInvite)
	if err != nil {
		return err
	}
	peer, err := protocol.DeviceIDFromString(invite.ID)
	if err != nil {
		return fmt.Errorf("the device ID is invalid: %w", err)
	}
	local := protocol.NewDeviceID(active.cert.Certificate[0])
	if peer == local {
		return fmt.Errorf("this invite belongs to this device itself")
	}
	invite.ID = peer.String()
	var originalRules []string
	hasOriginal := false
	if originalRulesJSON != "" && originalRulesJSON != "null" {
		if err := json.Unmarshal([]byte(originalRulesJSON), &originalRules); err != nil {
			return fmt.Errorf("the saved original network rules are not valid JSON: %w", err)
		}
		hasOriginal = true
	}
	var applyErr error
	waiter, err := active.cfg.Modify(func(c *config.Configuration) {
		// Validate on a copy; c is only mutated once every check has passed.
		index := -1
		for i := range c.Devices {
			if c.Devices[i].DeviceID == peer {
				index = i
				break
			}
		}
		var dev config.DeviceConfiguration
		if index < 0 {
			dev = c.Defaults.Device.Copy()
		} else {
			dev = c.Devices[index].Copy()
		}
		policy := dev.AllowedNetworks
		if index >= 0 && lanOnly && hasOriginal {
			// Under LAN-only the stored rules are the restricted form of the
			// user-authorized originals; validate against the originals only
			// when the restriction still matches exactly.
			expected, e := roospairing.IntersectForLANOnly(originalRules)
			if e != nil || !slices.Equal(expected, policy) {
				applyErr = fmt.Errorf("device network policy changed")
				return
			}
			policy = originalRules
		}
		if !roospairing.RuleAllows(policy, invite.Endpoint.Addr()) {
			applyErr = fmt.Errorf("device network policy excludes %s", invite.Endpoint.Addr())
			return
		}
		effective := []string{invite.Network()}
		if lanOnly {
			var e error
			effective, e = roospairing.IntersectForLANOnly(effective)
			if e != nil {
				applyErr = e
				return
			}
		}
		dev.DeviceID = peer
		dev.Addresses = []string{invite.Address()}
		dev.AllowedNetworks = effective
		if index < 0 {
			dev.Name = ""
			dev.Introducer = false
			dev.AutoAcceptFolders = false
			c.Devices = append(c.Devices, dev)
		} else {
			c.Devices[index] = dev
		}
	})
	if err != nil {
		return err
	}
	waiter.Wait()
	if applyErr != nil {
		return applyErr
	}
	return active.cfg.Save()
}

func PairingRequestHost(source string) string {
	host := strings.TrimPrefix(source, "tcp://")
	host = strings.TrimPrefix(host, "quic://")
	var addr netip.Addr
	if ap, err := netip.ParseAddrPort(host); err == nil {
		addr = ap.Addr()
	} else if parsed, err := netip.ParseAddr(host); err == nil {
		addr = parsed
	} else {
		return ""
	}
	addr = addr.Unmap()
	if !roospairing.ValidNodeAddr(addr) {
		return ""
	}
	return addr.String()
}

func PairingResolvePending(id, source string, port int) (string, error) {
	if port < 1 || port > 65535 {
		return "", fmt.Errorf("the port %d is outside 1-65535", port)
	}
	peer, err := protocol.DeviceIDFromString(id)
	if err != nil {
		return "", fmt.Errorf("the device ID is invalid: %w", err)
	}
	mu.Lock()
	active := current
	mu.Unlock()
	if active == nil {
		return "", fmt.Errorf("Syncthing is not running")
	}
	if local := protocol.NewDeviceID(active.cert.Certificate[0]); peer == local {
		return "", fmt.Errorf("the pending request is this device itself")
	}
	host := PairingRequestHost(source)
	if host == "" {
		return "", fmt.Errorf("the request source %q is not a numeric tailnet address", source)
	}
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return "", err
	}
	endpoint := netip.AddrPortFrom(addr, uint16(port))
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	conn, err := (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, "tcp", endpoint.String())
	if err != nil {
		return "", fmt.Errorf("no Syncthing listener answered at %s: %w", endpoint, err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(8 * time.Second))
	tlsConn := tls.Client(conn, &tls.Config{
		InsecureSkipVerify: true,
		NextProtos:         []string{"bep/1.0"},
		MinVersion:         tls.VersionTLS13,
	})
	if err := tlsConn.HandshakeContext(ctx); err != nil {
		return "", fmt.Errorf("the listener at %s did not complete the Syncthing TLS handshake: %w", endpoint, err)
	}
	state := tlsConn.ConnectionState()
	if state.NegotiatedProtocol != "bep/1.0" {
		return "", fmt.Errorf("the listener at %s is not a Syncthing BEP endpoint", endpoint)
	}
	if len(state.PeerCertificates) != 1 {
		return "", fmt.Errorf("the listener at %s presented %d certificates instead of one", endpoint, len(state.PeerCertificates))
	}
	if protocol.NewDeviceID(state.PeerCertificates[0].Raw) != peer {
		return "", fmt.Errorf("the listener at %s is a different device than the pending request", endpoint)
	}
	invite := roospairing.Invite{ID: peer.String(), Endpoint: endpoint}
	return invite.URL(), nil
}

func ShareFolderWithPeer(folderID, deviceID string, shared bool, expectedPath string, password string) error {
	mu.Lock()
	active := current
	mu.Unlock()
	if active == nil {
		return fmt.Errorf("Syncthing is not running")
	}
	peer, err := protocol.DeviceIDFromString(deviceID)
	if err != nil {
		return fmt.Errorf("the device ID is invalid: %w", err)
	}
	local := protocol.NewDeviceID(active.cert.Certificate[0])
	if peer == local {
		return fmt.Errorf("the local device cannot be a share target")
	}
	found := false
	pathMismatch := false
	peerConfigured := false
	peerUntrusted := false
	needsPassword := false
	staleEncryption := false
	mutated := false
	waiter, err := active.cfg.Modify(func(c *config.Configuration) {
		if shared {
			for i := range c.Devices {
				if c.Devices[i].DeviceID == peer {
					peerConfigured = true
					peerUntrusted = c.Devices[i].Untrusted
					break
				}
			}
			if !peerConfigured {
				return
			}
		}
		for i := range c.Folders {
			if c.Folders[i].ID != folderID {
				continue
			}
			if shared && expectedPath != "" && c.Folders[i].Path != expectedPath {
				pathMismatch = true
				return
			}
			found = true
			devices := c.Folders[i].Devices
			index := -1
			for j := range devices {
				if devices[j].DeviceID == peer {
					index = j
					break
				}
			}
			if shared && index < 0 {
				if peerUntrusted && c.Folders[i].Type != config.FolderTypeReceiveEncrypted {
					if password == "" {
						needsPassword = true
						return
					}
					devices = append(devices, config.FolderDeviceConfiguration{DeviceID: peer, EncryptionPassword: password})
				} else if password != "" {
					staleEncryption = true
					return
				} else {
					devices = append(devices, config.FolderDeviceConfiguration{DeviceID: peer})
				}
				mutated = true
			}
			if !shared && index >= 0 {
				devices = append(devices[:index], devices[index+1:]...)
				mutated = true
			}
			if mutated {
				c.Folders[i].Devices = devices
			}
			return
		}
	})
	if err != nil {
		return err
	}
	waiter.Wait()
	if shared && !peerConfigured {
		return fmt.Errorf("the device %s is not configured anymore", deviceID)
	}
	if pathMismatch {
		return fmt.Errorf("the folder %q no longer has the expected path; refusing to share a changed item", folderID)
	}
	if needsPassword {
		return fmt.Errorf("the device %s is untrusted, so the folder %q can only be shared encrypted with a password", deviceID, folderID)
	}
	if staleEncryption {
		return fmt.Errorf("the share of %q no longer needs encryption; refusing to fall back to plaintext, review the device and try again", folderID)
	}
	if !found {
		return fmt.Errorf("no folder with ID %q is configured", folderID)
	}
	if !mutated {
		return nil
	}
	return active.cfg.Save()
}

func ShareFoldersBatch(deviceID, requestsJSON string) (string, error) {
	mu.Lock()
	active := current
	mu.Unlock()
	if active == nil {
		return "", fmt.Errorf("Syncthing is not running")
	}
	peer, err := protocol.DeviceIDFromString(deviceID)
	if err != nil {
		return "", fmt.Errorf("the device ID is invalid: %w", err)
	}
	local := protocol.NewDeviceID(active.cert.Certificate[0])
	if peer == local {
		return "", fmt.Errorf("the local device cannot be a share target")
	}
	type shareRequest struct {
		FolderID     string `json:"folderID"`
		ExpectedPath string `json:"expectedPath"`
		Password     string `json:"password"`
	}
	var requests []shareRequest
	if err := json.Unmarshal([]byte(requestsJSON), &requests); err != nil {
		return "", fmt.Errorf("the batch share request is not valid JSON: %w", err)
	}
	type shareResult struct {
		FolderID string `json:"folderID"`
		OK       bool   `json:"ok"`
		Error    string `json:"error"`
	}
	results := make([]shareResult, len(requests))
	for i, req := range requests {
		results[i].FolderID = req.FolderID
	}
	mutated := false
	peerConfigured := true
	waiter, err := active.cfg.Modify(func(c *config.Configuration) {
		peerConfigured = false
		peerUntrusted := false
		for i := range c.Devices {
			if c.Devices[i].DeviceID == peer {
				peerConfigured = true
				peerUntrusted = c.Devices[i].Untrusted
				break
			}
		}
		if !peerConfigured {
			return
		}
		for r, req := range requests {
			folderIndex := -1
			for i := range c.Folders {
				if c.Folders[i].ID == req.FolderID {
					folderIndex = i
					break
				}
			}
			if folderIndex < 0 {
				results[r].Error = fmt.Sprintf("no folder with ID %q is configured", req.FolderID)
				continue
			}
			folder := c.Folders[folderIndex]
			if req.ExpectedPath != "" && folder.Path != req.ExpectedPath {
				results[r].Error = fmt.Sprintf("the folder %q no longer has the expected path; refusing to share a changed item", req.FolderID)
				continue
			}
			index := -1
			for j := range folder.Devices {
				if folder.Devices[j].DeviceID == peer {
					index = j
					break
				}
			}
			if index >= 0 {
				results[r].OK = true
				continue
			}
			var entry config.FolderDeviceConfiguration
			if peerUntrusted && folder.Type != config.FolderTypeReceiveEncrypted {
				if req.Password == "" {
					results[r].Error = fmt.Sprintf("the device %s is untrusted, so the folder %q can only be shared encrypted with a password", deviceID, req.FolderID)
					continue
				}
				entry = config.FolderDeviceConfiguration{DeviceID: peer, EncryptionPassword: req.Password}
			} else if req.Password != "" {
				results[r].Error = fmt.Sprintf("the share of %q no longer needs encryption; refusing to fall back to plaintext, review the device and try again", req.FolderID)
				continue
			} else {
				entry = config.FolderDeviceConfiguration{DeviceID: peer}
			}
			c.Folders[folderIndex].Devices = append(folder.Devices, entry)
			mutated = true
			results[r].OK = true
		}
	})
	if err != nil {
		return "", err
	}
	waiter.Wait()
	if !peerConfigured {
		for r := range results {
			results[r].Error = fmt.Sprintf("the device %s is not configured anymore", deviceID)
		}
	} else if mutated {
		if err := active.cfg.Save(); err != nil {
			return "", err
		}
	}
	out, err := json.Marshal(results)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func CreateFolderForPeer(folderID, label, path, deviceID, password string) error {
	mu.Lock()
	active := current
	mu.Unlock()
	if active == nil {
		return fmt.Errorf("Syncthing is not running")
	}
	peer, err := protocol.DeviceIDFromString(deviceID)
	if err != nil {
		return fmt.Errorf("the device ID is invalid: %w", err)
	}
	local := protocol.NewDeviceID(active.cert.Certificate[0])
	if peer == local {
		return fmt.Errorf("the local device cannot be a share target")
	}
	peerMissing := false
	conflict := false
	needsPassword := false
	staleEncryption := false
	waiter, err := active.cfg.Modify(func(c *config.Configuration) {
		peerConfigured := false
		peerUntrusted := false
		for i := range c.Devices {
			if c.Devices[i].DeviceID == peer {
				peerConfigured = true
				peerUntrusted = c.Devices[i].Untrusted
				break
			}
		}
		if !peerConfigured {
			peerMissing = true
			return
		}
		for i := range c.Folders {
			if c.Folders[i].ID == folderID || c.Folders[i].Path == path {
				conflict = true
				return
			}
		}
		folder := c.Defaults.Folder.Copy()
		folder.ID = folderID
		folder.Label = label
		folder.Path = path
		var entry config.FolderDeviceConfiguration
		if peerUntrusted && folder.Type != config.FolderTypeReceiveEncrypted {
			if password == "" {
				needsPassword = true
				return
			}
			entry = config.FolderDeviceConfiguration{DeviceID: peer, EncryptionPassword: password}
		} else if password != "" {
			staleEncryption = true
			return
		} else {
			entry = config.FolderDeviceConfiguration{DeviceID: peer}
		}
		folder.Devices = []config.FolderDeviceConfiguration{entry}
		c.SetFolder(folder)
	})
	if err != nil {
		return err
	}
	waiter.Wait()
	if peerMissing {
		return fmt.Errorf("the device %s is not configured anymore", deviceID)
	}
	if conflict {
		return fmt.Errorf("a folder with this ID or path is already configured")
	}
	if needsPassword {
		return fmt.Errorf("the device %s is untrusted, so this folder can only be shared encrypted with a password", deviceID)
	}
	if staleEncryption {
		return fmt.Errorf("this share no longer needs encryption; refusing to fall back to plaintext, review the device and try again")
	}
	return active.cfg.Save()
}
