//go:build linux || darwin

package main

func windowsHasBattery() bool { return false }
func windowsOnBattery() bool  { return false }
