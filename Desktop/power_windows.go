//go:build windows

package main

import (
	"unsafe"

	"golang.org/x/sys/windows"
)

func darwinHasBattery() bool { return false }
func darwinOnBattery() bool  { return false }

func windowsPowerStatus() (acLine uint8, batteryFlag uint8, ok bool) {
	kernel32 := windows.NewLazySystemDLL("kernel32.dll")
	proc := kernel32.NewProc("GetSystemPowerStatus")
	var status [12]byte
	r1, _, _ := proc.Call(uintptr(unsafe.Pointer(&status[0])))
	if r1 == 0 {
		return 0, 0, false
	}
	return status[0], status[1], true
}

func windowsHasBattery() bool {
	_, flag, ok := windowsPowerStatus()
	return ok && flag != 128
}

func windowsOnBattery() bool {
	ac, flag, ok := windowsPowerStatus()
	if !ok || flag == 128 {
		return false
	}
	return ac == 0
}
