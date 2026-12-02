//go:build windows

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/windows"
)

func processAlive(pid int) bool {
	handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
	if err != nil {
		return false
	}
	var code uint32
	err = windows.GetExitCodeProcess(handle, &code)
	windows.CloseHandle(handle)
	return err == nil && code == 259
}

func processMatches(pid int, binary string) bool {
	handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
	if err != nil {
		return false
	}
	defer windows.CloseHandle(handle)
	var buffer [windows.MAX_PATH]uint16
	size := uint32(len(buffer))
	if err := windows.QueryFullProcessImageName(handle, 0, &buffer[0], &size); err != nil {
		return false
	}
	got := windows.UTF16ToString(buffer[:size])
	want, err2 := filepath.EvalSymlinks(binary)
	if err2 != nil {
		want = binary
	}
	return strings.EqualFold(got, want)
}

func attachParentConsole() {
	const attachParentProcess = 0xFFFFFFFF
	kernel32 := windows.NewLazySystemDLL("kernel32.dll")
	proc := kernel32.NewProc("AttachConsole")
	r1, _, _ := proc.Call(attachParentProcess)
	if r1 == 0 {
		return
	}
	out, err := os.OpenFile("CONOUT$", os.O_WRONLY, 0)
	if err == nil {
		os.Stdout = out
		os.Stderr = out
	}
}

func spawnEngineCmd(binary, home string, logFile *os.File) (*exec.Cmd, error) {
	cmd := exec.Command(binary, "serve", "--home", home, "--no-browser")
	cmd.Stdout = logFile
	cmd.Stderr = logFile
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CreationFlags: 0x00000008 | 0x00000200,
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	return cmd, nil
}

func openURL(url string) error {
	cmd := exec.Command("rundll32", "url.dll,FileProtocolHandler", url)
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("could not open the browser: %w", err)
	}
	go cmd.Wait()
	return nil
}
