package main

import (
	"encoding/json"
	"fmt"
	"net/url"
	"sort"
	"strings"
	"time"
)

type connectionInfo struct {
	Connected bool `json:"connected"`
}

func fetchConnections(client *restClient) map[string]bool {
	out := map[string]bool{}
	data, err := client.do("GET", "/rest/system/connections", nil)
	if err != nil {
		return out
	}
	var parsed struct {
		Connections map[string]connectionInfo `json:"connections"`
	}
	if err := json.Unmarshal(data, &parsed); err != nil {
		return out
	}
	for id, info := range parsed.Connections {
		if canonical := canonicalOf(id); canonical != "" {
			out[canonical] = info.Connected
		}
	}
	return out
}

func parseSyncthingTime(raw string) (time.Time, bool) {
	if raw == "" {
		return time.Time{}, false
	}
	parsed, err := time.Parse(time.RFC3339Nano, raw)
	if err != nil {
		return time.Time{}, false
	}
	if parsed.Unix() <= 0 {
		return time.Time{}, false
	}
	return parsed, true
}

func fetchLastSeen(client *restClient) map[string]time.Time {
	out := map[string]time.Time{}
	data, err := client.do("GET", "/rest/stats/device", nil)
	if err != nil {
		return out
	}
	var parsed map[string]struct {
		LastSeen string `json:"lastSeen"`
	}
	if err := json.Unmarshal(data, &parsed); err != nil {
		return out
	}
	for id, entry := range parsed {
		seen, ok := parseSyncthingTime(entry.LastSeen)
		if !ok {
			continue
		}
		if canonical := canonicalOf(id); canonical != "" {
			out[canonical] = seen
		}
	}
	return out
}

func relativePast(now, then time.Time) string {
	seconds := int(now.Sub(then).Seconds())
	if seconds < 45 {
		return "just now"
	}
	minutes := seconds / 60
	if minutes < 1 {
		minutes = 1
	}
	if minutes < 60 {
		if minutes == 1 {
			return "1 minute ago"
		}
		return fmt.Sprintf("%d minutes ago", minutes)
	}
	hours := minutes / 60
	if hours < 24 {
		if hours == 1 {
			return "1 hour ago"
		}
		return fmt.Sprintf("%d hours ago", hours)
	}
	days := hours / 24
	if days == 1 {
		return "1 day ago"
	}
	return fmt.Sprintf("%d days ago", days)
}

func devicePresence(deviceID string, connected map[string]bool, lastSeen map[string]time.Time, now time.Time) string {
	if connected[deviceID] {
		return "Connected"
	}
	if seen, ok := lastSeen[deviceID]; ok {
		return "Last seen " + relativePast(now, seen)
	}
	return "Never connected"
}

type folderStatus struct {
	State         string `json:"state"`
	NeedFiles     int    `json:"needFiles"`
	NeedBytes     int64  `json:"needBytes"`
	PullErrors    int    `json:"pullErrors"`
	StateChanged  string `json:"stateChanged"`
}

func fetchFolderStatus(client *restClient, folderID string) (folderStatus, error) {
	var status folderStatus
	data, err := client.do("GET", "/rest/db/status?folder="+url.QueryEscape(folderID), nil)
	if err != nil {
		return status, err
	}
	if err := json.Unmarshal(data, &status); err != nil {
		return status, fmt.Errorf("the Syncthing GUI returned an unexpected folder status: %w", err)
	}
	return status, nil
}

func (s folderStatus) syncing() bool {
	switch s.State {
	case "syncing", "scanning", "sync-waiting", "cleaning":
		return true
	}
	return false
}

func (s folderStatus) summary() string {
	if s.PullErrors > 0 || s.State == "error" {
		return "Error"
	}
	if s.State == "stopped" || s.State == "unavailable" {
		return "Stopped"
	}
	if s.State == "paused" {
		return "Paused"
	}
	if s.NeedBytes > 0 || s.syncing() {
		return "Syncing"
	}
	if s.State == "idle" {
		return "Up to date"
	}
	if s.State == "" {
		return "Unknown"
	}
	return strings.ToUpper(s.State[:1]) + s.State[1:]
}

func folderDetail(paused bool, folder folderEntry, status folderStatus, devices []deviceConfig, connected map[string]bool, pauseReason string, now time.Time) string {
	if status.syncing() {
		if status.State == "scanning" {
			return "Checking for changes"
		}
		if status.NeedFiles > 0 {
			if status.NeedFiles == 1 {
				return "1 file left"
			}
			return fmt.Sprintf("%d files left", status.NeedFiles)
		}
	}
	if status.PullErrors > 0 {
		if status.PullErrors == 1 {
			return "Couldn't sync 1 file"
		}
		return fmt.Sprintf("Couldn't sync %d files", status.PullErrors)
	}
	if paused && pauseReason != "" {
		return pauseReason
	}
	if status.State == "idle" {
		nameByID := map[string]deviceConfig{}
		for _, device := range devices {
			if canonical := canonicalOf(device.DeviceID); canonical != "" {
				nameByID[canonical] = device
			}
		}
		var shared []string
		for _, entry := range folder.Devices {
			canonical := canonicalOf(entry.DeviceID)
			if canonical == "" {
				continue
			}
			if _, remote := nameByID[canonical]; remote {
				shared = append(shared, canonical)
			}
		}
		anyConnected := false
		for _, id := range shared {
			if connected[id] {
				anyConnected = true
			}
		}
		if len(shared) > 0 && !anyConnected {
			if len(shared) == 1 {
				device := nameByID[shared[0]]
				name := device.Name
				if name == "" {
					name = shared[0]
				}
				return fmt.Sprintf("Waiting for %s to come online", name)
			}
			return fmt.Sprintf("Waiting for %d devices to come online", len(shared))
		}
		if changed, ok := parseSyncthingTime(status.StateChanged); ok {
			if now.Sub(changed) < time.Minute {
				return "Synced just now"
			}
			return "Synced " + relativePast(now, changed)
		}
	}
	return ""
}

