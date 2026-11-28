// Copyright 2026 Roo Industries
// SPDX-License-Identifier: MPL-2.0

package roosyncmobile

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"strings"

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

func ShareFolderWithPeer(folderID, deviceID string, shared bool) error {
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
	waiter, err := active.cfg.Modify(func(c *config.Configuration) {
		for i := range c.Folders {
			if c.Folders[i].ID != folderID {
				continue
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
				devices = append(devices, config.FolderDeviceConfiguration{DeviceID: peer})
			}
			if !shared && index >= 0 {
				devices = append(devices[:index], devices[index+1:]...)
			}
			c.Folders[i].Devices = devices
			return
		}
	})
	if err != nil {
		return err
	}
	waiter.Wait()
	if !found {
		return fmt.Errorf("no folder with ID %q is configured", folderID)
	}
	return active.cfg.Save()
}
