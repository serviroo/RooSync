package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

type persistedSettings struct {
	ScheduleEnabled     bool                `json:"scheduleEnabled"`
	WindowStartMinutes  int                 `json:"windowStartMinutes"`
	WindowEndMinutes    int                 `json:"windowEndMinutes"`
	WaitForPower        bool                `json:"waitForPower"`
	PolicyPausedFolders []string            `json:"policyPausedFolders"`
	LANOnly             bool                `json:"lanOnly"`
	OriginalNetworks    map[string][]string `json:"originalNetworks"`
}

func defaultSettings() persistedSettings {
	return persistedSettings{
		WindowStartMinutes: 23 * 60,
		WindowEndMinutes:   7 * 60,
		OriginalNetworks:   map[string][]string{},
	}
}

func settingsPath() (string, error) {
	dir, err := stateDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "settings.json"), nil
}

func loadSettings() (persistedSettings, error) {
	settings := defaultSettings()
	path, err := settingsPath()
	if err != nil {
		return settings, err
	}
	unlock, err := lockSettings()
	if err != nil {
		return settings, err
	}
	defer unlock()
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return settings, nil
		}
		return settings, err
	}
	if err := json.Unmarshal(data, &settings); err != nil {
		return settings, fmt.Errorf("the RooSync settings file is unreadable: %w", err)
	}
	if settings.OriginalNetworks == nil {
		settings.OriginalNetworks = map[string][]string{}
	}
	return settings, nil
}

func mutateSettings(mutate func(*persistedSettings)) (persistedSettings, error) {
	settings := defaultSettings()
	path, err := settingsPath()
	if err != nil {
		return settings, err
	}
	unlock, err := lockSettings()
	if err != nil {
		return settings, err
	}
	defer unlock()
	data, err := os.ReadFile(path)
	if err == nil {
		if err := json.Unmarshal(data, &settings); err != nil {
			return settings, fmt.Errorf("the RooSync settings file is unreadable: %w", err)
		}
	} else if !os.IsNotExist(err) {
		return settings, err
	}
	mutate(&settings)
	if settings.OriginalNetworks == nil {
		settings.OriginalNetworks = map[string][]string{}
	}
	out, err := json.MarshalIndent(settings, "", "  ")
	if err != nil {
		return settings, err
	}
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, "settings-*.tmp")
	if err != nil {
		return settings, err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(out); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return settings, err
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmpName)
		return settings, err
	}
	if err := os.Chmod(tmpName, 0o600); err != nil {
		os.Remove(tmpName)
		return settings, err
	}
	if err := os.Rename(tmpName, path); err != nil {
		os.Remove(tmpName)
		return settings, err
	}
	return settings, nil
}

func minutesOfDay(now time.Time) int {
	return now.Hour()*60 + now.Minute()
}

func outsideSyncWindow(settings persistedSettings, now time.Time) bool {
	if !settings.ScheduleEnabled {
		return false
	}
	start := settings.WindowStartMinutes
	end := settings.WindowEndMinutes
	if start == end {
		return false
	}
	minutes := minutesOfDay(now)
	if start < end {
		return minutes < start || minutes >= end
	}
	return minutes >= end && minutes < start
}

func nextWindowStart(settings persistedSettings, now time.Time) time.Time {
	start := settings.WindowStartMinutes
	today := time.Date(now.Year(), now.Month(), now.Day(), start/60, start%60, 0, 0, now.Location())
	if today.After(now) {
		return today
	}
	return today.Add(24 * time.Hour)
}

func clock12(minutes int) string {
	hour := minutes / 60
	minute := minutes % 60
	period := "AM"
	if hour >= 12 {
		period = "PM"
	}
	hour12 := hour % 12
	if hour12 == 0 {
		hour12 = 12
	}
	return fmt.Sprintf("%d:%02d %s", hour12, minute, period)
}

func isPolicyRestricted(settings persistedSettings, now time.Time) bool {
	if outsideSyncWindow(settings, now) {
		return true
	}
	if settings.WaitForPower && onBattery() {
		return true
	}
	return false
}

func policyPauseReason(settings persistedSettings, now time.Time) string {
	if outsideSyncWindow(settings, now) {
		return "Paused until " + clock12(nextWindowStartMinutesOf(settings, now))
	}
	if settings.WaitForPower && onBattery() {
		return "Waiting to be plugged in"
	}
	return ""
}

func nextWindowStartMinutesOf(settings persistedSettings, now time.Time) int {
	return settings.WindowStartMinutes
}

func onBattery() bool {
	switch runtime.GOOS {
	case "linux":
		return linuxOnBattery()
	case "darwin":
		return darwinOnBattery()
	case "windows":
		return windowsOnBattery()
	}
	return false
}

func hasBattery() bool {
	switch runtime.GOOS {
	case "linux":
		return linuxHasBattery()
	case "darwin":
		return darwinHasBattery()
	case "windows":
		return windowsHasBattery()
	}
	return false
}

func powerSupplyRoot() string {
	if root := os.Getenv("ROOSYNC_POWER_ROOT"); root != "" {
		return root
	}
	return "/sys/class/power_supply"
}

func linuxHasBattery() bool {
	entries, err := os.ReadDir(powerSupplyRoot())
	if err != nil {
		return false
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), "BAT") {
			return true
		}
	}
	return false
}

func linuxOnBattery() bool {
	entries, err := os.ReadDir(powerSupplyRoot())
	if err != nil {
		return false
	}
	hasBat := false
	mainsOnline := false
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, "BAT") {
			hasBat = true
			continue
		}
		typeData, err := os.ReadFile(filepath.Join(powerSupplyRoot(), name, "type"))
		if err != nil {
			continue
		}
		supplyType := strings.TrimSpace(string(typeData))
		if supplyType != "Mains" && supplyType != "USB" {
			continue
		}
		onlineData, err := os.ReadFile(filepath.Join(powerSupplyRoot(), name, "online"))
		if err != nil {
			continue
		}
		if strings.TrimSpace(string(onlineData)) == "1" {
			mainsOnline = true
		}
	}
	return hasBat && !mainsOnline
}
