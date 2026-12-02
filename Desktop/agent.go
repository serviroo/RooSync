package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"time"
)

func agentLoop() error {
	dir, err := stateDir()
	if err != nil {
		return err
	}
	pidPath := filepath.Join(dir, "agent.pid")
	if pid, ok := readPIDFile(pidPath); ok && pid != os.Getpid() {
		exe, exeErr := os.Executable()
		if exeErr == nil && processMatches(pid, exe) {
			return fmt.Errorf("another RooSync agent is already running (pid %d)", pid)
		}
	}
	if err := writePIDFile(pidPath, os.Getpid()); err != nil {
		return err
	}
	defer os.Remove(pidPath)
	var engine *exec.Cmd
	engineExited := make(chan struct{}, 1)
	for {
		if engine != nil {
			select {
			case <-engineExited:
				engine = nil
			default:
			}
		}
		if engine == nil && !engineRunning() {
			configPath, pathErr := syncthingConfigPath()
			if pathErr != nil {
				fmt.Fprintf(os.Stderr, "roosync-pair agent: %v\n", pathErr)
			} else {
				home := filepath.Dir(configPath)
				started, startErr := startEngineWithCmd(home)
				if startErr != nil {
					fmt.Fprintf(os.Stderr, "roosync-pair agent: %v\n", startErr)
				} else {
					engine = started
					go func(c *exec.Cmd) {
						c.Wait()
						engineExited <- struct{}{}
					}(started)
				}
			}
		}
		time.Sleep(3 * time.Second)
	}
}
