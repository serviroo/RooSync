//go:build windows

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

func registerURLHandler() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	command := fmt.Sprintf(`"%s" open "%%1"`, exe)
	if existing, err := exec.Command("reg", "query", `HKCU\Software\Classes\roosync\shell\open\command`, "/ve").Output(); err == nil {
		text := string(existing)
		if !strings.Contains(text, command) {
			return fmt.Errorf("a different roosync:// handler is already registered for this user; remove it yourself before registering this one")
		}
	}
	steps := [][]string{
		{`HKCU\Software\Classes\roosync`, "/ve", "/d", "URL:roosync protocol"},
		{`HKCU\Software\Classes\roosync`, "/v", "URL Protocol", "/d", ""},
		{`HKCU\Software\Classes\roosync\shell\open\command`, "/ve", "/d", command},
	}
	for _, step := range steps {
		args := append([]string{"add", step[0], "/f"}, step[1:]...)
		output, err := exec.Command("reg", args...).CombinedOutput()
		if err != nil {
			return fmt.Errorf("could not write the per-user URL handler to the registry: %w (%s)", err, output)
		}
	}
	return nil
}

func guiEntry() error { return chooseDevicesGUI() }

func registerAgent() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	output, err := exec.Command("reg", "add", `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, "/v", "RooSyncAgent", "/t", "REG_SZ", "/d", fmt.Sprintf(`"%s" agent`, exe), "/f").CombinedOutput()
	if err != nil {
		return fmt.Errorf("could not write the per-user Run entry for the RooSync agent: %w (%s)", err, output)
	}
	return nil
}

func tailscaleSignIn() error {
	binary, err := findBinary(tailscaleBinaryCandidates())
	if err != nil {
		return err
	}
	ipn := filepath.Join(filepath.Dir(binary), "tailscale-ipn.exe")
	if _, err := os.Stat(ipn); err != nil {
		return fmt.Errorf("the Tailscale app %s was not found next to the Tailscale command line tool", ipn)
	}
	cmd := exec.Command(ipn)
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("could not open the Tailscale app: %w", err)
	}
	go cmd.Wait()
	return nil
}

func agentRegistered() bool {
	return exec.Command("reg", "query", `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, "/v", "RooSyncAgent").Run() == nil
}

func unregisterAgent() error {
	if !agentRegistered() {
		return fmt.Errorf("RooSync was not registered to start at sign-in")
	}
	output, err := exec.Command("reg", "delete", `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, "/v", "RooSyncAgent", "/f").CombinedOutput()
	if err != nil {
		return fmt.Errorf("could not remove the sign-in entry: %w (%s)", err, output)
	}
	return nil
}
