package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/ncruces/zenity"
	"github.com/rooindustries/roosync/core/pairing"
)

func guiShareInvite() error {
	invite, err := generateInvite()
	if err != nil {
		zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
		return err
	}
	_, err = zenity.Entry(
		"Send this invite to the device you want to pair with, for example in any messenger.\n"+
			"It contains only your Syncthing device ID and tailnet address.\n"+
			"The other device still has to approve this device in Syncthing, and folders are shared explicitly.",
		zenity.Title("Your Tailscale invite"),
		zenity.EntryText(invite.URL()),
		zenity.Width(640),
	)
	if err != nil && !errors.Is(err, zenity.ErrCanceled) {
		return err
	}
	return nil
}

func guiOpenInvite() error {
	raw, err := zenity.Entry(
		"Paste the roosync:// invite link you received.",
		zenity.Title("Open Tailscale invite"),
		zenity.Width(640),
	)
	if err != nil {
		if errors.Is(err, zenity.ErrCanceled) {
			return nil
		}
		return err
	}
	return openInviteGUI(raw)
}

func openInviteGUI(raw string) error {
	invite, err := pairing.Parse(raw)
	if err != nil {
		zenity.Error(fmt.Sprintf("This is not a valid RooSync pairing invite:\n%v", err), zenity.Title("RooSync Pairing"))
		return err
	}
	client, err := openLocalSyncthing()
	if err != nil {
		zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
		return err
	}
	tailscale, err := tailscaleState()
	if err != nil {
		zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
		return err
	}
	if _, err := ownTailscaleAddr(tailscale); err != nil {
		zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
		return err
	}
	if err := refuseSelfInvite(client, invite); err != nil {
		zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
		return err
	}
	return reviewAndApplyGUI(client, invite)
}

func reviewAndApplyGUI(client *restClient, invite pairing.Invite) error {
	if err := requireRooSync(client); err != nil {
		zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
		return err
	}
	warning := ""
	allowIntroducer := false
	allowAutoAccept := false
	if data, err := client.do("GET", deviceConfigPath(invite.ID), nil); err == nil {
		var existing struct {
			AutoAcceptFolders bool `json:"autoAcceptFolders"`
			Introducer        bool `json:"introducer"`
		}
		if json.Unmarshal(data, &existing) == nil {
			allowAutoAccept = existing.AutoAcceptFolders
			allowIntroducer = existing.Introducer
			var facts []string
			if existing.AutoAcceptFolders {
				facts = append(facts, "auto-accept folders is on for this existing device, so folders it offers may be accepted automatically")
			}
			if existing.Introducer {
				facts = append(facts, "introducer is on for this existing device, so devices it introduces are added automatically")
			}
			if len(facts) > 0 {
				warning = "\n\nNote: " + strings.Join(facts, "; ") + "."
			}
		}
	}
	question := fmt.Sprintf(
		"Connect to this device over Tailscale?\n\nSyncthing ID:\n%s\n\nFingerprint: %s\n\nTailnet endpoint: %s\n\nOnly continue if you expected this exact invite. The other device still has to approve this one, and folders are shared explicitly.%s",
		invite.ID,
		invite.Fingerprint(),
		invite.Endpoint.String(),
		warning,
	)
	err := zenity.Question(question,
		zenity.Title("Connect with this device?"),
		zenity.OKLabel("Connect"),
		zenity.Width(560),
	)
	if err != nil {
		if errors.Is(err, zenity.ErrCanceled) {
			return nil
		}
		return err
	}
	if err := applyInvite(client, invite, allowIntroducer, allowAutoAccept); err != nil {
		zenity.Error(err.Error(), zenity.Title("RooSync Pairing"))
		return err
	}
	fmt.Printf("device %s added with endpoint %s\n", invite.Fingerprint(), invite.Endpoint.String())
	return chooseFolders(client, invite.ID, invite.Fingerprint())
}