type configFolder struct {
	ID      string              `json:"id"`
	Label   string              `json:"label"`
	Paused  bool                `json:"paused"`
	Devices []folderDeviceEntry `json:"devices"`
}

func guiFolderStatus(client *restClient) error {
	data, err := client.do("GET", "/rest/config/folders", nil)
	if err != nil {
		return err
	}
	var configFolders []configFolder
	if err := json.Unmarshal(data, &configFolders); err != nil {
		return fmt.Errorf("the Syncthing GUI returned an unexpected folder list: %w", err)
	}
	deviceData, err := client.do("GET", "/rest/config/devices", nil)
	if err != nil {
		return err
	}
	var devices []deviceConfig
	if err := json.Unmarshal(deviceData, &devices); err != nil {
		return err
	}
	statusData, err := client.do("GET", "/rest/system/status", nil)
	if err != nil {
		return err
	}
	var sysStatus systemStatus
	if err := json.Unmarshal(statusData, &sysStatus); err != nil {
		return err
	}
	localID, _ := canonicalOf2(sysStatus.MyID)
	connected := fetchConnections(client)
	now := time.Now()
	var rows []string
	sort.Slice(configFolders, func(i, j int) bool { return configFolders[i].ID < configFolders[j].ID })
	for _, folder := range configFolders {
		label := folder.Label
		if label == "" {
			label = folder.ID
		}
		status, statusErr := fetchFolderStatus(client, folder.ID)
		if statusErr != nil {
			rows = append(rows, label+": status unavailable")
			continue
		}
		entry := folderEntry{ID: folder.ID, Label: folder.Label, Devices: folder.Devices}
		if folder.Paused {
			entry.Type = "paused-marker"
		}
		primary := status.summary()
		if folder.Paused && primary != "Paused" {
			primary = "Paused"
		}
		detail := folderDetail(folder.Paused, entry, status, withoutSelf(devices, localID), connected, "", now)
		row := label + ": " + primary
		if detail != "" {
			row += " · " + detail
		}
		rows = append(rows, row)
	}
	if len(rows) == 0 {
		rows = append(rows, "No folders yet")
	}
	for {
		_, err := listDialog(
			"Folder status on this device. Close to go back.",
			rows,
			"Folder status",
		)
		if err != nil {
			return nil
		}
	}
}

func withoutSelf(devices []deviceConfig, localID string) []deviceConfig {
	var out []deviceConfig
	for _, device := range devices {
		if canonicalOf(device.DeviceID) != localID {
			out = append(out, device)
		}
	}
	return out
}

func canonicalOf2(raw string) (string, bool) {
	canonical := canonicalOf(raw)
	return canonical, canonical != ""
}

func renameDeviceGUI(client *restClient) error {
	data, err := client.do("GET", "/rest/config/devices", nil)
	if err != nil {
		return err
	}
	var devices []deviceConfig
	if err := json.Unmarshal(data, &devices); err != nil {
		return err
	}
	status, err := getSystemStatus(client)
	if err != nil {
		return err
	}
	localID := canonicalOf(status.MyID)
	var rows []string
	byRow := map[string]deviceConfig{}
	for _, device := range devices {
		canonical := canonicalOf(device.DeviceID)
		if canonical == "" || canonical == localID {
			continue
		}
		name := device.Name
		if name == "" {
			name = canonical
		}
		rows = append(rows, name)
		byRow[name] = device
	}
	if len(rows) == 0 {
		return fmt.Errorf("no other devices are paired yet")
	}
	sort.Strings(rows)
	selection, err := listDialogSingle("Which device do you want to rename?", rows, "Rename a device")
	if err != nil {
		return nil
	}
	device := byRow[selection]
	canonical := canonicalOf(device.DeviceID)
	for {
		name, entryErr := entryDialog(
			"Name for this device:",
			"Rename "+device.Name,
			device.Name,
		)
		if entryErr != nil {
			return nil
		}
		trimmed := strings.TrimSpace(name)
		if trimmed == "" || trimmed == device.Name {
			continue
		}
		body, err := json.Marshal(map[string]string{"name": trimmed})
		if err != nil {
			return err
		}
		if _, err := client.do("PATCH", deviceConfigPath(canonical), body); err != nil {
			return err
		}
		return nil
	}
}

func nameThisComputerGUI(client *restClient) error {
	status, err := getSystemStatus(client)
	if err != nil {
		return err
	}
	localID := canonicalOf(status.MyID)
	if localID == "" {
		return fmt.Errorf("the local device ID is not canonical")
	}
	data, err := client.do("GET", deviceConfigPath(localID), nil)
	if err != nil {
		return err
	}
	var device deviceConfig
	if err := json.Unmarshal(data, &device); err != nil {
		return err
	}
	for {
		name, entryErr := entryDialog(
			"Name for this computer:",
			"Name this computer",
			device.Name,
		)
		if entryErr != nil {
			return nil
		}
		trimmed := strings.TrimSpace(name)
		if trimmed == "" || trimmed == device.Name {
			continue
		}
		body, err := json.Marshal(map[string]string{"name": trimmed})
		if err != nil {
			return err
		}
		if _, err := client.do("PATCH", deviceConfigPath(localID), body); err != nil {
			return err
		}
		return nil
	}
}
