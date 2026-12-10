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

	"github.com/julienschmidt/httprouter"
	"github.com/syncthing/syncthing/internal/slogutil"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/model"
	"github.com/syncthing/syncthing/lib/protocol"
	roospairing "github.com/syncthing/syncthing/lib/roospairing"
	"github.com/syncthing/syncthing/lib/stats"
)

const rooSyncMaxBody = 32 << 10

func (c *configMuxBuilder) registerRooSync() {
	c.HandlerFunc(http.MethodGet, "/rest/roosync/v1/folders", c.getRooSyncFolders)
	c.HandlerFunc(http.MethodPost, "/rest/roosync/v1/device", c.postRooSyncDevice)
	c.HandlerFunc(http.MethodPost, "/rest/roosync/v1/share", c.postRooSyncShare)
	c.HandlerFunc(http.MethodPost, "/rest/roosync/v1/share-batch", c.postRooSyncShareBatch)
	c.HandlerFunc(http.MethodPost, "/rest/roosync/v1/pause", c.postRooSyncPause)
}

func (s *service) registerRooSyncService(restMux *httprouter.Router) {
	restMux.HandlerFunc(http.MethodGet, "/rest/roosync/v1/ping", s.getRooSyncPing)
	restMux.HandlerFunc(http.MethodGet, "/rest/roosync/v1/snapshot", s.getRooSyncSnapshot)
}

func (s *service) getRooSyncPing(w http.ResponseWriter, _ *http.Request) {
	w.WriteHeader(http.StatusNoContent)
}

type rooSyncSnapshot struct {
	MyID           string                                       `json:"myID"`
	Devices        []rooSyncDeviceSnapshot                      `json:"devices"`
	Folders        []rooSyncFolderSnapshot                      `json:"folders"`
	Connections    map[string]any                               `json:"connections"`
	DeviceStats    map[protocol.DeviceID]stats.DeviceStatistics `json:"deviceStats"`
	PendingDevices any                                          `json:"pendingDevices"`
	PendingFolders any                                          `json:"pendingFolders"`
	Options        rooSyncOptionsSnapshot                       `json:"options"`
}

type rooSyncDeviceSnapshot struct {
	DeviceID        protocol.DeviceID `json:"deviceID"`
	Name            string            `json:"name"`
	Untrusted       bool              `json:"untrusted"`
	Paused          bool              `json:"paused"`
	Addresses       []string          `json:"addresses"`
	AllowedNetworks []string          `json:"allowedNetworks"`
}

type rooSyncFolderSnapshot struct {
	ID           string                `json:"id"`
	Label        string                `json:"label"`
	Path         string                `json:"path"`
	ResolvedPath string                `json:"resolvedPath"`
	Type         config.FolderType     `json:"type"`
	Paused       bool                  `json:"paused"`
	Devices      []rooSyncFolderDevice `json:"devices"`
	Status       *model.FolderSummary  `json:"status,omitempty"`
}

type rooSyncOptionsSnapshot struct {
	LocalAnnounceEnabled  bool `json:"localAnnounceEnabled"`
	GlobalAnnounceEnabled bool `json:"globalAnnounceEnabled"`
	RelaysEnabled         bool `json:"relaysEnabled"`
	NATEnabled            bool `json:"natEnabled"`
	MaxSendKbps           int  `json:"maxSendKbps"`
	MaxRecvKbps           int  `json:"maxRecvKbps"`
}

