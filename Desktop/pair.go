package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sort"
	"strings"

	"github.com/rooindustries/roosync/core/pairing"
)

type systemStatus struct {
	MyID                    string                            `json:"myID"`
	ConnectionServiceStatus map[string]connectionServiceEntry `json:"connectionServiceStatus"`
}

type connectionServiceEntry struct {
	Error *string `json:"error"`
}

func getSystemStatus(client *restClient) (systemStatus, error) {
	var status systemStatus
	data, err := client.do("GET", "/rest/system/status", nil)
	if err != nil {
		return status, err
	}
	if err := json.Unmarshal(data, &status); err != nil {
		return status, fmt.Errorf("the Syncthing GUI returned an unexpected system status: %w", err)
	}
	return status, nil
}

func tcpListenerPort(status systemStatus, tailAddr netip.Addr) (uint16, error) {
	type candidate struct {
		port   uint16
		exact  bool
		listen string
	}
	var candidates []candidate
	for listen, entry := range status.ConnectionServiceStatus {
		if entry.Error != nil && *entry.Error != "" {
			continue
		}
		if !strings.HasPrefix(listen, "tcp://") && !strings.HasPrefix(listen, "tcp4://") && !strings.HasPrefix(listen, "tcp6://") {
			continue
		}
		hostport := listen[strings.Index(listen, "://")+3:]
		host, portText, err := net.SplitHostPort(hostport)
		if err != nil {
			continue
		}
		var port int
		if _, err := fmt.Sscanf(portText, "%d", &port); err != nil || port < 1 || port > 65535 {
			continue
		}
		addr, parseErr := netip.ParseAddr(host)
		if parseErr != nil {
			continue
		}
		exact := addr == tailAddr
		wildcard := addr.IsUnspecified() && addr.Is4() == tailAddr.Is4()
		v6Wildcard := addr.IsUnspecified() && addr.Is6() && tailAddr.Is6()
		if exact || wildcard || v6Wildcard {
			candidates = append(candidates, candidate{port: uint16(port), exact: exact, listen: listen})
		}
	}
	if len(candidates) == 0 {
		return 0, fmt.Errorf("Syncthing has no healthy TCP listener on the wildcard or %s family address; enable a TCP listener in the Syncthing connection settings first", tailAddr)
	}
	sort.Slice(candidates, func(i, j int) bool {
		if candidates[i].exact != candidates[j].exact {
			return candidates[i].exact
		}
		return candidates[i].listen < candidates[j].listen
	})
	return candidates[0].port, nil
}

func generateInvite() (pairing.Invite, error) {
	var zero pairing.Invite
	client, err := openLocalSyncthing()
	if err != nil {
		return zero, err
	}
	tailscale, err := tailscaleState()
	if err != nil {
		return zero, err
	}
	tailAddrs, err := ownTailscaleAddrs(tailscale)
	if err != nil {
		return zero, err
	}
	status, err := getSystemStatus(client)
	if err != nil {
		return zero, err
	}
	id, err := pairing.CanonicalDeviceID(status.MyID)
	if err != nil {
		return zero, fmt.Errorf("the local Syncthing device ID is not canonical: %w", err)
	}
	var lastErr error
	for _, tailAddr := range tailAddrs {
		port, err := tcpListenerPort(status, tailAddr)
		if err != nil {
			lastErr = err
			continue
		}
		return pairing.Invite{ID: id, Endpoint: netip.AddrPortFrom(tailAddr, port)}, nil
	}
	return zero, lastErr
}

type deviceConfig struct {
	DeviceID        string   `json:"deviceID"`
	Name            string   `json:"name"`
	Addresses       []string `json:"addresses"`
	AllowedNetworks []string `json:"allowedNetworks"`
}

func deviceConfigPath(id string) string {
	return "/rest/config/devices/" + strings.ReplaceAll(id, "%", "%25")
}

func refuseSelfInvite(client *restClient, invite pairing.Invite) error {
	status, err := getSystemStatus(client)
	if err != nil {
		return err
	}
	localID, err := pairing.CanonicalDeviceID(status.MyID)
	if err != nil {
		return err
	}
	if invite.ID == localID {
		return errors.New("this invite belongs to this device itself; ask the other device to accept yours instead")
	}
	return nil
}

func applyInvite(client *restClient, invite pairing.Invite) error {
	if err := refuseSelfInvite(client, invite); err != nil {
		return err
	}
	data, err := client.do("GET", "/rest/config/devices", nil)
	if err != nil {
		return err
	}
	var devices []deviceConfig
	if err := json.Unmarshal(data, &devices); err != nil {
		return fmt.Errorf("the Syncthing GUI returned an unexpected device list: %w", err)
	}
	var existing *deviceConfig
	for i := range devices {
		candidate, err := pairing.CanonicalDeviceID(devices[i].DeviceID)
		if err == nil && candidate == invite.ID {
			existing = &devices[i]
			break
		}
	}
	if existing != nil {
		if len(existing.AllowedNetworks) > 0 && !pairing.RuleAllows(existing.AllowedNetworks, invite.Endpoint.Addr()) {
			return fmt.Errorf("the existing device entry restricts allowed networks to %s, which excludes %s; adjust the device entry in Syncthing yourself if you really want this pairing", strings.Join(existing.AllowedNetworks, ", "), invite.Endpoint.Addr())
		}
		patch, err := json.Marshal(map[string]any{
			"addresses":       []string{invite.Address()},
			"allowedNetworks": []string{invite.Network()},
		})
		if err != nil {
			return err
		}
		if _, err := client.do("PATCH", deviceConfigPath(invite.ID), patch); err != nil {
			return err
		}
		return verifySavedEndpoint(client, invite)
	}
	defaults, err := client.do("GET", "/rest/config/defaults/device", nil)
	if err != nil {
		return err
	}
	var value map[string]any
	if err := json.Unmarshal(defaults, &value); err != nil {
		return fmt.Errorf("the Syncthing GUI returned unexpected device defaults: %w", err)
	}
	value["deviceID"] = invite.ID
	value["name"] = ""
	value["addresses"] = []string{invite.Address()}
	value["allowedNetworks"] = []string{invite.Network()}
	value["autoAcceptFolders"] = false
	value["introducer"] = false
	body, err := json.Marshal(value)
	if err != nil {
		return err
	}
	if _, err := client.do("POST", "/rest/config/devices", body); err != nil {
		return err
	}
	return verifySavedEndpoint(client, invite)
}

func verifySavedEndpoint(client *restClient, invite pairing.Invite) error {
	data, err := client.do("GET", deviceConfigPath(invite.ID), nil)
	if err != nil {
		return err
	}
	var saved deviceConfig
	if err := json.Unmarshal(data, &saved); err != nil {
		return fmt.Errorf("the Syncthing GUI returned an unexpected device entry: %w", err)
	}
	if len(saved.Addresses) != 1 || saved.Addresses[0] != invite.Address() {
		return fmt.Errorf("the saved device entry does not pin exactly the invited endpoint %s", invite.Address())
	}
	if len(saved.AllowedNetworks) != 1 || saved.AllowedNetworks[0] != invite.Network() {
		return fmt.Errorf("the saved device entry does not carry exactly the invited network restriction %s", invite.Network())
	}
	return nil
}
