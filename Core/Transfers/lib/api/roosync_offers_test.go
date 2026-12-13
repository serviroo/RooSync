package api

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/syncthing/syncthing/internal/db"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/protocol"
)

func TestRooConcurrentOfferOrders(t *testing.T) {
	local := protocol.NewDeviceID([]byte("local"))
	peers := [2]protocol.DeviceID{protocol.NewDeviceID([]byte("left")), protocol.NewDeviceID([]byte("right"))}
	for first := range 2 {
		base := t.TempDir()
		cfg := config.New(local)
		cfg.Defaults.Folder.Path = base
		offers := map[string]db.PendingFolder{"notes": {OfferedBy: make(map[protocol.DeviceID]db.ObservedFolder)}}
		for _, peer := range peers {
			cfg.Devices = append(cfg.Devices, config.DeviceConfiguration{DeviceID: peer})
			offers["notes"].OfferedBy[peer] = db.ObservedFolder{Label: "Notes"}
		}
		req := rooNewOffer{FolderID: "notes", Label: "Notes", DeviceID: peers[first]}
		if err := req.create(&cfg, nil); err == nil {
			t.Fatal("missing offers created a folder")
		}
		if len(cfg.Folders) != 0 {
			t.Fatal("missing offers changed the configured folders")
		}
		if entries, err := os.ReadDir(base); err != nil || len(entries) != 0 {
			t.Fatal("missing offers allocated a directory")
		}
		if err := req.create(&cfg, offers); err != nil {
			t.Fatal(err)
		}
		if err := req.create(&cfg, nil); err == nil {
			t.Fatal("nil offers changed an accepted folder")
		}
		req.DeviceID = peers[1-first]
		if err := req.create(&cfg, offers); err == nil {
			t.Fatal("second create replaced an accepted folder")
		}
		f, _, ok := cfg.Folder("notes")
		if !ok || len(cfg.Folders) != 1 || f.Path != filepath.Join(base, "Notes") || len(f.Devices) != 1 || f.Devices[0].DeviceID != peers[first] {
			t.Fatal("first mapping changed")
		}
		if entries, err := os.ReadDir(base); err != nil || len(entries) != 1 {
			t.Fatal("stale create allocated a directory")
		}
	}
}
