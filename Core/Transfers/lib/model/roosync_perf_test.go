package model

import (
	"fmt"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/syncthing/syncthing/internal/db"
	"github.com/syncthing/syncthing/internal/db/sqlite"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/protocol"
)

func TestRooCompletionSnapshotOrders(t *testing.T) {
	peer := protocol.DeviceID{1, 2, 3}
	sdb, err := sqlite.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer sdb.Close()
	v1 := protocol.Vector{Counters: []protocol.Counter{{ID: 1, Value: 1}}}
	v2 := protocol.Vector{Counters: []protocol.Counter{{ID: 1, Value: 2}}}
	wrapped := db.MetricsWrap(sdb)
	m := &model{
		sdb:                wrapped,
		cfg:                config.Wrap("/dev/null", config.Configuration{}, protocol.LocalDeviceID, nil),
		folderCfgs:         map[string]config.FolderConfiguration{"f1": {ID: "f1"}},
		folderRunners:      newServiceMap[string, service](nil),
		rooCompletionCache: make(map[rooCompletionKey]rooCompletionEntry),
	}
	if err := sdb.Update("f1", protocol.LocalDeviceID, []protocol.FileInfo{
		{Name: "a.txt", Type: protocol.FileInfoTypeFile, Size: 100, Version: v1},
	}); err != nil {
		t.Fatal(err)
	}
	need1, seq1, glob1, err := m.rooCachedCompletionData("f1", peer)
	if err != nil || need1.Files != 1 || seq1 != 0 || glob1.Files != 1 {
		t.Fatalf("sqlite initial snapshot: need=%+v seq=%d glob=%+v err=%v", need1, seq1, glob1, err)
	}
	if err := sdb.Update("f1", peer, []protocol.FileInfo{
		{Name: "a.txt", Type: protocol.FileInfoTypeFile, Size: 100, Version: v1, Sequence: 1},
		{Name: "b.txt", Type: protocol.FileInfoTypeFile, Size: 200, Version: v2, Sequence: 2},
	}); err != nil {
		t.Fatal(err)
	}
	need2, seq2, glob2, err := m.rooCachedCompletionData("f1", peer)
	if err != nil || need2.Files != 0 || seq2 != 2 || glob2.Files != 2 {
		t.Fatalf("sqlite post-update snapshot: need=%+v seq=%d glob=%+v err=%v", need2, seq2, glob2, err)
	}

	const totalFiles = 20
	localBatch := make([]protocol.FileInfo, totalFiles)
	for i := range totalFiles {
		localBatch[i] = protocol.FileInfo{
			Name:    fmt.Sprintf("c-%02d.txt", i),
			Type:    protocol.FileInfoTypeFile,
			Size:    100,
			Version: v1,
		}
	}
	if err := sdb.Update("f2", protocol.LocalDeviceID, localBatch); err != nil {
		t.Fatal(err)
	}
	m.folderCfgs["f2"] = config.FolderConfiguration{ID: "f2"}

	var wg sync.WaitGroup
	var writeErr atomic.Value
	firstCommitted := make(chan struct{})
	resumeWriter := make(chan struct{})
	writerDone := make(chan struct{})
	wg.Add(1)
	go func() {
		defer wg.Done()
		defer close(writerDone)
		for i := range totalFiles {
			if err := sdb.Update("f2", peer, []protocol.FileInfo{
				{
					Name:     fmt.Sprintf("c-%02d.txt", i),
					Type:     protocol.FileInfoTypeFile,
					Size:     100,
					Version:  v1,
					Sequence: int64(i + 1),
				},
			}); err != nil {
				writeErr.Store(err)
				if i == 0 {
					close(firstCommitted)
				}
				return
			}
			if i == 0 {
				close(firstCommitted)
				<-resumeWriter
			}
		}
	}()
	<-firstCommitted
	if errVal := writeErr.Load(); errVal != nil {
		close(resumeWriter)
		wg.Wait()
		t.Fatal(errVal)
	}
	midNeed, midSeq, midGlob, err := m.rooCachedCompletionData("f2", peer)
	if err != nil {
		close(resumeWriter)
		wg.Wait()
		t.Fatalf("intermediate sqlite snapshot failed: %v", err)
	}
	if midGlob.Files != totalFiles || midNeed.Files != totalFiles-int(midSeq) || midSeq <= 0 || midSeq >= totalFiles {
		close(resumeWriter)
		wg.Wait()
		t.Fatalf("unexpected intermediate sqlite snapshot: need=%d seq=%d glob=%d", midNeed.Files, midSeq, midGlob.Files)
	}
	close(resumeWriter)
	for {
		n, s, g, err := m.rooCachedCompletionData("f2", peer)
		if err != nil {
			t.Fatalf("concurrent sqlite snapshot failed: %v", err)
		}
		if g.Files != totalFiles || n.Files != totalFiles-int(s) {
			t.Fatalf("torn sqlite completion snapshot: need=%d seq=%d glob=%d", n.Files, s, g.Files)
		}
		select {
		case <-writerDone:
			goto doneReading
		default:
		}
	}
doneReading:
	wg.Wait()
	if errVal := writeErr.Load(); errVal != nil {
		t.Fatal(errVal)
	}
	finalNeed, finalSeq, finalGlob, err := m.rooCachedCompletionData("f2", peer)
	if err != nil || finalNeed.Files != 0 || finalSeq != totalFiles || finalGlob.Files != totalFiles {
		t.Fatalf("post-race cache state stale: need=%+v seq=%d glob=%+v err=%v", finalNeed, finalSeq, finalGlob, err)
	}
}
