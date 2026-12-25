package model

import (
	"github.com/syncthing/syncthing/internal/db"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/protocol"
)

type rooCompletionKey struct {
	folder string
	device protocol.DeviceID
}

type rooCompletionEntry struct {
	gen  uint64
	need db.Counts
	seq  int64
	glob db.Counts
}

type RooNeedFileMeta struct {
	Name    string
	Size    int64
	Type    protocol.FileInfoType
	Deleted bool
}

func (m *model) rooCachedCompletionData(folder string, device protocol.DeviceID) (db.Counts, int64, db.Counts, error) {
	sdb := m.sdb.(db.RooDB)
	if gen := sdb.RooFolderWriteGen(folder); gen != 0 {
		key := rooCompletionKey{folder: folder, device: device}
		m.rooCompletionMut.RLock()
		entry, ok := m.rooCompletionCache[key]
		m.rooCompletionMut.RUnlock()
		if ok && entry.gen == gen {
			return entry.need, entry.seq, entry.glob, nil
		}
	}

	need, seq, glob, gen, err := sdb.RooCompletionSnapshot(folder, device)
	if err != nil {
		return db.Counts{}, 0, db.Counts{}, err
	}
	if gen != 0 {
		m.rooStoreCompletionCache(folder, device, gen, need, seq, glob)
	}
	return need, seq, glob, nil
}

func (m *model) rooStoreCompletionCache(folder string, device protocol.DeviceID, gen uint64, need db.Counts, seq int64, glob db.Counts) {
	key := rooCompletionKey{folder: folder, device: device}
	m.rooCompletionMut.Lock()
	if len(m.rooCompletionCache) >= 512 {
		clear(m.rooCompletionCache)
	}
	m.rooCompletionCache[key] = rooCompletionEntry{
		gen:  gen,
		need: need,
		seq:  seq,
		glob: glob,
	}
	m.rooCompletionMut.Unlock()
}

func (m *model) rooInvalidateCompletionCache(folder string) {
	m.rooCompletionMut.Lock()
	for key := range m.rooCompletionCache {
		if key.folder == folder {
			delete(m.rooCompletionCache, key)
		}
	}
	m.rooCompletionMut.Unlock()
}

func (m *model) RooNeedFolderFileMetas(folder string, page, perpage int) ([]RooNeedFileMeta, []RooNeedFileMeta, []RooNeedFileMeta, error) {
	m.mut.RLock()
	runner, runnerOk := m.folderRunners.Get(folder)
	cfg, cfgOK := m.folderCfgs[folder]
	m.mut.RUnlock()
	if !cfgOK {
		return nil, nil, nil, ErrFolderMissing
	}

	sdb := m.sdb.(db.RooDB)
	var progress, queued, rest []RooNeedFileMeta
	var seen map[string]struct{}
	p := newPager(page, perpage)

	if runnerOk {
		progressNames, queuedNames, skipped := runner.Jobs(page, perpage)
		progress = make([]RooNeedFileMeta, len(progressNames))
		queued = make([]RooNeedFileMeta, len(queuedNames))
		seen = make(map[string]struct{}, len(progressNames)+len(queuedNames))

		for i, name := range progressNames {
			if f, found, err := sdb.RooGetGlobalFileMeta(folder, name); err == nil && found {
				progress[i] = RooNeedFileMeta{Name: f.Name, Size: f.Size, Type: f.Type, Deleted: f.Deleted}
				seen[name] = struct{}{}
			}
		}
		for i, name := range queuedNames {
			if f, found, err := sdb.RooGetGlobalFileMeta(folder, name); err == nil && found {
				queued[i] = RooNeedFileMeta{Name: f.Name, Size: f.Size, Type: f.Type, Deleted: f.Deleted}
				seen[name] = struct{}{}
			}
		}

		p.get -= len(seen)
		if p.get == 0 {
			return progress, queued, nil, nil
		}
		p.toSkip -= skipped
	}

	if p.get > 0 {
		rest = make([]RooNeedFileMeta, 0, p.get)
		order := cfg.Order
		if current, found := m.cfg.Folder(folder); found {
			order = current.Order
		}
		if order == config.PullOrderRandom {
			order = config.PullOrderAlphabetic
		}
		limit := 0
		if !cfg.IgnoreDelete {
			limit = p.toSkip + p.get + len(seen)
		}
		it, errFn := sdb.RooAllNeededGlobalFileMetas(folder, protocol.LocalDeviceID, order, limit, 0)
		for f := range it {
			if cfg.IgnoreDelete && f.Deleted {
				continue
			}
			if p.skip() {
				continue
			}
			if _, exists := seen[f.Name]; !exists {
				rest = append(rest, RooNeedFileMeta{Name: f.Name, Size: f.Size, Type: f.Type, Deleted: f.Deleted})
				p.get--
			}
			if p.get == 0 {
				break
			}
		}
		if err := errFn(); err != nil {
			return nil, nil, nil, err
		}
	}

	return progress, queued, rest, nil
}

func (m *model) RooRemoteNeedFolderFileMetas(folder string, device protocol.DeviceID, page, perpage int) ([]RooNeedFileMeta, error) {
	m.mut.RLock()
	_, cfgOK := m.folderCfgs[folder]
	m.mut.RUnlock()
	if !cfgOK {
		return nil, ErrFolderMissing
	}

	it, errFn := m.sdb.(db.RooDB).RooAllNeededGlobalFileMetas(folder, device, config.PullOrderAlphabetic, perpage, (page-1)*perpage)
	files := make([]RooNeedFileMeta, 0, max(0, perpage))
	for f := range it {
		files = append(files, RooNeedFileMeta{Name: f.Name, Size: f.Size, Type: f.Type, Deleted: f.Deleted})
	}
	return files, errFn()
}
