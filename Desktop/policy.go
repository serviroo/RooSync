package main

import (
	"encoding/json"
	"fmt"
	"net/url"
	"time"

	"github.com/rooindustries/roosync/core/pairing"
)

func folderConfigPath(id string) string {
	return "/rest/config/folders/" + url.PathEscape(id)
}

type folderConfigEntry struct {
	ID     string `json:"id"`
	Paused bool   `json:"paused"`
}

func applyPowerPolicy(client *restClient, now time.Time) error {
	settings, err := loadSettings()
	if err != nil {
		return err
	}
	data, err := client.do("GET", "/rest/config/folders", nil)
	if err != nil {
		return err
	}
	var folders []folderConfigEntry
	if err := json.Unmarshal(data, &folders); err != nil {
		return fmt.Errorf("the Syncthing GUI returned an unexpected folder list: %w", err)
	}
	restricted := isPolicyRestricted(settings, now)
	policyPaused := map[string]bool{}
	for _, id := range settings.PolicyPausedFolders {
		policyPaused[id] = true
	}
	changed := false
	if restricted {
		for _, folder := range folders {
			if folder.Paused || policyPaused[folder.ID] {
				continue
			}
			body, err := json.Marshal(map[string]bool{"paused": true})
			if err != nil {
				return err
			}
			if _, err := client.do("PATCH", folderConfigPath(folder.ID), body); err != nil {
				return err
			}
			policyPaused[folder.ID] = true
			changed = true
		}
	} else {
		existing := map[string]bool{}
		for _, folder := range folders {
			existing[folder.ID] = true
		}
		for _, folder := range folders {
			if !policyPaused[folder.ID] || !folder.Paused {
				continue
			}
			body, err := json.Marshal(map[string]bool{"paused": false})
			if err != nil {
				return err
			}
			if _, err := client.do("PATCH", folderConfigPath(folder.ID), body); err != nil {
				return err
			}
			delete(policyPaused, folder.ID)
			changed = true
		}
		for id := range policyPaused {
			if !existing[id] {
				delete(policyPaused, id)
				changed = true
			}
		}
	}
	if !changed {
		current := map[string]bool{}
		for _, folder := range folders {
			current[folder.ID] = true
		}
		dropped := false
		for id := range policyPaused {
			if !current[id] {
				delete(policyPaused, id)
				dropped = true
			}
		}
		if !dropped {
			return nil
		}
	}
	_, err = mutateSettings(func(settings *persistedSettings) {
		settings.PolicyPausedFolders = nil
		for id := range policyPaused {
			settings.PolicyPausedFolders = append(settings.PolicyPausedFolders, id)
		}
	})
	return err
}

type optionsConfig struct {
	LocalAnnounceEnabled   bool `json:"localAnnounceEnabled"`
	GlobalAnnounceEnabled  bool `json:"globalAnnounceEnabled"`
	RelaysEnabled          bool `json:"relaysEnabled"`
	NATEnabled             bool `json:"natEnabled"`
	MaxSendKbps            int  `json:"maxSendKbps"`
	MaxRecvKbps            int  `json:"maxRecvKbps"`
}

func fetchOptions(client *restClient) (optionsConfig, error) {
	var options optionsConfig
	data, err := client.do("GET", "/rest/config/options", nil)
	if err != nil {
		return options, err
	}
	if err := json.Unmarshal(data, &options); err != nil {
		return options, fmt.Errorf("the Syncthing GUI returned unexpected options: %w", err)
	}
	return options, nil
}

func patchOptions(client *restClient, patch map[string]any) error {
	body, err := json.Marshal(patch)
	if err != nil {
		return err
	}
	_, err = client.do("PATCH", "/rest/config/options", body)
	return err
}

type deviceNetworksEntry struct {
	DeviceID        string   `json:"deviceID"`
	AllowedNetworks []string `json:"allowedNetworks"`
}

func applyLANRestrictionCore(client *restClient, enabled bool) error {
	data, err := client.do("GET", "/rest/config/devices", nil)
	if err != nil {
		return err
	}
	var devices []deviceNetworksEntry
	if err := json.Unmarshal(data, &devices); err != nil {
		return err
	}
	settings, err := mutateSettings(func(settings *persistedSettings) {
		settings.LANOnly = enabled
	})
	if err != nil {
		return err
	}
	originals := settings.OriginalNetworks
	deviceIDs := map[string]bool{}
	for _, device := range devices {
		canonical := canonicalOf(device.DeviceID)
		if canonical == "" {
			continue
		}
		deviceIDs[canonical] = true
		if enabled {
			if _, saved := originals[canonical]; !saved {
				originals[canonical] = device.AllowedNetworks
			}
			intended := originals[canonical]
			restricted, err := pairing.IntersectForLANOnly(intended)
			if err != nil {
				return err
			}
			if !sameNetworks(device.AllowedNetworks, restricted) {
				body, err := json.Marshal(map[string][]string{"allowedNetworks": restricted})
				if err != nil {
					return err
				}
				if _, err := client.do("PATCH", deviceConfigPath(canonical), body); err != nil {
					return err
				}
			}
		} else if previous, saved := originals[canonical]; saved {
			if !sameNetworks(device.AllowedNetworks, previous) {
				body, err := json.Marshal(map[string][]string{"allowedNetworks": previous})
				if err != nil {
					return err
				}
				if _, err := client.do("PATCH", deviceConfigPath(canonical), body); err != nil {
					return err
				}
			}
			delete(originals, canonical)
		}
	}
	for key := range originals {
		if !deviceIDs[key] && !enabled {
			delete(originals, key)
		}
	}
	_, err = mutateSettings(func(settings *persistedSettings) {
		settings.OriginalNetworks = originals
	})
	if err != nil {
		return err
	}
	if enabled {
		return patchOptions(client, map[string]any{
			"globalAnnounceEnabled": false,
			"relaysEnabled":         false,
			"natEnabled":            false,
		})
	}
	return patchOptions(client, map[string]any{
		"globalAnnounceEnabled": true,
		"relaysEnabled":         true,
		"natEnabled":            true,
	})
}

func sameNetworks(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func restrictNewDevices(client *restClient) error {
	settings, err := loadSettings()
	if err != nil || !settings.LANOnly {
		return err
	}
	data, err := client.do("GET", "/rest/config/devices", nil)
	if err != nil {
		return err
	}
	var devices []deviceNetworksEntry
	if err := json.Unmarshal(data, &devices); err != nil {
		return err
	}
	changed := false
	for _, device := range devices {
		canonical := canonicalOf(device.DeviceID)
		if canonical == "" {
			continue
		}
		if _, saved := settings.OriginalNetworks[canonical]; saved {
			continue
		}
		restricted, err := pairing.IntersectForLANOnly(device.AllowedNetworks)
		if err != nil {
			return err
		}
		if sameNetworks(device.AllowedNetworks, restricted) {
			continue
		}
		if _, err := mutateSettings(func(settings *persistedSettings) {
			if _, saved := settings.OriginalNetworks[canonical]; !saved {
				settings.OriginalNetworks[canonical] = device.AllowedNetworks
			}
		}); err != nil {
			return err
		}
		body, err := json.Marshal(map[string][]string{"allowedNetworks": restricted})
		if err != nil {
			return err
		}
		if _, err := client.do("PATCH", deviceConfigPath(canonical), body); err != nil {
			return err
		}
		changed = true
	}
	_ = changed
	return nil
}
