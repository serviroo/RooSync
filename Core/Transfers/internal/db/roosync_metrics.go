package db

import (
	"iter"

	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/protocol"
)

type rooWriteGenDB interface {
	RooFolderWriteGen(folder string) uint64
}

type rooCompletionSnapshotDB interface {
	RooCompletionSnapshot(folder string, device protocol.DeviceID) (Counts, int64, Counts, uint64, bool, error)
}

type rooNeedMetaDB interface {
	RooAllNeededGlobalFileMetas(folder string, device protocol.DeviceID, order config.PullOrder, limit, offset int) (iter.Seq[FileMetadata], func() error)
	RooGetGlobalFileMeta(folder, file string) (FileMetadata, bool, error)
}

func (m metricsDB) RooFolderWriteGen(folder string) uint64 {
	if d, ok := m.DB.(rooWriteGenDB); ok {
		return d.RooFolderWriteGen(folder)
	}
	return 0
}

func (m metricsDB) RooCompletionSnapshot(folder string, device protocol.DeviceID) (Counts, int64, Counts, uint64, bool, error) {
	if d, ok := m.DB.(rooCompletionSnapshotDB); ok {
		defer m.account(folder, "RooCompletionSnapshot")()
		return d.RooCompletionSnapshot(folder, device)
	}
	return Counts{}, 0, Counts{}, 0, false, nil
}

func (m metricsDB) RooGetGlobalFileMeta(folder, file string) (FileMetadata, bool, error) {
	if d, ok := m.DB.(rooNeedMetaDB); ok {
		defer m.account(folder, "RooGetGlobalFileMeta")()
		return d.RooGetGlobalFileMeta(folder, file)
	}
	fi, ok, err := m.GetGlobalFile(folder, file)
	if err != nil || !ok {
		return FileMetadata{}, ok, err
	}
	return FileMetadata{
		Name:       fi.Name,
		Sequence:   fi.Sequence,
		ModNanos:   fi.ModifiedS*1e9 + int64(fi.ModifiedNs),
		Size:       fi.Size,
		LocalFlags: fi.LocalFlags,
		Type:       fi.Type,
		Deleted:    fi.Deleted,
	}, true, nil
}

func (m metricsDB) RooAllNeededGlobalFileMetas(folder string, device protocol.DeviceID, order config.PullOrder, limit, offset int) (iter.Seq[FileMetadata], func() error) {
	if d, ok := m.DB.(rooNeedMetaDB); ok {
		defer m.account(folder, "RooAllNeededGlobalFileMetas")()
		return d.RooAllNeededGlobalFileMetas(folder, device, order, limit, offset)
	}
	it, errFn := m.AllNeededGlobalFiles(folder, device, order, limit, offset)
	return func(yield func(FileMetadata) bool) {
		for fi := range it {
			if !yield(FileMetadata{
				Name:       fi.Name,
				Sequence:   fi.Sequence,
				ModNanos:   fi.ModifiedS*1e9 + int64(fi.ModifiedNs),
				Size:       fi.Size,
				LocalFlags: fi.LocalFlags,
				Type:       fi.Type,
				Deleted:    fi.Deleted,
			}) {
				return
			}
		}
	}, errFn
}
