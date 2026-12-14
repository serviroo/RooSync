package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"

	"github.com/syncthing/syncthing/internal/db"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/fs"
	"github.com/syncthing/syncthing/lib/protocol"
	"golang.org/x/text/unicode/norm"
)

type rooNewOffer struct {
	FolderID string            `json:"folderID"`
	DeviceID protocol.DeviceID `json:"deviceID"`
	Label    string            `json:"label"`
	Base     string            `json:"base"`
}

func (s *service) postRooNewOffer(w http.ResponseWriter, r *http.Request) {
	var req rooNewOffer
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 32<<10))
	if err != nil || json.Unmarshal(body, &req) != nil ||
		strings.TrimSpace(req.FolderID) == "" || req.DeviceID == protocol.EmptyDeviceID ||
		req.DeviceID == s.id {
		http.Error(w, "Invalid folder offer.", http.StatusBadRequest)
		return
	}
	var rejected error
	waiter, err := s.cfg.Modify(func(cfg *config.Configuration) {
		offers, err := s.model.PendingFolders(protocol.EmptyDeviceID)
		if err != nil {
			rejected = err
			return
		}
		rejected = req.create(cfg, offers)
	})
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	if rejected != nil {
		http.Error(w, rejected.Error(), http.StatusConflict)
		return
	}
	waiter.Wait()
	if err := s.cfg.Save(); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (req rooNewOffer) create(cfg *config.Configuration, offers map[string]db.PendingFolder) error {
	offer, ok := offers[req.FolderID].OfferedBy[req.DeviceID]
	if !ok || offer.Label != req.Label {
		return errors.New("This folder offer changed. Review the pending shares again.")
	}
	seen := make(map[string]bool, len(offers))
	for id := range offers {
		key := norm.NFC.String(id)
		if seen[key] {
			return errors.New("Folder IDs differ only by Unicode normalization.")
		}
		seen[key] = true
	}
	peer, _, ok := cfg.Device(req.DeviceID)
	if !ok {
		return errors.New("The offering device is no longer paired.")
	}
	folder := cfg.Defaults.Folder.Copy()
	if peer.Untrusted && folder.Type != config.FolderTypeReceiveEncrypted {
		return errors.New("Choose an encrypted folder for this untrusted device.")
	}
	if folder.FilesystemType != config.FilesystemTypeBasic {
		return errors.New("Select a local folder for this offer.")
	}
	folder.ID = req.FolderID
	folder.Label = strings.TrimSpace(offer.Label)
	if folder.Label == "" {
		folder.Label = folder.ID
	}
	folder.Devices = []config.FolderDeviceConfiguration{{DeviceID: req.DeviceID}}
	base := req.Base
	if base == "" {
		base = folder.Path
		if base == "" {
			base = "~"
		}
	}
	storedBase := filepath.Clean(base)
	if !filepath.IsAbs(storedBase) && storedBase != "~" && !strings.HasPrefix(storedBase, "~"+string(filepath.Separator)) {
		return errors.New("Select an absolute default folder location.")
	}
	expandedBase, err := fs.ExpandTilde(storedBase)
	if err != nil || !filepath.IsAbs(expandedBase) {
		return errors.New("Select an absolute default folder location.")
	}
	expandedBase = filepath.Clean(expandedBase)
	if req.Base != "" {
		if fi, err := os.Lstat(expandedBase); err == nil && fi.Mode()&os.ModeSymlink != 0 {
			return errors.New("Choose a local folder location.")
		}
	}
	folder.Path, err = rooOfferDirectory(expandedBase, storedBase, folder.ID, folder.Label, cfg.Folders)
	if err != nil {
		return err
	}
	cfg.Folders = append(cfg.Folders, folder)
	return nil
}

func rooOfferPathKey(path string) (string, error) {
	path = filepath.Clean(path)
	if !filepath.IsAbs(path) {
		return "", errors.New("Cannot resolve a sync folder location.")
	}
	for p := path; ; p = filepath.Dir(p) {
		_, err := os.Lstat(p)
		if os.IsNotExist(err) && filepath.Dir(p) != p {
			continue
		}
		if err != nil {
			return "", err
		}
		resolved, err := filepath.EvalSymlinks(p)
		if err != nil {
			return "", err
		}
		tail, err := filepath.Rel(p, path)
		if err != nil {
			return "", err
		}
		return fs.UnicodeLowercaseNormalized(filepath.Join(resolved, tail)), nil
	}
}

func rooOfferDirectory(base, storedBase, id, label string, configured []config.FolderConfiguration) (string, error) {
	root, err := rooOfferPathKey(base)
	if err != nil {
		return "", err
	}
	reserved := make(map[string]bool)
	key := norm.NFC.String(id)
	for _, folder := range configured {
		if norm.NFC.String(folder.ID) == key {
			return "", errors.New("This folder is already configured. Review the offer again.")
		}
		if folder.FilesystemType != config.FilesystemTypeBasic {
			continue
		}
		other, err := rooOfferPathKey(folder.Filesystem().URI())
		if err != nil {
			return "", err
		}
		if other == root || fs.IsParent(root, other) {
			return "", errors.New("Choose a location outside your synced folders.")
		}
		if fs.IsParent(other, root) {
			rel, err := filepath.Rel(root, other)
			if err != nil {
				return "", err
			}
			child, _, _ := strings.Cut(rel, string(filepath.Separator))
			reserved[child] = true
		}
	}
	if err := os.MkdirAll(base, 0o700); err != nil {
		return "", err
	}
	name := strings.Trim(fs.SanitizePath(label), ". ")
	if name == "" {
		name = "Shared folder"
	}
	for n := 1; ; n++ {
		leaf := name
		if n > 1 {
			leaf = fmt.Sprintf("%s (%d)", name, n)
		}
		if !filepath.IsLocal(leaf) || filepath.Base(leaf) != leaf {
			return "", errors.New("Choose a valid folder name.")
		}
		if reserved[fs.UnicodeLowercaseNormalized(leaf)] {
			continue
		}
		path := filepath.Join(base, leaf)
		if err := os.Mkdir(path, 0o700); os.IsExist(err) {
			continue
		} else if err != nil {
			return "", err
		}
		return filepath.Join(storedBase, leaf), nil
	}
}
