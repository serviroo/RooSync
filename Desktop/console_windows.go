//go:build windows

package main

func attachConsoleForCLI() {
	attachParentConsole()
}
