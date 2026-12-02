//go:build darwin

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

func guiEntry() error { return chooseDevicesGUI() }

func enclosingAppBundle() (string, error) {
	exe, err := os.Executable()
	if err != nil {
		return "", err
	}
	exe, err = filepath.EvalSymlinks(exe)
	if err != nil {
		return "", err
	}
	dir := filepath.Dir(exe)
	for {
		if strings.HasSuffix(dir, ".app") {
			return dir, nil
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return "", fmt.Errorf("this helper is not inside a RooSync Pair.app bundle; install the app first, then register links from its menu")
		}
		dir = parent
	}
}

func registerURLHandler() error {
	bundle, err := enclosingAppBundle()
	if err != nil {
		return err
	}
	lsregister := "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
	output, err := exec.Command(lsregister, "-f", bundle).CombinedOutput()
	if err != nil {
		return fmt.Errorf("LaunchServices could not register the bundle: %w (%s)", err, output)
	}
	return nil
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
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	dir := filepath.Join(home, "Library", "LaunchAgents")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	plist := fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.rooindustries.roosync-agent</string>
	<key>ProgramArguments</key>
	<array>
		<string>%s</string>
		<string>agent</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
</dict>
</plist>
`, exe)
	path := filepath.Join(dir, "com.rooindustries.roosync-agent.plist")
	if err := os.WriteFile(path, []byte(plist), 0o644); err != nil {
		return err
	}
	target := fmt.Sprintf("gui/%d", os.Getuid())
	exec.Command("launchctl", "bootout", target+"/com.rooindustries.roosync-agent").Run()
	output, err := exec.Command("launchctl", "bootstrap", target, path).CombinedOutput()
	if err != nil {
		return fmt.Errorf("launchctl could not load the RooSync agent: %w (%s)", err, output)
	}
	return nil
}

func tailscaleSignIn() error {
	output, err := exec.Command("open", "-a", "Tailscale").CombinedOutput()
	if err != nil {
		return fmt.Errorf("could not open the Tailscale app: %w (%s)", err, output)
	}
	return nil
}

func agentPlistPath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, "Library", "LaunchAgents", "com.rooindustries.roosync-agent.plist"), nil
}

func agentRegistered() bool {
	path, err := agentPlistPath()
	if err != nil {
		return false
	}
	_, err = os.Stat(path)
	return err == nil
}

func unregisterAgent() error {
	path, err := agentPlistPath()
	if err != nil {
		return err
	}
	if _, err := os.Stat(path); err != nil {
		return fmt.Errorf("RooSync was not registered to start at sign-in")
	}
	target := fmt.Sprintf("gui/%d/com.rooindustries.roosync-agent", os.Getuid())
	exec.Command("launchctl", "bootout", target).Run()
	return os.Remove(path)
}