func (s *service) getRooSyncSnapshot(w http.ResponseWriter, _ *http.Request) {
	snapshot := rooSyncSnapshot{
		MyID:           s.id.String(),
		Devices:        []rooSyncDeviceSnapshot{},
		Folders:        []rooSyncFolderSnapshot{},
		Connections:    s.model.ConnectionStats(),
		DeviceStats:    map[protocol.DeviceID]stats.DeviceStatistics{},
		PendingDevices: map[string]any{},
		PendingFolders: map[string]any{},
	}
	for _, device := range s.cfg.Devices() {
		row := rooSyncDeviceSnapshot{
			DeviceID:        device.DeviceID,
			Name:            device.Name,
			Untrusted:       device.Untrusted,
			Paused:          device.Paused,
			Addresses:       device.Addresses,
			AllowedNetworks: device.AllowedNetworks,
		}
		if row.Addresses == nil {
			row.Addresses = []string{}
		}
		if row.AllowedNetworks == nil {
			row.AllowedNetworks = []string{}
		}
		snapshot.Devices = append(snapshot.Devices, row)
	}
	for _, folder := range s.cfg.FolderList() {
		row := rooSyncFolderSnapshot{
			ID:     folder.ID,
			Label:  folder.Label,
			Path:   folder.Path,
			Type:   folder.Type,
			Paused: folder.Paused,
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
		if summary, err := s.fss.Summary(folder.ID); err == nil {
			row.Status = summary
		}
		snapshot.Folders = append(snapshot.Folders, row)
	}
	if deviceStats, err := s.model.DeviceStatistics(); err == nil && deviceStats != nil {
		snapshot.DeviceStats = deviceStats
	}
	if pendingDevices, err := s.model.PendingDevices(); err == nil && pendingDevices != nil {
		snapshot.PendingDevices = pendingDevices
	}
	if pendingFolders, err := s.model.PendingFolders(protocol.EmptyDeviceID); err == nil && pendingFolders != nil {
		snapshot.PendingFolders = pendingFolders
	}
	options := s.cfg.Options()
	snapshot.Options = rooSyncOptionsSnapshot{
		LocalAnnounceEnabled:  options.LocalAnnEnabled,
		GlobalAnnounceEnabled: options.GlobalAnnEnabled,
		RelaysEnabled:         options.RelaysEnabled,
		NATEnabled:            options.NATEnabled,
		MaxSendKbps:           options.MaxSendKbps,
		MaxRecvKbps:           options.MaxRecvKbps,
	}
	sendJSON(w, snapshot)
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
	if !c.editRooSync(w, func(cfg *config.Configuration) (bool, error) {
		folder, _, ok := cfg.Folder(request.Folder)
		if !ok {
			return false, errors.New("no folder with the given ID")
		}
		if folder.Paused == request.Paused {
			return false, nil
		}
		updated := folder.Copy()
		updated.Paused = request.Paused
		cfg.SetFolder(updated)
		return true, nil
	}) {
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (c *configMuxBuilder) editRooSync(w http.ResponseWriter, change func(*config.Configuration) (bool, error)) bool {
	var changeErr error
	mutated := false
	waiter, err := c.cfg.Modify(func(cfg *config.Configuration) {
		changed, err := change(cfg)
		if err != nil {
			changeErr = err
			return
		}
		mutated = changed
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
	if !mutated {
		return true
	}
	if err := c.cfg.Save(); err != nil {
		slog.Error("Failed to save config", slogutil.Error(err))
		http.Error(w, "the configuration changed in memory but could not be saved to disk; check the daemon state before retrying", http.StatusInternalServerError)
		return false
	}
	return true
}

func readRooSyncBody(w http.ResponseWriter, r *http.Request, into any) bool {
	return readRooSyncBodyLimit(w, r, into, rooSyncMaxBody)
}

func readRooSyncBodyLimit(w http.ResponseWriter, r *http.Request, into any, limit int) bool {
	body, err := io.ReadAll(io.LimitReader(r.Body, int64(limit)+1))
	r.Body.Close()
	if err != nil {
		http.Error(w, "the request body could not be read", http.StatusBadRequest)
		return false
	}
	if len(body) > limit {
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
	ok := c.editRooSync(w, func(cfg *config.Configuration) (bool, error) {
		for i := range cfg.Devices {
			if cfg.Devices[i].DeviceID != id {
				continue
			}
			current := cfg.Devices[i]
			if len(current.AllowedNetworks) > 0 && !roospairing.RuleAllows(current.AllowedNetworks, invite.Endpoint.Addr()) {
				return false, errors.New("the existing device entry restricts allowed networks in a way that excludes the invited endpoint")
			}
			if current.Introducer && !req.AllowIntroducer {
				return false, errors.New("the device entry became an introducer since it was reviewed; review it again before pairing")
			}
			if current.AutoAcceptFolders && !req.AllowAutoAccept {
				return false, errors.New("the device entry started auto-accepting folders since it was reviewed; review it again before pairing")
			}
			updated := current.Copy()
			updated.Addresses = []string{address}
			updated.AllowedNetworks = []string{network}
			cfg.Devices[i] = updated
			return true, nil
		}
		if !roospairing.RuleAllows(cfg.Defaults.Device.AllowedNetworks, invite.Endpoint.Addr()) {
			return false, errors.New("the device defaults exclude the invited endpoint; adjust the defaults before pairing")
		}
		created := cfg.Defaults.Device.Copy()
		created.DeviceID = id
		created.Name = ""
		created.Introducer = false
		created.AutoAcceptFolders = false
		created.Addresses = []string{address}
		created.AllowedNetworks = []string{network}
		cfg.Devices = append(cfg.Devices, created)
		return true, nil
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
	var pickedInfo os.FileInfo
	var pickedErr error
	if byPicked {
		pickedInfo, pickedErr = os.Stat(req.PickedPath)
	}
	var response rooSyncShareResponse
	ok := c.editRooSync(w, func(cfg *config.Configuration) (bool, error) {
		var device *config.DeviceConfiguration
		for i := range cfg.Devices {
			if cfg.Devices[i].DeviceID == id {
				device = &cfg.Devices[i]
				break
			}
		}
		if device == nil {
			return false, errors.New("the device is not configured anymore; pair it again first")
		}
		if device.Untrusted != req.ExpectedUntrusted {
			return false, errors.New("the device trust changed since the folder list was reviewed; review it again before sharing")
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
			if pickedErr != nil || !pickedInfo.IsDir() {
				return false, errors.New("the picked directory does not exist anymore")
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
				return false, errors.New("the picked path is bound to more than one configured folder; share it through the existing row instead")
			}
		} else {
			for i := range cfg.Folders {
				if cfg.Folders[i].ID == req.FolderID {
					folderIndex = i
					break
				}
			}
			if folderIndex < 0 {
				return false, errors.New("the folder is not configured anymore")
			}
			if cfg.Folders[folderIndex].Path != req.ExpectedPath {
				return false, errors.New("the folder path changed since it was selected; review it again before sharing")
			}
		}
		if folderIndex >= 0 {
			folder := cfg.Folders[folderIndex].Copy()
			password, err := membershipPassword(folder.Type)
			if err != nil {
				return false, err
			}
			shared := false
			for _, entry := range folder.Devices {
				if entry.DeviceID == id {
					shared = true
					break
				}
			}
			if shared {
				response = rooSyncShareResponse{ID: folder.ID, Path: cfg.Folders[folderIndex].Path}
				return false, nil
			}
			folder.Devices = append(folder.Devices, config.FolderDeviceConfiguration{
				DeviceID:           id,
				EncryptionPassword: password,
			})
			cfg.Folders[folderIndex] = folder
			response = rooSyncShareResponse{ID: folder.ID, Path: cfg.Folders[folderIndex].Path}
			return true, nil
		}
		created := cfg.Defaults.Folder.Copy()
		password, err := membershipPassword(created.Type)
		if err != nil {
			return false, err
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
		return true, nil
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

type rooSyncShareBatchRequest struct {
	DeviceID          string                  `json:"deviceID"`
	ExpectedUntrusted bool                    `json:"expectedUntrusted"`
	Items             []rooSyncShareBatchItem `json:"items"`
}

type rooSyncShareBatchItem struct {
	FolderID           string `json:"folderID"`
	ExpectedPath       string `json:"expectedPath"`
	PickedPath         string `json:"pickedPath"`
	EncryptionPassword string `json:"encryptionPassword"`
}

type rooSyncShareBatchResult struct {
	ID    string `json:"id"`
	Path  string `json:"path"`
	OK    bool   `json:"ok"`
	Error string `json:"error"`
}

func (c *configMuxBuilder) postRooSyncShareBatch(w http.ResponseWriter, r *http.Request) {
	var req rooSyncShareBatchRequest
	if !readRooSyncBodyLimit(w, r, &req, 256<<10) {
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
	if len(req.Items) == 0 {
		http.Error(w, "the batch must contain at least one item", http.StatusBadRequest)
		return
	}
	pickedInfos := make([]os.FileInfo, len(req.Items))
	pickedErrs := make([]error, len(req.Items))
	for i, item := range req.Items {
		if item.PickedPath != "" && filepath.IsAbs(item.PickedPath) {
			pickedInfos[i], pickedErrs[i] = os.Stat(item.PickedPath)
		}
	}
	results := make([]rooSyncShareBatchResult, len(req.Items))
	mutated := false
	var fatalErr error
	waiter, err := c.cfg.Modify(func(cfg *config.Configuration) {
		var device *config.DeviceConfiguration
		for i := range cfg.Devices {
			if cfg.Devices[i].DeviceID == id {
				device = &cfg.Devices[i]
				break
			}
		}
		if device == nil {
			fatalErr = errors.New("the device is not configured anymore; pair it again first")
			return
		}
		if device.Untrusted != req.ExpectedUntrusted {
			fatalErr = errors.New("the device trust changed since the folder list was reviewed; review it again before sharing")
			return
		}
		for idx, item := range req.Items {
			result := rooSyncShareBatchResult{}
			byPicked := item.PickedPath != ""
			byKnown := item.FolderID != "" || item.ExpectedPath != ""
			switch {
			case byPicked == byKnown:
				result.Error = "pass exactly one of a picked path or a known folder ID with its expected path"
			case byKnown && (item.FolderID == "" || item.ExpectedPath == ""):
				result.Error = "a known folder share needs both the folder ID and its expected path"
			case byPicked && !filepath.IsAbs(item.PickedPath):
				result.Error = "the picked path must be absolute"
			}
			if result.Error != "" {
				results[idx] = result
				continue
			}
			membershipPassword := func(folderType config.FolderType) (string, error) {
				if device.Untrusted && folderType != config.FolderTypeReceiveEncrypted {
					if item.EncryptionPassword == "" {
						return "", errors.New("the device is untrusted, so this folder can only be shared encrypted with a password")
					}
					return item.EncryptionPassword, nil
				}
				if item.EncryptionPassword != "" {
					return "", errors.New("this share no longer needs encryption; refusing to fall back to plaintext, review the device and try again")
				}
				return "", nil
			}
			folderIndex := -1
			if byPicked {
				if pickedErrs[idx] != nil || !pickedInfos[idx].IsDir() {
					result.Error = "the picked directory does not exist anymore"
					results[idx] = result
					continue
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
					if os.SameFile(pickedInfos[idx], resolvedInfo) {
						matches++
						folderIndex = i
					}
				}
				if matches > 1 {
					result.Error = "the picked path is bound to more than one configured folder; share it through the existing row instead"
					results[idx] = result
					continue
				}
			} else {
				for i := range cfg.Folders {
					if cfg.Folders[i].ID == item.FolderID {
						folderIndex = i
						break
					}
				}
				if folderIndex < 0 {
					result.Error = "the folder is not configured anymore"
					results[idx] = result
					continue
				}
				if cfg.Folders[folderIndex].Path != item.ExpectedPath {
					result.Error = "the folder path changed since it was selected; review it again before sharing"
					results[idx] = result
					continue
				}
			}
			if folderIndex >= 0 {
				folder := cfg.Folders[folderIndex].Copy()
				password, err := membershipPassword(folder.Type)
				if err != nil {
					result.Error = err.Error()
					results[idx] = result
					continue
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
					mutated = true
				}
				result.ID = folder.ID
				result.Path = cfg.Folders[folderIndex].Path
				result.OK = true
				results[idx] = result
				continue
			}
			created := cfg.Defaults.Folder.Copy()
			password, err := membershipPassword(created.Type)
			if err != nil {
				result.Error = err.Error()
				results[idx] = result
				continue
			}
			created.ID = newRooSyncFolderID(cfg)
			created.Label = filepath.Base(filepath.Clean(item.PickedPath))
			created.Path = filepath.Clean(item.PickedPath)
			created.Devices = []config.FolderDeviceConfiguration{{
				DeviceID:           id,
				EncryptionPassword: password,
			}}
			cfg.Folders = append(cfg.Folders, created)
			mutated = true
			result.ID = created.ID
			result.Path = created.Path
			result.OK = true
			results[idx] = result
		}
	})
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	if fatalErr != nil {
		http.Error(w, fatalErr.Error(), http.StatusConflict)
		return
	}
	waiter.Wait()
	if mutated {
		if err := c.cfg.Save(); err != nil {
			slog.Error("Failed to save config", slogutil.Error(err))
			http.Error(w, "the configuration changed in memory but could not be saved to disk; check the daemon state before retrying", http.StatusInternalServerError)
			return
		}
	}
	for idx := range results {
		if !results[idx].OK {
			continue
		}
		stored, storedOk := c.cfg.Folder(results[idx].ID)
		if !storedOk || stored.Path != results[idx].Path {
			results[idx].OK = false
			results[idx].Error = "the stored folder drifts from the requested share; the configuration state is inconsistent"
			continue
		}
		memberships := 0
		passwordMatches := false
		for _, entry := range stored.Devices {
			if entry.DeviceID == id {
				memberships++
				if req.Items[idx].EncryptionPassword != "" {
					passwordMatches = subtleConstantCompare(entry.EncryptionPassword, req.Items[idx].EncryptionPassword)
				}
			}
		}
		if memberships != 1 {
			results[idx].OK = false
			results[idx].Error = "the stored folder membership count drifts from the requested share; the configuration state is inconsistent"
			continue
		}
		if req.Items[idx].EncryptionPassword != "" && !passwordMatches {
			results[idx].OK = false
			results[idx].Error = "the stored encryption does not match the requested share; the configuration state is inconsistent"
		}
	}
	sendJSON(w, results)
}
