package model

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/syncthing/syncthing/lib/build"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/fs"
	"github.com/syncthing/syncthing/lib/ignore"
	"github.com/syncthing/syncthing/lib/osutil"
	"github.com/syncthing/syncthing/lib/protocol"
)

const RooDataSaverLargeFileSize int64 = 10 << 20

var errRooDataSaverDeferred = errors.New("large file deferred on metered network")

func (m *model) RooNetwork(metered bool) {
	m.mut.Lock()
	wasMetered := m.rooNetworkMetered
	m.rooNetworkMetered = metered
	m.mut.Unlock()

	if wasMetered && !metered {
		m.mut.RLock()
		peers := make(deviceIDSet)
		_ = m.folderRunners.Each(func(folder string, runner service) error {
			if cfg, ok := m.folderCfgs[folder]; ok && cfg.RooDataSaver {
				runner.SchedulePull()
				peers.add(cfg.DeviceIDs())
			}
			return nil
		})
		m.mut.RUnlock()
		m.sendClusterConfig(peers.AsSlice())
	}
}

func (m *model) RooNetworkMetered() bool {
	m.mut.RLock()
	defer m.mut.RUnlock()
	return m.rooNetworkMetered
}

func (m *model) RooDataSaverActive(folder string) bool {
	cfg, ok := m.cfg.Folder(folder)
	if !ok || !cfg.RooDataSaver {
		return false
	}
	return m.RooNetworkMetered()
}

func (m *model) rooDataSaverDefers(folder string, size int64) bool {
	return size > RooDataSaverLargeFileSize && m.RooDataSaverActive(folder)
}

func (m *model) RooIndexCurrent(device protocol.DeviceID, folder string, sequence int64) bool {
	m.mut.RLock()
	devices, ok := m.rooAnnouncements[device]
	if !ok {
		m.mut.RUnlock()
		return false
	}
	announcement, ok := devices[folder]
	state := m.remoteFolderStates[device][folder]
	m.mut.RUnlock()
	if !ok || state != remoteFolderValid || announcement.remote.IndexID == 0 {
		return false
	}
	indexID, err := m.sdb.GetIndexID(folder, device)
	return err == nil && indexID == announcement.remote.IndexID && sequence >= announcement.remote.MaxSequence
}

func (m *model) RooScheduleScan(folder string) error {
	m.mut.RLock()
	err := m.checkFolderRunningRLocked(folder)
	runner, ok := m.folderRunners.Get(folder)
	m.mut.RUnlock()
	if err != nil {
		return err
	}
	if !ok {
		return ErrFolderNotRunning
	}
	runner.ScheduleScan()
	runner.SchedulePull()
	return nil
}

func (m *model) RooScheduleScanAll() {
	m.mut.RLock()
	runners := make([]service, 0, len(m.folderCfgs))
	_ = m.folderRunners.Each(func(_ string, runner service) error {
		runners = append(runners, runner)
		return nil
	})
	m.mut.RUnlock()
	for _, runner := range runners {
		runner.ScheduleScan()
		runner.SchedulePull()
	}
}

func (f *folder) rooScanWriter() (protocol.ShortID, error) {
	if f.Type != config.FolderTypeSendReceive && f.Type != config.FolderTypeSendOnly {
		return f.shortID, nil
	}
	id, err := f.db.GetIndexID(f.folderID, protocol.LocalDeviceID)
	if err != nil {
		return 0, err
	}
	digest := sha256.Sum256(binary.BigEndian.AppendUint64(f.model.id[:], uint64(id)))
	writer := protocol.ShortID(binary.BigEndian.Uint64(digest[:]))
	for _, candidate := range []protocol.ShortID{protocol.ShortID(id), writer, ^writer} {
		switch candidate {
		case 0, 1, protocol.LocalDeviceID.Short(), protocol.GlobalDeviceID.Short(), f.shortID:
			return 0, errors.New("reserved folder index writer")
		}
		for _, device := range f.Devices {
			if candidate == device.DeviceID.Short() {
				return 0, errors.New("folder index writer collides with device")
			}
		}
	}
	return writer, nil
}

func (b *scanBatch) rooDelete(file *protocol.FileInfo) {
	file.SetDeleted(b.writer)
	file.ModifiedBy = b.f.shortID
}

func rooUsesIndexWriter(file protocol.FileInfo) bool {
	return file.ModifiedBy != 0 && !file.Version.IsEmpty() && file.Version.Counter(file.ModifiedBy) == 0
}

func (b *scanBatch) rooScanVersion(file *protocol.FileInfo) error {
	file.ModifiedBy = b.f.shortID
	if b.writer == b.f.shortID || len(file.BlocksHash) == 0 || !bytes.Equal(file.BlocksHash, file.PreviousBlocksHash) {
		return nil
	}
	previous, ok, err := b.f.db.GetDeviceFile(b.f.folderID, protocol.LocalDeviceID, file.Name)
	if err != nil {
		return err
	}
	if ok && !previous.IsInvalid() && !previous.Version.IsEmpty() && bytes.Equal(previous.BlocksHash, file.BlocksHash) {
		file.Version = previous.Version.Update(^b.writer)
	}
	return nil
}

