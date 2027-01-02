package sqlite

import (
	"testing"
	"time"

	"github.com/syncthing/syncthing/lib/protocol"
)

func TestRooCheckpointDoesNotWaitForReaders(t *testing.T) {
	sdb, err := Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer sdb.Close()
	if err := sdb.Update(folderID, protocol.LocalDeviceID, []protocol.FileInfo{genFile("a", 1, 0), genFile("b", 1, 0)}); err != nil {
		t.Fatal(err)
	}
	fdb, err := sdb.getFolderDB(folderID, false)
	if err != nil {
		t.Fatal(err)
	}

	files, errFn := sdb.AllLocalFiles(folderID, protocol.LocalDeviceID)
	for range files {
		fdb.updatePoints = updatePointsThreshold
		start := time.Now()
		if err := sdb.Update(folderID, protocol.LocalDeviceID, []protocol.FileInfo{genFile("c", 1, 0)}); err != nil {
			t.Fatal(err)
		}
		if took := time.Since(start); took > 2*time.Second {
			t.Fatalf("an update waited %v for a reader", took)
		}
		var timeout int
		if err := fdb.sql.Get(&timeout, `PRAGMA busy_timeout`); err != nil || timeout != 5000 {
			t.Fatalf("the shared connection was left with a busy timeout of %d (%v)", timeout, err)
		}
		break
	}
	if err := errFn(); err != nil {
		t.Fatal(err)
	}
	if _, ok, err := sdb.GetDeviceFile(folderID, protocol.LocalDeviceID, "c"); err != nil || !ok {
		t.Fatalf("the update made during the read is missing: %v", err)
	}
}
