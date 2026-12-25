package db

import (
	"iter"

	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/protocol"
)

type RooDB interface {
	RooFolderWriteGen(folder string) uint64
	RooCompletionSnapshot(folder string, device protocol.DeviceID) (Counts, int64, Counts, uint64, error)
	RooAllNeededGlobalFileMetas(folder string, device protocol.DeviceID, order config.PullOrder, limit, offset int) (iter.Seq[FileMetadata], func() error)
	RooGetGlobalFileMeta(folder, file string) (FileMetadata, bool, error)
}

func (m metricsDB) RooFolderWriteGen(folder string) uint64 {
	return m.DB.(RooDB).RooFolderWriteGen(folder)
}

func (m metricsDB) RooCompletionSnapshot(folder string, device protocol.DeviceID) (Counts, int64, Counts, uint64, error) {
	defer m.account(folder, "RooCompletionSnapshot")()
	return m.DB.(RooDB).RooCompletionSnapshot(folder, device)
}

func (m metricsDB) RooGetGlobalFileMeta(folder, file string) (FileMetadata, bool, error) {
	defer m.account(folder, "RooGetGlobalFileMeta")()
	return m.DB.(RooDB).RooGetGlobalFileMeta(folder, file)
}

func (m metricsDB) RooAllNeededGlobalFileMetas(folder string, device protocol.DeviceID, order config.PullOrder, limit, offset int) (iter.Seq[FileMetadata], func() error) {
	defer m.account(folder, "RooAllNeededGlobalFileMetas")()
	return m.DB.(RooDB).RooAllNeededGlobalFileMetas(folder, device, order, limit, offset)
}