func (f *sendReceiveFolder) rooInConflict(file, current protocol.FileInfo) bool {
	if f.Type != config.FolderTypeSendReceive || file.Version.GreaterEqual(current.Version) {
		return file.InConflictWith(current)
	}
	if len(file.BlocksHash) == 0 || len(current.BlocksHash) == 0 || !bytes.Equal(current.PreviousBlocksHash, current.BlocksHash) {
		return true
	}
	writer, err := f.rooScanWriter()
	if err != nil || current.Version.Counter(^writer) == 0 {
		return true
	}
	base := current.Version.Copy()
	base.Counters = slices.DeleteFunc(base.Counters, func(c protocol.Counter) bool { return c.ID == ^writer })
	return base.IsEmpty() || !file.Version.GreaterEqual(base)
}

var errRooConflictTarget = errors.New("cannot complete conflicting rename")
var rooConflictStamp = regexp.MustCompile(`^[0-9]{8}-[0-9]{6}(-([A-Z2-7]{7}(-[0-9a-f]{16})?|[0-9a-f]{16}))?$`)

func (m *model) RooCheckConflictCandidate(folder, root, name string) (int64, error) {
	m.mut.RLock()
	cfg, ok := m.folderCfgs[folder]
	matcher := m.folderIgnores[folder]
	err := m.checkFolderRunningRLocked(folder)
	m.mut.RUnlock()
	if err != nil {
		return 0, err
	}
	if !ok || matcher == nil || root == "" {
		return 0, ErrFolderNotRunning
	}
	disk := cfg.Filesystem(fs.NewMtimeOption(m.sdb, folder))
	if filepath.Clean(cfg.Path) != filepath.Clean(root) && filepath.Clean(disk.URI()) != filepath.Clean(root) {
		return 0, errors.New("folder changed; reopen it before resolving conflicts")
	}
	name = filepath.FromSlash(name)
	if err := rooCheckConflictPath(disk, matcher, name); err != nil {
		return 0, err
	}
	if err := osutil.TraversesSymlink(disk, filepath.Dir(name)); err != nil {
		return 0, err
	}
	var avoid []time.Time
	if info, err := disk.Lstat(name); err == nil {
		avoid = append(avoid, info.ModTime())
	} else if !fs.IsNotExist(err) {
		return 0, err
	}
	if indexed, ok, err := m.sdb.GetDeviceFile(folder, protocol.LocalDeviceID, name); err != nil {
		return 0, err
	} else if ok && !indexed.IsDeleted() {
		avoid = append(avoid, indexed.ModTime())
	}
	if len(avoid) == 0 {
		return 0, nil
	}
	ondisk, _ := m.sdb.GetMtime(folder, name)
	avoid = append(avoid, ondisk)
	slices.SortFunc(avoid, time.Time.Compare)
	stamp := time.Now().Truncate(2 * time.Second)
	window := cfg.ModTimeWindow()
	for _, previous := range avoid {
		if protocol.ModTimeEqual(stamp, previous, window) {
			stamp = previous.Add(window).Truncate(2 * time.Second).Add(2 * time.Second)
		}
	}
	if slices.ContainsFunc(avoid, func(t time.Time) bool { return protocol.ModTimeEqual(stamp, t, window) }) {
		return 0, errors.New("cannot choose a distinct modification time")
	}
	return stamp.Unix(), nil
}

func rooCheckConflictPath(disk fs.Filesystem, active *ignore.Matcher, name string) error {
	name = filepath.FromSlash(name)
	if !utf8.ValidString(name) || !filepath.IsLocal(name) || filepath.Clean(name) != name || name == "." ||
		osutil.NativeFilename(osutil.NormalizedFilename(name)) != name {
		return errors.New("invalid or unnormalized conflict path")
	}
	if build.IsWindows {
		if err := fs.WindowsInvalidFilename(name); err != nil {
			return err
		}
	}
	current := ignore.New(disk)
	if err := current.Load(".stignore"); err != nil && !fs.IsNotExist(err) {
		return fmt.Errorf("cannot verify conflict ignore rules: %v", err)
	}
	if active.Match(name).IsIgnored() || current.Match(name).IsIgnored() {
		return fmt.Errorf("conflict copy %q is excluded from scanning; check folder ignore rules", name)
	}
	return nil
}

func rooConflictExt(base string) string {
	if base == ".syncthing" {
		return base
	}
	ext := filepath.Ext(base)
	stem := strings.TrimSuffix(base, ext)
	if stem == "" || stem == "." || stem == ".." || fs.IsInternal(strings.ToLower(stem)) || strings.HasPrefix(ext, ".sync-conflict-") {
		return ""
	}
	return ext
}

func (f *sendReceiveFolder) rooRenameConflict(name string, incoming, current protocol.FileInfo) (string, error) {
	author := incoming.ModifiedBy.String()
	if incoming.ModifiedBy == current.ModifiedBy {
		author = ""
	}
	modifier := author
	if author == "" || rooUsesIndexWriter(incoming) || rooUsesIndexWriter(current) {
		if len(current.BlocksHash) >= 8 {
			modifier = fmt.Sprintf("%s-%x", author, current.BlocksHash[:8])
		} else {
			modifier = fmt.Sprintf("%s-%016x", author, uint64(protocol.NewIndexID()))
		}
	}
	for {
		dest := conflictName(name, strings.TrimPrefix(modifier, "-"))
		if err := rooCheckConflictPath(f.mtimefs, f.ignores, dest); err != nil {
			return "", err
		}
		err := fs.RenameNoReplace(f.mtimefs, name, dest)
		if !fs.IsExist(err) {
			return dest, err
		}
		modifier = fmt.Sprintf("%s-%016x", author, uint64(protocol.NewIndexID()))
	}
}
