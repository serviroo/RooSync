//go:build linux

package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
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

func autostartFileDir() (string, error) {
	if data := os.Getenv("XDG_CONFIG_HOME"); data != "" {
		return filepath.Join(data, "autostart"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".config", "autostart"), nil
}

func registerAgent() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	exe, err = filepath.EvalSymlinks(exe)
	if err != nil {
		return err
	}
	if _, err := exec.LookPath("systemctl"); err == nil {
		if err := exec.Command("systemctl", "--user", "list-units").Run(); err == nil {
			unitDir := filepath.Join(os.Getenv("XDG_CONFIG_HOME"), "systemd", "user")
			if os.Getenv("XDG_CONFIG_HOME") == "" {
				home, err := os.UserHomeDir()
				if err != nil {
					return err
				}
				unitDir = filepath.Join(home, ".config", "systemd", "user")
			}
			if err := os.MkdirAll(unitDir, 0o755); err != nil {
				return err
			}
			unit := fmt.Sprintf(`[Unit]
Description=RooSync sync engine agent

[Service]
ExecStart=%q agent
Restart=on-failure

[Install]
WantedBy=default.target
`, exe)
			unitPath := filepath.Join(unitDir, "roosync-agent.service")
			if err := os.WriteFile(unitPath, []byte(unit), 0o644); err != nil {
				return err
			}
			if output, err := exec.Command("systemctl", "--user", "daemon-reload").CombinedOutput(); err != nil {
				return fmt.Errorf("systemctl daemon-reload failed: %w (%s)", err, output)
			}
			if output, err := exec.Command("systemctl", "--user", "enable", "--now", "roosync-agent.service").CombinedOutput(); err != nil {
				return fmt.Errorf("systemctl could not enable the RooSync agent: %w (%s)", err, output)
			}
			return nil
		}
	}
	dir, err := autostartFileDir()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	escapedExe := strings.ReplaceAll(exe, "%", "%%")
	content := fmt.Sprintf(`[Desktop Entry]
Type=Application
Name=RooSync Agent
Comment=Keeps the RooSync sync engine running
Exec=%q agent
Terminal=false
NoDisplay=true
X-GNOME-Autostart-enabled=true
`, escapedExe)
	return os.WriteFile(filepath.Join(dir, "roosync-agent.desktop"), []byte(content), 0o644)
}

func tailscaleLoginURL(binary string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, binary, args...).CombinedOutput()
	for _, field := range strings.Fields(string(output)) {
		if strings.HasPrefix(field, "https://login.tailscale.com/") {
			return strings.TrimRight(field, ".,;)"), nil
		}
	}
	if ctx.Err() == context.DeadlineExceeded {
		return "", fmt.Errorf("tailscale %s printed no sign-in link before it was stopped", strings.Join(args, " "))
	}
	if err != nil {
		return "", fmt.Errorf("tailscale %s failed: %w (%s)", strings.Join(args, " "), err, strings.TrimSpace(string(output)))
	}
	return "", nil
}

func tailscaleSignIn() error {
	binary, err := findBinary(tailscaleBinaryCandidates())
	if err != nil {
		return err
	}
	url, loginErr := tailscaleLoginURL(binary, "login")
	if loginErr != nil {
		url, loginErr = tailscaleLoginURL(binary, "up")
	}
	if loginErr != nil {
		return loginErr
	}
	if url == "" {
		return nil
	}
	return openURL(url)
}

func agentRegistered() bool {
	if _, err := exec.LookPath("systemctl"); err == nil {
		if err := exec.Command("systemctl", "--user", "list-units").Run(); err == nil {
			unitDir := filepath.Join(os.Getenv("XDG_CONFIG_HOME"), "systemd", "user")
			if os.Getenv("XDG_CONFIG_HOME") == "" {
				home, err := os.UserHomeDir()
				if err != nil {
					return false
				}
				unitDir = filepath.Join(home, ".config", "systemd", "user")
			}
			_, err := os.Stat(filepath.Join(unitDir, "roosync-agent.service"))
			return err == nil
		}
	}
	dir, err := autostartFileDir()
	if err != nil {
		return false
	}
	_, err = os.Stat(filepath.Join(dir, "roosync-agent.desktop"))
	return err == nil
}

func unregisterAgent() error {
	removed := false
	if _, err := exec.LookPath("systemctl"); err == nil {
		if err := exec.Command("systemctl", "--user", "list-units").Run(); err == nil {
			unitDir := filepath.Join(os.Getenv("XDG_CONFIG_HOME"), "systemd", "user")
			if os.Getenv("XDG_CONFIG_HOME") == "" {
				home, err := os.UserHomeDir()
				if err != nil {
					return err
				}
				unitDir = filepath.Join(home, ".config", "systemd", "user")
			}
			unitPath := filepath.Join(unitDir, "roosync-agent.service")
			if _, err := os.Stat(unitPath); err == nil {
				exec.Command("systemctl", "--user", "disable", "--now", "roosync-agent.service").Run()
				if err := os.Remove(unitPath); err != nil {
					return err
				}
				exec.Command("systemctl", "--user", "daemon-reload").Run()
				removed = true
			}
		}
	}
	dir, err := autostartFileDir()
	if err == nil {
		path := filepath.Join(dir, "roosync-agent.desktop")
		if _, statErr := os.Stat(path); statErr == nil {
			if err := os.Remove(path); err != nil {
				return err
			}
			removed = true
		}
	}
	if !removed {
		return fmt.Errorf("RooSync was not registered to start at sign-in")
	}
	return nil
}
