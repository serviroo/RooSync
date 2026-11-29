//go:build windows

package main

import (
	"fmt"
	"os"
	"os/exec"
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
