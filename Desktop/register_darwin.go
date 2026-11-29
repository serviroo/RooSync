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
