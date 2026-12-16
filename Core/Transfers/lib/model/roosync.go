package model

import (
	"errors"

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
