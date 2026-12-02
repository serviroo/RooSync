// Copyright (C) 2026 Roo Industries.
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this file,
// You can obtain one at https://mozilla.org/MPL/2.0/.

package api

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strings"

	"github.com/syncthing/syncthing/internal/slogutil"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/protocol"
	roospairing "github.com/syncthing/syncthing/lib/roospairing"
)

const rooSyncMaxBody = 32 << 10

func (c *configMuxBuilder) registerRooSync() {
	c.HandlerFunc(http.MethodGet, "/rest/roosync/v1/folders", c.getRooSyncFolders)
	c.HandlerFunc(http.MethodPost, "/rest/roosync/v1/device", c.postRooSyncDevice)
	c.HandlerFunc(http.MethodPost, "/rest/roosync/v1/share", c.postRooSyncShare)
	c.HandlerFunc(http.MethodPost, "/rest/roosync/v1/pause", c.postRooSyncPause)
}

type rooSyncPauseRequest struct {
	Folder string `json:"folder"`
	Paused bool   `json:"paused"`
}

func (c *configMuxBuilder) postRooSyncPause(w http.ResponseWriter, r *http.Request) {
	var request rooSyncPauseRequest
	if !readRooSyncBody(w, r, &request) {
		return
	}
	if strings.TrimSpace(request.Folder) == "" {
		http.Error(w, "the folder ID is missing", http.StatusBadRequest)
		return
	}
	if !c.editRooSync(w, func(cfg *config.Configuration) error {
		folder, _, ok := cfg.Folder(request.Folder)
		if !ok {
			return errors.New("no folder with the given ID")
		}
		updated := folder.Copy()
		updated.Paused = request.Paused
		cfg.SetFolder(updated)
		return nil
	}) {
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (c *configMuxBuilder) editRooSync(w http.ResponseWriter, change func(*config.Configuration) error) bool {
	var changeErr error
	waiter, err := c.cfg.Modify(func(cfg *config.Configuration) {
		if err := change(cfg); err != nil {
			changeErr = err
		}
	})
	if changeErr != nil {
		http.Error(w, changeErr.Error(), http.StatusConflict)
		return false
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return false
	}
	waiter.Wait()
	if err := c.cfg.Save(); err != nil {
		slog.Error("Failed to save config", slogutil.Error(err))
		http.Error(w, "the configuration changed in memory but could not be saved to disk; check the daemon state before retrying", http.StatusInternalServerError)
		return false
	}
	return true
}

func readRooSyncBody(w http.ResponseWriter, r *http.Request, into any) bool {
	body, err := io.ReadAll(io.LimitReader(r.Body, rooSyncMaxBody+1))
	r.Body.Close()
	if err != nil {
		http.Error(w, "the request body could not be read", http.StatusBadRequest)
		return false
	}
	if len(body) > rooSyncMaxBody {
		http.Error(w, "the request body is too large for this operation", http.StatusRequestEntityTooLarge)
		return false
	}
	if err := json.Unmarshal(body, into); err != nil {
		http.Error(w, "the request body is not valid JSON for this operation", http.StatusBadRequest)
		return false
	}
	return true
}

type rooSyncFolderRow struct {
	ID           string                `json:"id"`
	Label        string                `json:"label"`
	Path         string                `json:"path"`
	ResolvedPath string                `json:"resolvedPath"`
	Type         config.FolderType     `json:"type"`
	Devices      []rooSyncFolderDevice `json:"devices"`
}

type rooSyncFolderDevice struct {
	DeviceID protocol.DeviceID `json:"deviceID"`
}

func (c *configMuxBuilder) getRooSyncFolders(w http.ResponseWriter, _ *http.Request) {
	snapshot := c.cfg.FolderList()
	rows := make([]rooSyncFolderRow, 0, len(snapshot))
	for _, folder := range snapshot {
		row := rooSyncFolderRow{
			ID:    folder.ID,
			Label: folder.Label,
			Path:  folder.Path,
			Type:  folder.Type,
		}
		if folder.FilesystemType == config.FilesystemTypeBasic {
			row.ResolvedPath = folder.Filesystem().URI()
		}
		for _, device := range folder.Devices {
			row.Devices = append(row.Devices, rooSyncFolderDevice{DeviceID: device.DeviceID})
		}
		if row.Devices == nil {
			row.Devices = []rooSyncFolderDevice{}
		}
		rows = append(rows, row)
	}
	sendJSON(w, rows)
}

type rooSyncDeviceRequest struct {
	Invite          string `json:"invite"`
	AllowIntroducer bool   `json:"allowIntroducer"`
	AllowAutoAccept bool   `json:"allowAutoAccept"`
}

func (c *configMuxBuilder) postRooSyncDevice(w http.ResponseWriter, r *http.Request) {
	var req rooSyncDeviceRequest
	if !readRooSyncBody(w, r, &req) {
		return
	}
	invite, err := roospairing.Parse(req.Invite)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	id, err := protocol.DeviceIDFromString(invite.ID)
	if err != nil || id == (protocol.DeviceID{}) {
		http.Error(w, "the invite device ID is not valid", http.StatusBadRequest)
		return
	}
	if id == c.id {
		http.Error(w, "this invite belongs to this device itself", http.StatusConflict)
		return
	}
	address := invite.Address()
	network := invite.Network()
	ok := c.editRooSync(w, func(cfg *config.Configuration) error {
		for i := range cfg.Devices {
			if cfg.Devices[i].DeviceID != id {
				continue
			}
			current := cfg.Devices[i]
			if len(current.AllowedNetworks) > 0 && !roospairing.RuleAllows(current.AllowedNetworks, invite.Endpoint.Addr()) {
				return errors.New("the existing device entry restricts allowed networks in a way that excludes the invited endpoint")
			}
			if current.Introducer && !req.AllowIntroducer {
				return errors.New("the device entry became an introducer since it was reviewed; review it again before pairing")
			}
			if current.AutoAcceptFolders && !req.AllowAutoAccept {
				return errors.New("the device entry started auto-accepting folders since it was reviewed; review it again before pairing")
			}
			updated := current.Copy()
			updated.Addresses = []string{address}
			updated.AllowedNetworks = []string{network}
			cfg.Devices[i] = updated
			return nil
		}
		if !roospairing.RuleAllows(cfg.Defaults.Device.AllowedNetworks, invite.Endpoint.Addr()) {
			return errors.New("the device defaults exclude the invited endpoint; adjust the defaults before pairing")
		}
		created := cfg.Defaults.Device.Copy()
		created.DeviceID = id
		created.Name = ""
		created.Introducer = false
		created.AutoAcceptFolders = false
		created.Addresses = []string{address}
		created.AllowedNetworks = []string{network}
		cfg.Devices = append(cfg.Devices, created)
		return nil
	})
	if !ok {
		return
	}
	sendJSON(w, map[string]string{"deviceID": invite.ID, "address": address, "network": network})
}

type rooSyncShareRequest struct {
	DeviceID           string `json:"deviceID"`
	FolderID           string `json:"folderID"`
	ExpectedPath       string `json:"expectedPath"`
	PickedPath         string `json:"pickedPath"`
	EncryptionPassword string `json:"encryptionPassword"`
	ExpectedUntrusted  bool   `json:"expectedUntrusted"`
}

type rooSyncShareResponse struct {
	ID   string `json:"id"`
	Path string `json:"path"`
}

func (c *configMuxBuilder) postRooSyncShare(w http.ResponseWriter, r *http.Request) {
	var req rooSyncShareRequest
	if !readRooSyncBody(w, r, &req) {
		return
	}
	id, err := protocol.DeviceIDFromString(req.DeviceID)
	if err != nil || id == (protocol.DeviceID{}) {
		http.Error(w, "the device ID is not valid", http.StatusBadRequest)
		return
	}
	if id == c.id {
		http.Error(w, "cannot share with this device itself", http.StatusConflict)
		return
	}
	byPicked := req.PickedPath != ""
	byKnown := req.FolderID != "" || req.ExpectedPath != ""
	if byPicked == byKnown {
		http.Error(w, "pass exactly one of a picked path or a known folder ID with its expected path", http.StatusBadRequest)
		return
	}
	if byKnown && (req.FolderID == "" || req.ExpectedPath == "") {
		http.Error(w, "a known folder share needs both the folder ID and its expected path", http.StatusBadRequest)
		return
	}
	if byPicked && !filepath.IsAbs(req.PickedPath) {
		http.Error(w, "the picked path must be absolute", http.StatusBadRequest)
		return
	}
	var response rooSyncShareResponse
	ok := c.editRooSync(w, func(cfg *config.Configuration) error {
		var device *config.DeviceConfiguration
		for i := range cfg.Devices {
			if cfg.Devices[i].DeviceID == id {
				device = &cfg.Devices[i]
				break
			}
		}
		if device == nil {
			return errors.New("the device is not configured anymore; pair it again first")
		}
		if device.Untrusted != req.ExpectedUntrusted {
			return errors.New("the device trust changed since the folder list was reviewed; review it again before sharing")
		}
		membershipPassword := func(folderType config.FolderType) (string, error) {
			if device.Untrusted && folderType != config.FolderTypeReceiveEncrypted {
				if req.EncryptionPassword == "" {
					return "", errors.New("the device is untrusted, so this folder can only be shared encrypted with a password")
				}
				return req.EncryptionPassword, nil
			}
			if req.EncryptionPassword != "" {
				return "", errors.New("this share no longer needs encryption; refusing to fall back to plaintext, review the device and try again")
			}
			return "", nil
		}
		folderIndex := -1
		if req.PickedPath != "" {
			pickedInfo, err := os.Stat(req.PickedPath)
			if err != nil || !pickedInfo.IsDir() {
				return errors.New("the picked directory does not exist anymore")
			}
			matches := 0
			for i := range cfg.Folders {
				if cfg.Folders[i].FilesystemType != config.FilesystemTypeBasic {
					continue
				}
				resolved := cfg.Folders[i].Filesystem().URI()
				resolvedInfo, err := os.Stat(resolved)
				if err != nil {
					continue
				}
				if os.SameFile(pickedInfo, resolvedInfo) {
					matches++
					folderIndex = i
				}
			}
			if matches > 1 {
				return errors.New("the picked path is bound to more than one configured folder; share it through the existing row instead")
			}
		} else {
			for i := range cfg.Folders {
				if cfg.Folders[i].ID == req.FolderID {
					folderIndex = i
					break
				}
			}
			if folderIndex < 0 {
				return errors.New("the folder is not configured anymore")
			}
			if cfg.Folders[folderIndex].Path != req.ExpectedPath {
				return errors.New("the folder path changed since it was selected; review it again before sharing")
			}
		}
		if folderIndex >= 0 {
			folder := cfg.Folders[folderIndex].Copy()
			password, err := membershipPassword(folder.Type)
			if err != nil {
				return err
			}
			shared := false
			for _, entry := range folder.Devices {
				if entry.DeviceID == id {
					shared = true
					break
				}
			}
			if !shared {
				folder.Devices = append(folder.Devices, config.FolderDeviceConfiguration{
					DeviceID:           id,
					EncryptionPassword: password,
				})
				cfg.Folders[folderIndex] = folder
			}
			response = rooSyncShareResponse{ID: folder.ID, Path: cfg.Folders[folderIndex].Path}
			return nil
		}
		created := cfg.Defaults.Folder.Copy()
		password, err := membershipPassword(created.Type)
		if err != nil {
			return err
		}
		created.ID = newRooSyncFolderID(cfg)
		created.Label = filepath.Base(filepath.Clean(req.PickedPath))
		created.Path = filepath.Clean(req.PickedPath)
		created.Devices = []config.FolderDeviceConfiguration{{
			DeviceID:           id,
			EncryptionPassword: password,
		}}
		cfg.Folders = append(cfg.Folders, created)
		response = rooSyncShareResponse{ID: created.ID, Path: created.Path}
		return nil
	})
	if !ok {
		return
	}
	stored, storedOk := c.cfg.Folder(response.ID)
	if !storedOk {
		http.Error(w, "the shared folder is missing after saving; the configuration state is inconsistent", http.StatusInternalServerError)
		return
	}
	if stored.Path != response.Path {
		http.Error(w, "the stored folder path drifts from the requested share; the configuration state is inconsistent", http.StatusInternalServerError)
		return
	}
	memberships := 0
	passwordMatches := false
	for _, entry := range stored.Devices {
		if entry.DeviceID != id {
			continue
		}
		memberships++
		if req.EncryptionPassword != "" {
			passwordMatches = subtleConstantCompare(entry.EncryptionPassword, req.EncryptionPassword)
		}
	}
	if memberships != 1 {
		http.Error(w, "the stored folder membership count drifts from the requested share; the configuration state is inconsistent", http.StatusInternalServerError)
		return
	}
	if req.EncryptionPassword != "" && !passwordMatches {
		http.Error(w, "the stored encryption does not match the requested share; the configuration state is inconsistent", http.StatusInternalServerError)
		return
	}
	sendJSON(w, response)
}

func subtleConstantCompare(a, b string) bool {
	if len(a) != len(b) {
		return false
	}
	diff := byte(0)
	for i := range a {
		diff |= a[i] ^ b[i]
	}
	return diff == 0
}

func newRooSyncFolderID(cfg *config.Configuration) string {
	used := map[string]bool{}
	for _, folder := range cfg.Folders {
		used[folder.ID] = true
	}
	for {
		candidate := "roosync-" + rand.Text()[:12]
		if !used[candidate] && !strings.ContainsAny(candidate, "/") {
			return candidate
		}
	}
}
