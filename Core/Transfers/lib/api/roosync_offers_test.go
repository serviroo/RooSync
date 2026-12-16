package api

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/syncthing/syncthing/internal/db"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/model"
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

type rooScanStubModel struct {
	model.Model
	scheduled []string
	allCount  int
	errByID   map[string]error
}

func (m *rooScanStubModel) RooScheduleScan(folder string) error {
	if err, ok := m.errByID[folder]; ok {
		return err
	}
	m.scheduled = append(m.scheduled, folder)
	return nil
}

func (m *rooScanStubModel) RooScheduleScanAll() {
	m.allCount++
}

func TestRooScheduleScanEndpoint(t *testing.T) {
	stub := &rooScanStubModel{
		errByID: map[string]error{
			"missing": model.ErrFolderMissing,
			"paused":  model.ErrFolderPaused,
			"stopped": model.ErrFolderNotRunning,
		},
	}
	svc := &service{model: stub}

	rec := httptest.NewRecorder()
	svc.postRooSyncScan(rec, httptest.NewRequest(http.MethodPost, "/rest/roosync/v1/scan?folder=chrome", nil))
	if rec.Code != http.StatusNoContent || len(stub.scheduled) != 1 || stub.scheduled[0] != "chrome" {
		t.Fatalf("single scan: code=%d scheduled=%v", rec.Code, stub.scheduled)
	}

	rec = httptest.NewRecorder()
	svc.postRooSyncScan(rec, httptest.NewRequest(http.MethodPost, "/rest/roosync/v1/scan", nil))
	if rec.Code != http.StatusNoContent || stub.allCount != 1 {
		t.Fatalf("all scan: code=%d allCount=%d", rec.Code, stub.allCount)
	}

	for _, tc := range []struct {
		folder string
		status int
	}{
		{"missing", http.StatusNotFound},
		{"paused", http.StatusConflict},
		{"stopped", http.StatusConflict},
	} {
		rec = httptest.NewRecorder()
		svc.postRooSyncScan(rec, httptest.NewRequest(http.MethodPost, "/rest/roosync/v1/scan?folder="+tc.folder, nil))
		if rec.Code != tc.status {
			t.Fatalf("folder=%s code=%d want=%d", tc.folder, rec.Code, tc.status)
		}
	}
}
