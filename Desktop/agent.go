package main

import (
	"fmt"
	"os"
	"path/filepath"
	"time"
)

func agentLoop() error {
	dir, err := stateDir()
	if err != nil {
		return err
	}
	pidPath := filepath.Join(dir, "agent.pid")
	if pid, ok := readPIDFile(pidPath); ok && processAlive(pid) && pid != os.Getpid() {
		return fmt.Errorf("another RooSync agent is already running (pid %d)", pid)
	}
	if err := writePIDFile(pidPath, os.Getpid()); err != nil {
		return err
	}
	defer os.Remove(pidPath)
	for {
		config, err := loadLocalGUIConfig()
		if err == nil && !restAlive(config) && !engineRunning() {
			if _, startErr := startEngine(config.ConfigDir); startErr != nil {
				fmt.Fprintf(os.Stderr, "roosync-pair agent: %v\n", startErr)
			}
		}
		time.Sleep(3 * time.Second)
	}
}
