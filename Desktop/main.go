package main

import (
	"fmt"
	"os"
)

func usage() {
	fmt.Fprintf(os.Stderr, `roosync-pair - RooSync Tailscale pairing companion

Usage:
  roosync-pair                 choose an action in a native dialog
  roosync-pair invite          print this device's pairing invite link
  roosync-pair open <url>      review a pairing invite, then connect on approval
  roosync-pair register        register the roosync:// link handler for this user
  roosync-pair agent           keep the RooSync engine running in the background
`)
}

func main() {
	args := os.Args[1:]
	if len(args) > 0 {
		attachConsoleForCLI()
	}
	if len(args) == 0 {
		if err := guiEntry(); err != nil {
			fatal(err)
		}
		return
	}
	switch args[0] {
	case "invite":
		if len(args) != 1 {
			usage()
			os.Exit(2)
		}
		invite, err := generateInvite()
		if err != nil {
			fatal(err)
		}
		fmt.Println(invite.URL())
	case "open":
		if len(args) != 2 {
			usage()
			os.Exit(2)
		}
		if err := openInviteGUI(args[1]); err != nil {
			fatal(err)
		}
	case "agent":
		if err := agentLoop(); err != nil {
			fatal(err)
		}
	case "register":
		if err := registerURLHandler(); err != nil {
			fatal(err)
		}
		fmt.Println("roosync:// links now open with roosync-pair for this user.")
	case "help", "-h", "--help":
		usage()
	default:
		usage()
		os.Exit(2)
	}
}

func fatal(err error) {
	fmt.Fprintf(os.Stderr, "roosync-pair: %v\n", err)
	os.Exit(1)
}
