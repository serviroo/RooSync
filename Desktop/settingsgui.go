package main

import (
	"fmt"
	"strconv"
	"strings"
	"time"
)

func formatClock(minutes int) string {
	return fmt.Sprintf("%02d:%02d", minutes/60, minutes%60)
}

func speedLabel(kbps int) string {
	switch kbps {
	case 0:
		return "No limit"
	case 1024:
		return "Gentle, 1 MB/s"
	case 5120:
		return "Balanced, 5 MB/s"
	}
	return fmt.Sprintf("Custom, %d KB/s", kbps)
}

func settingsGUI(client *restClient) error {
	for {
		settings, err := loadSettings()
		if err != nil {
			return err
		}
		options, err := fetchOptions(client)
		if err != nil {
			return err
		}
		whenRow := "When to sync: Anytime"
		if settings.ScheduleEnabled {
			whenRow = fmt.Sprintf("When to sync: During set hours, %s to %s", formatClock(settings.WindowStartMinutes), formatClock(settings.WindowEndMinutes))
		}
		rows := []string{whenRow}
		rowPower := ""
		if hasBattery() {
			rowPower = "Wait until plugged in: Off"
			if settings.WaitForPower {
				rowPower = "Wait until plugged in: On"
			}
			rows = append(rows, rowPower)
		}
		rowFind := "Find devices on this network: Off"
		if options.LocalAnnounceEnabled {
			rowFind = "Find devices on this network: On"
		}
		rowRelay := "Use relays when a direct link fails: Off"
		if options.RelaysEnabled {
			rowRelay = "Use relays when a direct link fails: On"
		}
		rowLAN := "Only sync on this network: Off"
		if settings.LANOnly {
			rowLAN = "Only sync on this network: On"
		}
		rowUp := "Upload speed: " + speedLabel(options.MaxSendKbps)
		rowDown := "Download speed: " + speedLabel(options.MaxRecvKbps)
		rowName := "This computer's name"
		rows = append(rows, rowFind, rowRelay, rowLAN, rowUp, rowDown, rowName)
		selection, err := zenityListSettings(rows)
		if err != nil {
			return nil
		}
		switch {
		case selection == whenRow:
			if err := editSchedule(client); err != nil {
				return err
			}
		case rowPower != "" && selection == rowPower:
			if _, err := mutateSettings(func(settings *persistedSettings) {
				settings.WaitForPower = !settings.WaitForPower
			}); err != nil {
				return err
			}
			if err := applyPowerPolicy(client, time.Now()); err != nil {
				return err
			}
		case selection == rowFind:
			if err := patchOptions(client, map[string]any{"localAnnounceEnabled": !options.LocalAnnounceEnabled}); err != nil {
				return err
			}
		case selection == rowRelay && !settings.LANOnly:
			if err := patchOptions(client, map[string]any{"relaysEnabled": !options.RelaysEnabled}); err != nil {
				return err
			}
		case selection == rowRelay:
			if err := patchOptions(client, map[string]any{"relaysEnabled": !options.RelaysEnabled}); err != nil {
				return err
			}
		case selection == rowLAN:
			if err := applyLANRestrictionCore(client, !settings.LANOnly); err != nil {
				return err
			}
		case selection == rowUp:
			if err := editSpeed(client, true, options.MaxSendKbps); err != nil {
				return err
			}
		case selection == rowDown:
			if err := editSpeed(client, false, options.MaxRecvKbps); err != nil {
				return err
			}
		case selection == rowName:
			if err := nameThisComputerGUI(client); err != nil {
				return err
			}
		}
	}
}

func zenityListSettings(rows []string) (string, error) {
	return listDialogSingle(
		"Settings. Pick one to change it, or Done to close.",
		rows,
		"Settings",
	)
}

func parseClockInput(raw string) (int, bool) {
	parts := strings.Split(strings.TrimSpace(raw), ":")
	if len(parts) != 2 {
		return 0, false
	}
	hour, err := strconv.Atoi(parts[0])
	if err != nil || hour < 0 || hour > 23 {
		return 0, false
	}
	minute, err := strconv.Atoi(parts[1])
	if err != nil || minute < 0 || minute > 59 {
		return 0, false
	}
	return hour*60 + minute, true
}

func editSchedule(client *restClient) error {
	settings, err := loadSettings()
	if err != nil {
		return err
	}
	choice, err := listDialogSingle(
		"When should this device sync?",
		[]string{"Anytime", "During set hours"},
		"When to sync",
	)
	if err != nil {
		return nil
	}
	if choice == "Anytime" {
		if _, err := mutateSettings(func(settings *persistedSettings) {
			settings.ScheduleEnabled = false
		}); err != nil {
			return err
		}
		return applyPowerPolicy(client, time.Now())
	}
	start := settings.WindowStartMinutes
	end := settings.WindowEndMinutes
	for {
		raw, err := entryDialog("From (24-hour, for example 23:00)", "When to sync", formatClock(start))
		if err != nil {
			return nil
		}
		parsed, ok := parseClockInput(raw)
		if !ok {
			continue
		}
		start = parsed
		break
	}
	for {
		raw, err := entryDialog("Until (24-hour, for example 07:00)", "When to sync", formatClock(end))
		if err != nil {
			return nil
		}
		parsed, ok := parseClockInput(raw)
		if !ok {
			continue
		}
		end = parsed
		break
	}
	if _, err := mutateSettings(func(settings *persistedSettings) {
		settings.ScheduleEnabled = true
		settings.WindowStartMinutes = start
		settings.WindowEndMinutes = end
	}); err != nil {
		return err
	}
	return applyPowerPolicy(client, time.Now())
}

func editSpeed(client *restClient, upload bool, current int) error {
	title := "Download speed"
	field := "maxRecvKbps"
	if upload {
		title = "Upload speed"
		field = "maxSendKbps"
	}
	customRow := "Custom"
	rows := []string{"No limit", "Gentle, 1 MB/s", "Balanced, 5 MB/s", customRow}
	choice, err := listDialogSingle(title+"?", rows, title)
	if err != nil {
		return nil
	}
	value := current
	switch choice {
	case "No limit":
		value = 0
	case "Gentle, 1 MB/s":
		value = 1024
	case "Balanced, 5 MB/s":
		value = 5120
	case customRow:
		for {
			raw, err := entryDialog("Limit in KB/s, a whole number:", title, strconv.Itoa(current))
			if err != nil {
				return nil
			}
			parsed, convErr := strconv.Atoi(strings.TrimSpace(raw))
			if convErr != nil || parsed < 0 {
				continue
			}
			value = parsed
			break
		}
	}
	return patchOptions(client, map[string]any{field: value})
}
