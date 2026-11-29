//go:build linux

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

func desktopFileDir() (string, error) {
	if data := os.Getenv("XDG_DATA_HOME"); data != "" {
		return filepath.Join(data, "applications"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".local", "share", "applications"), nil
}

func registerURLHandler() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	exe, err = filepath.EvalSymlinks(exe)
	if err != nil {
		return err
	}
	dir, err := desktopFileDir()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	escapedExe := strings.ReplaceAll(exe, "%", "%%")
	content := fmt.Sprintf(`[Desktop Entry]
Type=Application
Name=RooSync Pairing
Comment=Open RooSync Tailscale pairing invites
Exec=%q open %%u
Terminal=false
NoDisplay=true
MimeType=x-scheme-handler/roosync;
`, escapedExe)
	path := filepath.Join(dir, "roosync-pair.desktop")
	if existing, err := os.ReadFile(path); err == nil && string(existing) != content {
		return fmt.Errorf("a different RooSync pairing handler already exists at %s; remove it yourself before registering this one", path)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		return err
	}
	current, _ := exec.Command("xdg-mime", "query", "default", "x-scheme-handler/roosync").Output()
	if existing := strings.TrimSpace(string(current)); existing != "" && existing != "roosync-pair.desktop" {
		return fmt.Errorf("roosync:// links already open with %s for this user; change the default yourself if you want this app instead", existing)
	}
	output, err := exec.Command("xdg-mime", "default", "roosync-pair.desktop", "x-scheme-handler/roosync").CombinedOutput()
	if err != nil {
		return fmt.Errorf("xdg-mime could not register the handler: %w (%s)", err, output)
	}
	return nil
}

func guiEntry() error { return chooseDevicesGUI() }
