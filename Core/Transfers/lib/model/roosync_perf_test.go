package model

import (
	"errors"
	"fmt"
	"iter"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/syncthing/syncthing/internal/db"
	"github.com/syncthing/syncthing/internal/db/sqlite"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/protocol"
)

type rooOrderMockDB struct {
	db.DB
	gen         atomic.Uint64
	needCalls   atomic.Int32
	metaCalls   atomic.Int32
	needFiles   int
	seq         int64
	bumpAtStage int
	bumpBudget  int
}

func (d *rooOrderMockDB) RooFolderWriteGen(_ string) uint64 { return d.gen.Load() }

func (d *rooOrderMockDB) maybeBump(stage int) {
	if d.bumpAtStage == stage && d.bumpBudget > 0 {
		d.bumpBudget--
		d.needFiles++
		d.seq++
		d.gen.Add(1)
	}
}

func (d *rooOrderMockDB) CountNeed(_ string, _ protocol.DeviceID) (db.Counts, error) {
	d.needCalls.Add(1)
	out := db.Counts{Files: d.needFiles, Bytes: int64(d.needFiles * 100)}
	d.maybeBump(1)
	return out, nil
}

func (d *rooOrderMockDB) GetDeviceSequence(_ string, _ protocol.DeviceID) (int64, error) {
	out := d.seq
	d.maybeBump(2)
	return out, nil
}

func (d *rooOrderMockDB) CountGlobal(_ string) (db.Counts, error) {
	d.maybeBump(3)
	return db.Counts{Files: 10, Bytes: 1000}, nil
}

func (d *rooOrderMockDB) RooGetGlobalFileMeta(_, file string) (db.FileMetadata, bool, error) {
	d.metaCalls.Add(1)
	return db.FileMetadata{Name: file, Size: 512, Type: protocol.FileInfoTypeFile}, true, nil
}

func (d *rooOrderMockDB) RooAllNeededGlobalFileMetas(_ string, _ protocol.DeviceID, _ config.PullOrder, _, _ int) (iter.Seq[db.FileMetadata], func() error) {
	d.metaCalls.Add(1)
	return func(yield func(db.FileMetadata) bool) {
		yield(db.FileMetadata{Name: "fast.bin", Size: 2048, Type: protocol.FileInfoTypeFile})
	}, func() error { return nil }
}

func TestRooCompletionSnapshotOrders(t *testing.T) {
	peer := protocol.DeviceID{1, 2, 3}
	for _, stage := range []int{0, 1, 2, 3} {
		for _, bumps := range []int{1, 3} {
			if stage == 0 && bumps > 1 {
				continue
			}
			mock := &rooOrderMockDB{needFiles: 2, seq: 10, bumpAtStage: stage, bumpBudget: bumps}
			mock.gen.Store(1)
			wrapped := db.MetricsWrap(mock)
			m := &model{
				sdb:                wrapped,
				cfg:                config.Wrap("/dev/null", config.Configuration{}, protocol.LocalDeviceID, nil),
				folderCfgs:         map[string]config.FolderConfiguration{"docs": {ID: "docs"}},
				folderRunners:      newServiceMap[string, service](nil),
				rooCompletionCache: make(map[rooCompletionKey]rooCompletionEntry),
			}
			need, seq, _, err := m.rooCachedCompletionData("docs", peer)
			if stage > 0 && bumps >= 3 {
				if !errors.Is(err, errRooCompletionConcurrentWrite) {
					t.Fatalf("stage=%d bumps=%d: expected concurrent write error, got %v", stage, bumps, err)
				}
				continue
			}
			if err != nil {
				t.Fatalf("stage=%d bumps=%d: unexpected error %v", stage, bumps, err)
			}
			if need.Files != mock.needFiles || seq != mock.seq {
				t.Fatalf("stage=%d bumps=%d: inconsistent tuple need=%d/%d seq=%d/%d", stage, bumps, need.Files, mock.needFiles, seq, mock.seq)
			}
			callsBefore := mock.needCalls.Load()
			need2, seq2, _, err := m.rooCachedCompletionData("docs", peer)
			if err != nil || need2 != need || seq2 != seq || mock.needCalls.Load() != callsBefore {
				t.Fatalf("stage=%d: expected MetricsWrap cache hit", stage)
			}
			_, _, rest, err := m.RooNeedFolderFileMetas("docs", 1, 10)
			if err != nil || len(rest) != 1 || mock.metaCalls.Load() != 1 {
				t.Fatalf("stage=%d: expected MetricsWrap metadata fast path, rest=%+v err=%v", stage, rest, err)
			}
		}
	}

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
	observedIntermediate := false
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
	observedIntermediate = true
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
	if !observedIntermediate {
		t.Fatal("expected reader to observe an intermediate committed sequence")
	}
	if errVal := writeErr.Load(); errVal != nil {
		t.Fatal(errVal)
	}
	finalNeed, finalSeq, finalGlob, err := m.rooCachedCompletionData("f2", peer)
	if err != nil || finalNeed.Files != 0 || finalSeq != totalFiles || finalGlob.Files != totalFiles {
		t.Fatalf("post-race cache state stale: need=%+v seq=%d glob=%+v err=%v", finalNeed, finalSeq, finalGlob, err)
	}
}
