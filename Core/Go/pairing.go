// Copyright 2026 Roo Industries
// SPDX-License-Identifier: MPL-2.0

package roosyncmobile

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"strings"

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
	return nil
}
