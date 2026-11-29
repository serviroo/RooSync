package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/rooindustries/roosync/core/pairing"
)

type systemStatus struct {
	MyID                    string                            `json:"myID"`
	ConnectionServiceStatus map[string]connectionServiceEntry `json:"connectionServiceStatus"`
}

type connectionServiceEntry = pairing.ListenerStatus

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
	endpoint, err := pairing.BoundEndpoint(tailAddrs, status.ConnectionServiceStatus)
	if err != nil {
		return zero, err
	}
	return pairing.Invite{ID: id, Endpoint: endpoint}, nil
}

type deviceConfig struct {
	DeviceID        string   `json:"deviceID"`
	Name            string   `json:"name"`
	Addresses       []string `json:"addresses"`
	AllowedNetworks []string `json:"allowedNetworks"`
	Untrusted       bool     `json:"untrusted"`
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

func applyInvite(client *restClient, invite pairing.Invite, allowIntroducer, allowAutoAccept bool) error {
	if err := refuseSelfInvite(client, invite); err != nil {
		return err
	}
	body, err := json.Marshal(map[string]any{
		"invite":          invite.URL(),
		"allowIntroducer": allowIntroducer,
		"allowAutoAccept": allowAutoAccept,
	})
	if err != nil {
		return err
	}
	if _, err := client.do("POST", "/rest/roosync/v1/device", body); err != nil {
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
