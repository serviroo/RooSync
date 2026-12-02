package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

func stateDir() (string, error) {
	base, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	dir := filepath.Join(base, "RooSync")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	return dir, nil
}

func engineBinaryName() string {
	if runtime.GOOS == "windows" {
		return "roosync-engine.exe"
	}
	return "roosync-engine"
}

func engineBinary() (string, error) {
	if override := os.Getenv("ROOSYNC_ENGINE"); override != "" {
		if _, err := os.Stat(override); err == nil {
			return override, nil
		}
		return "", fmt.Errorf("ROOSYNC_ENGINE points at %s, which does not exist", override)
	}
	exe, err := os.Executable()
	if err != nil {
		return "", err
	}
	exe, err = filepath.EvalSymlinks(exe)
	if err != nil {
		return "", err
	}
	candidate := filepath.Join(filepath.Dir(exe), engineBinaryName())
	if _, err := os.Stat(candidate); err == nil {
		return candidate, nil
	}
	return "", fmt.Errorf("the RooSync engine %s is missing next to this app; reinstall the RooSync desktop package", engineBinaryName())
}

func writePIDFile(path string, pid int) error {
	return os.WriteFile(path, []byte(strconv.Itoa(pid)), 0o600)
}

func readPIDFile(path string) (int, bool) {
	data, err := os.ReadFile(filepath.Clean(path))
	if err != nil {
		return 0, false
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(data)))
	if err != nil || pid <= 0 {
		return 0, false
	}
	return pid, true
}

func restAlive(config guiConfig) bool {
	client, err := newRESTClient(config)
	if err != nil {
		return false
	}
	probe := *client
	probe.http = loopbackOnlyClient()
	probe.http.Timeout = 2 * time.Second
	probe.http.Transport = client.http.Transport
	_, err = probe.do("GET", "/rest/system/status", nil)
	return err == nil
}

func loadLocalGUIConfig() (guiConfig, error) {
	path, err := syncthingConfigPath()
	if err != nil {
		return guiConfig{}, err
	}
	return loadGUIConfig(path)
}

func startEngine(home string) (int, error) {
	cmd, err := startEngineWithCmd(home)
	if err != nil {
		return 0, err
	}
	go cmd.Wait()
	return cmd.Process.Pid, nil
}

func engineRunning() bool {
	dir, err := stateDir()
	if err != nil {
		return false
	}
	pid, ok := readPIDFile(filepath.Join(dir, "engine.pid"))
	if !ok {
		return false
	}
	binary, err := engineBinary()
	if err != nil {
		return false
	}
	return processMatches(pid, binary)
}

func startEngineWithCmd(home string) (*exec.Cmd, error) {
	binary, err := engineBinary()
	if err != nil {
		return nil, err
	}
	dir, err := stateDir()
	if err != nil {
		return nil, err
	}
	logPath := filepath.Join(dir, "engine.log")
	logFile, err := os.OpenFile(logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, err
	}
	cmd, err := spawnEngineCmd(binary, home, logFile)
	if err != nil {
		logFile.Close()
		return nil, fmt.Errorf("could not start the RooSync engine: %w", err)
	}
	if err := writePIDFile(filepath.Join(dir, "engine.pid"), cmd.Process.Pid); err != nil {
		return cmd, err
	}
	return cmd, nil
}

func waitForREST(config guiConfig, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for {
		if restAlive(config) {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("the engine did not answer on the local REST within %s", timeout.Round(time.Second))
		}
		time.Sleep(500 * time.Millisecond)
	}
}

func waitForPortFree(config guiConfig, timeout time.Duration) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if !restAlive(config) {
			return
		}
		time.Sleep(300 * time.Millisecond)
	}
}

func waitForConfigFile(path string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for {
		if _, err := os.Stat(path); err == nil {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("the engine did not write its configuration within %s", timeout.Round(time.Second))
		}
		time.Sleep(500 * time.Millisecond)
	}
}

func ensureEngineRunning() error {
	configPath, err := syncthingConfigPath()
	if err != nil {
		return err
	}
	home := filepath.Dir(configPath)
	if _, statErr := os.Stat(configPath); statErr != nil {
		if !engineRunning() {
			if _, err := startEngine(home); err != nil {
				return err
			}
		}
		if err := waitForConfigFile(configPath, 30*time.Second); err != nil {
			return err
		}
	}
	config, err := loadGUIConfig(configPath)
	if err != nil {
		return err
	}
	if restAlive(config) {
		return nil
	}
	if engineRunning() {
		return waitForREST(config, 30*time.Second)
	}
	if _, err := startEngine(home); err != nil {
		return err
	}
	return waitForREST(config, 30*time.Second)
}
