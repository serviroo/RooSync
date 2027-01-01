package model

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/fs"
	"github.com/syncthing/syncthing/lib/protocol"
)

func TestRooIndexRebuild(t *testing.T) {
	for _, scenario := range []string{"equal", "ahead", "behind", "second-save", "rotated", "revert", "delete"} {
		t.Run(scenario, func(t *testing.T) {
			m, f := setupSendReceiveFolder(t)
			disk := f.Filesystem()
			scan := func(data string) protocol.FileInfo {
				writeFile(t, disk, "note", []byte(data))
				must(t, f.scanSubdirs(t.Context(), nil))
				file, ok := m.testCurrentFolderFile(f.ID, "note")
				if !ok || file.ModifiedBy != myID.Short() {
					t.Fatal("missing scan or wrong author", file)
				}
				return file
			}

			peer := scan("peer bytes")
			must(t, f.db.DropFolder(f.ID))
			if scenario == "second-save" || scenario == "rotated" {
				scan("draft")
				if scenario == "rotated" {
					must(t, f.db.DropAllIndexIDs())
				}
			}
			local := scan("unique rebuilt bytes")
			counter := local.Version.Counters[0].Value
			switch scenario {
			case "equal":
				peer.Version.Counters[0].Value = counter
			case "behind":
				peer.Version.Counters[0] = protocol.Counter{ID: myID.Short(), Value: counter - 1}
			default:
				peer.Version.Counters[0] = protocol.Counter{ID: myID.Short(), Value: counter + 20}
			}
			if scenario == "revert" || scenario == "rotated" {
				peer.PreviousBlocksHash = local.BlocksHash
			}
			if scenario == "delete" {
				peer.SetDeleted(device1.Short())
			}
			if (scenario == "second-save" || scenario == "rotated") && len(prepareFileInfoForIndex(local).PreviousBlocksHash) != 0 {
				t.Error("a peer could silently discard its independent revert as our predecessor")
			}
			peer.ModifiedS = local.ModifiedS + 1
			must(t, f.db.Update(f.ID, device1, []protocol.FileInfo{peer}))
			winner, ok, err := f.db.GetGlobalFile(f.ID, "note")
			must(t, err)
			if !ok || !winner.BlocksEqual(peer) || !winner.Version.Equal(peer.Version) {
				t.Fatalf("newer peer should win a conflict, got %v", winner)
			}
			dbUpdates := make(chan dbUpdateJob, 1)
			rescan := make(chan string, 1)
			if winner.Deleted {
				f.deleteFile(winner, dbUpdates, rescan)
				if _, err := disk.Stat("note"); !fs.IsNotExist(err) {
					t.Fatal("delete did not apply", err)
				}
			} else {
				temp := fs.TempName("note")
				writeFile(t, disk, temp, []byte("peer bytes"))
				must(t, f.performFinish(winner, local, true, temp, dbUpdates, rescan))
				must(t, equalContents(disk, "note", []byte("peer bytes")))
			}
			select {
			case name := <-rescan:
				must(t, equalContents(disk, name, []byte("unique rebuilt bytes")))
				if winner.ModifiedBy == local.ModifiedBy && strings.Contains(name, "-"+local.ModifiedBy.String()) {
					t.Fatal("same writer was given an ownership label", name)
				}
				t.Logf("peer delete=%t, conflict %s retained exact rebuilt bytes", winner.Deleted, name)
			default:
				t.Fatalf("lost rebuilt bytes, keep index generations independent: local %v peer %v", local.Version, peer.Version)
			}
		})
	}
}

func TestRooIndexRebuildCloned(t *testing.T) {
	var versions []protocol.Vector
	for i, id := range []protocol.DeviceID{myID, device1} {
		m, f := setupSendReceiveFolder(t)
		f.model.id, f.shortID = id, id.Short()
		must(t, f.db.SetIndexID(f.ID, protocol.LocalDeviceID, 0xfedcba9876543210))
		writeFile(t, f.Filesystem(), "note", []byte{byte(i)})
		must(t, f.scanSubdirs(t.Context(), nil))
		fi, ok := m.testCurrentFolderFile(f.ID, "note")
		if !ok || fi.ModifiedBy != id.Short() {
			t.Fatal("wrong author")
		}
		versions = append(versions, fi.Version)
	}
	if !versions[0].Concurrent(versions[1]) {
		t.Fatal("cloned index aliased authors", versions)
	}
}

func TestRooIndexRebuildCopies(t *testing.T) {
	const path = "a.b.md"
	m, source := setupSendReceiveFolder(t)
	source.model.id, source.shortID = device1, device1.Short()
	for _, data := range []string{"X", "new Y"} {
		writeFile(t, source.Filesystem(), path, []byte(data))
		must(t, source.scanSubdirs(t.Context(), nil))
	}
	winner, ok := m.testCurrentFolderFile(source.ID, path)
	if !ok || len(winner.PreviousBlocksHash) == 0 {
		t.Fatal("missing predecessor")
	}

	for _, tc := range []struct {
		name   string
		legacy [2]bool
	}{
		{name: "direct"},
		{name: "new-new"},
		{"old-new", [2]bool{true, false}},
		{"new-old", [2]bool{false, true}},
		{"old-old", [2]bool{true, true}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			incoming := winner
			if tc.name != "direct" {
				incoming = prepareFileInfoForIndex(winner)
			}
			var names []string
			var copies []fs.Filesystem
			for i, data := range []string{"X", "Z"} {
				m, f := setupSendReceiveFolder(t)
				if i == 1 {
					f.model.id, f.shortID = device2, device2.Short()
				}
				disk := f.Filesystem()
				writeFile(t, disk, path, []byte(data))
				must(t, f.scanSubdirs(t.Context(), nil))
				cur, ok := m.testCurrentFolderFile(f.ID, path)
				if !ok {
					t.Fatal("missing scan")
				}
				if tc.legacy[i] {
					cur.Version = protocol.Vector{}.Update(cur.ModifiedBy)
					must(t, f.updateLocalsFromScanning([]protocol.FileInfo{cur}))
				}
				incoming.ModifiedS = cur.ModifiedS + 1
				tmp := fs.TempName(path)
				writeFile(t, disk, tmp, []byte("new Y"))
				rescan := make(chan string, 1)
				synctest.Test(t, func(t *testing.T) {
					must(t, f.performFinish(incoming, cur, true, tmp, make(chan dbUpdateJob, 1), rescan))
				})
				must(t, equalContents(disk, path, []byte("new Y")))
				select {
				case name := <-rescan:
					names = append(names, name)
					copies = append(copies, disk)
					must(t, equalContents(disk, name, []byte(data)))
				default:
					t.Fatal("missing conflict", data)
				}
			}
			if names[0] == names[1] {
				t.Fatalf("X and Z have the same conflict path %q", names[0])
			}
			writeFile(t, copies[0], names[1], []byte("Z"))
			writeFile(t, copies[1], names[0], []byte("X"))
			for _, disk := range copies {
				must(t, equalContents(disk, names[0], []byte("X")))
				must(t, equalContents(disk, names[1], []byte("Z")))
			}
		})
	}
}

func TestRooIndexRebuildDisk(t *testing.T) {
	_, f := setupSendReceiveFolder(t)
	root := t.TempDir()
	disk := fs.NewFilesystem(fs.FilesystemTypeBasic, root, &fs.OptionDetectCaseConflicts{})
	f.mtimefs = disk
	f.MaxConflicts = 1
	author := device1.Short().String()
	current := protocol.FileInfo{
		ModifiedBy: myID.Short(), Version: protocol.Vector{}.Update(device1.Short()), BlocksHash: []byte("12345678"),
	}
	scan := make(chan string, 1)
	move := func(name string) error {
		return f.moveForConflict(name, protocol.FileInfo{ModifiedBy: device1.Short()}, current, scan)
	}
	for _, name := range []string{"note[12].md", "d[12]/note.md", "a.b.md", "plain", strings.Repeat("a", 198)} {
		t.Run(name, func(t *testing.T) {
			must(t, disk.MkdirAll(filepath.Dir(name), 0755))
			var adjacent []string
			if strings.Contains(name, "[12]") {
				for _, digit := range []string{"1", "2"} {
					other := conflictName(strings.Replace(name, "[12]", digit, 1), author)
					must(t, disk.MkdirAll(filepath.Dir(other), 0755))
					writeFile(t, disk, other, []byte("unrelated"))
					adjacent = append(adjacent, other)
				}
			}
			older := conflictName(name, author)
			writeFile(t, disk, older, []byte("older"))
			writeFile(t, disk, name, []byte("unique"))
			must(t, move(name))
			saved := <-scan
			must(t, equalContents(disk, saved, []byte("unique")))
			for _, other := range adjacent {
				must(t, equalContents(disk, other, []byte("unrelated")))
			}
			if _, err := disk.Stat(older); !fs.IsNotExist(err) {
				t.Fatal("wrong literal family retained", older)
			}
			must(t, move(name))
			if len(scan) != 0 {
				t.Fatal("reported nonexistent conflict")
			}
			must(t, equalContents(disk, saved, []byte("unique")))
		})
	}
	f.MaxConflicts = -1
	copyName := conflictName("again.md", author)
	writeFile(t, disk, copyName, []byte("unique loser"))
	must(t, move(copyName))
	if len(scan) != 1 {
		t.Fatal("discarded a divergent conflict copy")
	}
	must(t, equalContents(disk, <-scan, []byte("unique loser")))
	synctest.Test(t, func(t *testing.T) {
		for _, name := range []string{"occupied.md", "link.md"} {
			dest := conflictName(name, author+"-3132333435363738")
			if name == "link.md" {
				must(t, os.Symlink("missing", filepath.Join(root, dest)))
			} else {
				writeFile(t, disk, dest, []byte("first"))
			}
			writeFile(t, disk, name, []byte("second"))
			must(t, move(name))
			must(t, equalContents(disk, <-scan, []byte("second")))
			if name == "link.md" {
				if target, err := os.Readlink(filepath.Join(root, dest)); err != nil || target != "missing" {
					t.Fatal("overwrote symlink", err)
				}
			} else {
				must(t, equalContents(disk, dest, []byte("first")))
			}
		}
	})
	long := strings.Repeat("x", 230)
	writeFile(t, disk, long, []byte("unique"))
	if err := move(long); err == nil {
		t.Fatal("unexpected long-name success")
	}
	must(t, equalContents(disk, long, []byte("unique")))
}

func TestRooIndexRebuildNames(t *testing.T) {
	const old = ".sync-conflict-20261231-235959-ABCDEFG"
	for _, tc := range []struct{ stem, ext string }{
		{"", ".syncthing"},
		{"note" + old, ""},
		{"note" + old + "-fedcba9876543210", ""},
		{"one.two" + old, ".md"},
		{".env", ""},
		{".env.local", ".json"},
		{".stignore.txt", ""},
		{"draft.sync-conflict-literal", ""},
		{"a.sync-conflict-dir/notes", ".md"},
	} {
		t.Run(tc.stem+tc.ext, func(t *testing.T) {
			_, f := setupSendReceiveFolder(t)
			disk := fs.NewFilesystem(fs.FilesystemTypeBasic, t.TempDir())
			f.mtimefs = disk
			f.MaxConflicts = 2
			must(t, disk.MkdirAll(filepath.Dir(tc.stem+tc.ext), 0755))
			synctest.Test(t, func(t *testing.T) {
				incoming := protocol.FileInfo{ModifiedBy: device1.Short()}
				stamp := time.Now().Format(".sync-conflict-20060102-150405-") + incoming.ModifiedBy.String()
				scan := make(chan string, 1)
				stem := tc.stem
				writeFile(t, disk, stem+tc.ext, []byte("first"))
				for range 2 {
					name := stem + tc.ext
					first := stem + stamp + tc.ext
					older := stem + ".sync-conflict-19991231-235959" + tc.ext
					writeFile(t, disk, older, []byte("old"))
					must(t, f.moveForConflict(name, incoming, protocol.FileInfo{}, scan))
					if got := <-scan; got != first {
						t.Fatalf("saved %q, want %q for %q", got, first, name)
					}
					writeFile(t, disk, name, []byte("second"))
					must(t, f.moveForConflict(name, incoming, protocol.FileInfo{}, scan))
					other := <-scan
					if !strings.HasPrefix(other, stem+stamp+"-") || !strings.HasSuffix(other, tc.ext) {
						t.Fatalf("alternate %q would not restore %q", other, name)
					}
					must(t, f.moveForConflict(name, incoming, protocol.FileInfo{}, scan))
					if len(scan) != 0 || len(existingConflicts(name, disk)) != 2 {
						t.Fatal("wrong conflict family after retry", name)
					}
					if _, err := disk.Stat(older); !fs.IsNotExist(err) {
						t.Fatal("failed to prune older copy", older)
					}
					must(t, equalContents(disk, first, []byte("first")))
					must(t, equalContents(disk, other, []byte("second")))
					stem += stamp
				}
			})
		})
	}
}

func TestRooIndexRebuildHistory(t *testing.T) {
	for _, legacy := range []bool{false, true} {
		for _, change := range []string{"permissions", "content", "revert", "reset"} {
			t.Run(fmt.Sprintf("%t/%s", legacy, change), func(t *testing.T) {
				m, f := setupSendReceiveFolder(t)
				disk := f.Filesystem()
				f.IgnorePerms = false
				f.MaxConflicts = 1
				const old = "note.sync-conflict-20250101-010101-ABCDEFG"
				writeFile(t, disk, old, []byte("older conflict"))
				writeFile(t, disk, "note", []byte("X"))
				must(t, f.scanSubdirs(t.Context(), nil))
				base, _ := m.testCurrentFolderFile(f.ID, "note")
				if legacy {
					base.Version = protocol.Vector{}.Update(myID.Short())
					must(t, f.updateLocalsFromScanning([]protocol.FileInfo{base}))
				}
				peer, remote := setupSendReceiveFolder(t)
				remote.model.id, remote.shortID = device1, device1.Short()
				must(t, remote.updateLocalsFromPulling([]protocol.FileInfo{base}))
				writeFile(t, remote.Filesystem(), "note", []byte("new Y"))
				must(t, remote.scanSubdirs(t.Context(), nil))
				incoming, _ := peer.testCurrentFolderFile(remote.ID, "note")
				incoming = prepareFileInfoForIndex(incoming)
				switch change {
				case "reset":
					must(t, f.db.DropFolder(f.ID))
					must(t, f.scanSubdirs(t.Context(), nil))
				case "content", "revert":
					writeFile(t, disk, "note", []byte("unique"))
					must(t, f.scanSubdirs(t.Context(), nil))
					if change == "revert" {
						writeFile(t, disk, "note", []byte("X"))
						must(t, f.scanSubdirs(t.Context(), nil))
					}
				}
				for _, mode := range []fs.FileMode{0600, 0400} {
					must(t, disk.Chmod("note", mode))
					must(t, f.scanSubdirs(t.Context(), nil))
				}
				cur, _ := m.testCurrentFolderFile(f.ID, "note")
				if !incoming.Version.Concurrent(cur.Version) {
					t.Fatal("missing concurrent edits")
				}
				tmp := fs.TempName("note")
				writeFile(t, disk, tmp, []byte("new Y"))
				rescan := make(chan string, 1)
				must(t, f.performFinish(incoming, cur, true, tmp, make(chan dbUpdateJob, 1), rescan))
				must(t, equalContents(disk, "note", []byte("new Y")))
				if change == "permissions" {
					if len(rescan) != 0 {
						t.Error("permission-only edit displaced a real conflict")
					}
					must(t, equalContents(disk, old, []byte("older conflict")))
				} else {
					want := "X"
					if change == "content" {
						want = "unique"
					}
					select {
					case saved := <-rescan:
						must(t, equalContents(disk, saved, []byte(want)))
					default:
						t.Fatal("lost independent content")
					}
				}
			})
		}
	}
}

func TestRooIndexRebuildReadOnlyRetry(t *testing.T) {
	m, f := setupSendReceiveFolder(t)
	disk := fs.NewFilesystem(fs.FilesystemTypeBasic, t.TempDir())
	f.mtimefs = disk
	f.IgnorePerms = false
	writeFile(t, disk, "source", []byte("new"))
	writeFile(t, disk, "target", []byte("old"))
	must(t, f.scanSubdirs(t.Context(), nil))
	source, ok := m.testCurrentFolderFile(f.ID, "source")
	if !ok {
		t.Fatal("missing source")
	}
	deleted := source
	deleted.SetDeleted(device1.Short())
	target := source
	target.Name, target.Permissions, target.NoPermissions = "target", 0444, false
	target.Version = protocol.Vector{}.Update(device1.Short())
	updates, scan := make(chan dbUpdateJob, 2), make(chan string, 1)
	rename := func() error { return f.renameFile(source, deleted, target, updates, scan) }
	writeFile(t, disk, ".stignore", []byte("*.sync-conflict-*"))
	if err := rename(); !errors.Is(err, errRooConflictTarget) || len(updates)+len(scan) != 0 {
		t.Fatal("wanted conflict policy refusal", err)
	}
	must(t, equalContents(disk, "source", []byte("new")))
	must(t, equalContents(disk, "target", []byte("old")))
	must(t, disk.Remove(".stignore"))
	must(t, rename())
	if len(scan) != 1 || len(updates) != 2 {
		t.Fatal("incomplete retry")
	}
	must(t, equalContents(disk, <-scan, []byte("old")))
	must(t, equalContents(disk, "target", []byte("new")))
}

func TestRooIndexRebuildConflictPolicy(t *testing.T) {
	m, f := setupSendReceiveFolder(t)
	disk := f.Filesystem()
	f.MaxConflicts = 1
	writeFile(t, disk, "source", []byte("winner"))
	writeFile(t, disk, "note.md", []byte("loser"))
	must(t, f.scanSubdirs(t.Context(), nil))
	cur, ok := m.testCurrentFolderFile(f.ID, "source")
	if !ok {
		t.Fatal("missing rename source")
	}
	deleted := cur
	deleted.SetDeleted(device1.Short())
	target := cur
	target.Name = "note.md"
	target.Version = protocol.Vector{}.Update(device1.Short())
	target.ModifiedBy = device1.Short()
	target.ModifiedS++
	scan := make(chan string, 4)
	updates := make(chan dbUpdateJob, 4)
	rename := func() error { return f.renameFile(cur, deleted, target, updates, scan) }
	writeFile(t, disk, ".stignore", []byte("#include rules"))
	writeFile(t, disk, "rules", []byte("(?d)*.sync-conflict-*"))
	if err := rename(); err == nil || fs.IsNotExist(err) || len(updates)+len(scan) != 0 {
		t.Fatal("excluded conflict was not rejected before retiring the rename source", err)
	}
	must(t, equalContents(disk, "source", []byte("winner")))
	must(t, equalContents(disk, "note.md", []byte("loser")))
	const ignored = "note.sync-conflict-19991231-235959-ABCDEFG.md"
	const malformed = "note.sync-conflict-19991231-235959-.md"
	writeFile(t, disk, ignored, []byte("ignored"))
	writeFile(t, disk, malformed, []byte("literal"))
	writeFile(t, disk, "rules", []byte("(?d)"+ignored))
	must(t, rename())
	if len(scan) != 1 || len(updates) != 2 {
		t.Fatal("rename retry did not complete both updates")
	}
	saved := <-scan
	must(t, equalContents(disk, saved, []byte("loser")))
	must(t, equalContents(disk, "note.md", []byte("winner")))
	must(t, equalContents(disk, ignored, []byte("ignored")))
	must(t, equalContents(disk, malformed, []byte("literal")))
	if _, err := disk.Lstat("source"); !fs.IsNotExist(err) {
		t.Fatal("rename left source behind", err)
	}
	must(t, f.scanSubdirs(t.Context(), nil))
	if fi, ok := m.testCurrentFolderFile(f.ID, saved); !ok || fi.IsIgnored() || len(fi.BlocksHash) == 0 {
		t.Fatal("saved conflict was not indexed")
	}
}

func TestRooIndexRebuildRestore(t *testing.T) {
	m, f := setupSendReceiveFolder(t)
	f.RawModTimeWindowS = 5
	f.modTimeWindow = f.ModTimeWindow()
	m.folderCfgs[f.ID] = f.FolderConfiguration
	disk := f.Filesystem()
	const name = ".syncthing"
	writeFile(t, disk, name, []byte("winner"))
	now := time.Now().Truncate(2 * time.Second)
	must(t, disk.Chtimes(name, now, now))
	early, err := m.RooCheckConflictCandidate(f.ID, f.Path, name)
	must(t, err)
	must(t, f.scanSubdirs(t.Context(), nil))
	prior, ok := m.testCurrentFolderFile(f.ID, name)
	if !ok {
		t.Fatal("missing original")
	}
	if early == 0 || protocol.ModTimeEqual(time.Unix(early, 0), prior.ModTime(), f.modTimeWindow) {
		t.Error("first scan between review and restore can hide the replacement")
	}
	physical := now.Add(6 * time.Second)
	must(t, m.sdb.PutMtime(f.ID, name, physical, prior.ModTime()))
	stamp, err := m.RooCheckConflictCandidate(f.ID, f.Path, name)
	must(t, err)
	modified := time.Unix(stamp, 0)
	if modified.Equal(physical) || protocol.ModTimeEqual(modified, prior.ModTime(), f.modTimeWindow) {
		t.Fatal("restore indistinguishable from indexed file")
	}
	writeFile(t, disk, name, []byte("unique"))
	must(t, disk.Chtimes(name, modified, modified))
	must(t, f.scanSubdirs(t.Context(), nil))
	first, ok := m.testCurrentFolderFile(f.ID, name)
	if !ok || bytes.Equal(first.BlocksHash, prior.BlocksHash) || !first.Version.GreaterEqual(prior.Version) || first.Version.Equal(prior.Version) {
		t.Fatal("restore not indexed")
	}
	must(t, f.scanSubdirs(t.Context(), nil))
	second, ok := m.testCurrentFolderFile(f.ID, name)
	if !ok || !second.Version.Equal(first.Version) || !bytes.Equal(second.BlocksHash, first.BlocksHash) {
		t.Fatal("restore unstable on rescan")
	}
}

func TestRooIndexRebuildCandidate(t *testing.T) {
	m, f := setupSendReceiveFolder(t)
	disk := f.Filesystem()
	writeFile(t, disk, ".stignore", []byte("!allowed/**\n(?d)* (conflict copy*)*"))
	for _, name := range []string{"a/../saved", "a//saved", "a/./saved", "/saved", ".stversions/saved", ".syncthing.saved", "~syncthing~saved", "../saved", "note (conflict copy 2).md"} {
		if _, err := m.RooCheckConflictCandidate(f.ID, f.Path, filepath.FromSlash(name)); err == nil {
			t.Fatalf("accepted unsafe Keep Both path %q", name)
		}
	}
	for _, name := range []string{"allowed/note (conflict copy).md", filepath.Join("allowed", "note (conflict copy).md")} {
		_, err := m.RooCheckConflictCandidate(f.ID, disk.URI(), name)
		must(t, err)
	}
	if _, err := m.RooCheckConflictCandidate(f.ID, "other", "note"); err == nil {
		t.Fatal("accepted stale folder path")
	}
}

func TestRooIndexRebuildLegacy(t *testing.T) {
	for _, extra := range []bool{false, true} {
		w, folder := newDefaultCfgWrapper(t)
		m := setupModel(t, w)
		defer cleanupModel(m)
		disk := folder.Filesystem()
		scan := func() { must(t, m.ScanFolder(folder.ID)) }
		writeFile(t, disk, "note", []byte("X"))
		scan()
		must(t, m.sdb.SetIndexID(folder.ID, device1, 54321))
		change := func(kind config.FolderType) {
			cfg := w.RawCopy()
			folder.Type = kind
			cfg.SetFolder(folder)
			replace(t, w, cfg)
			scan()
		}
		if extra {
			change(config.FolderTypeReceiveOnly)
			for i := 1; i <= 20; i++ {
				writeFile(t, disk, "scratch", []byte(strings.Repeat("s", i)))
				scan()
			}
		}
		announcement := func() (*protocol.ClusterConfig, protocol.IndexID, int64) {
			cc, _ := m.generateClusterConfig(device1)
			if len(cc.Folders) != 1 || len(cc.Folders[0].Devices) != 2 {
				t.Fatal("incomplete announcement")
			}
			for i, d := range cc.Folders[0].Devices {
				if d.ID == myID && d.IndexID != 0 {
					cc.Folders[0].Devices[i].IndexID = 0
					return cc, d.IndexID, d.MaxSequence
				}
			}
			t.Fatal("no index ID")
			return nil, 0, 0
		}
		before, old, seq := announcement()
		for _, d := range before.Folders[0].Devices {
			if d.ID == device1 && d.IndexID != 54321 {
				t.Fatal("missing previous peer index")
			}
		}
		if !extra && seq != 1 {
			t.Fatalf("unexpected initial sequence %d", seq)
		}
		if extra {
			if seq != 21 {
				t.Fatalf("unexpected sequence %d", seq)
			}
			must(t, disk.Remove("scratch"))
			scan()
			if _, ok := m.testCurrentFolderFile(folder.ID, "scratch"); ok {
				t.Fatal("local-only delete retained")
			}
			change(config.FolderTypeSendReceive)
		}
		pauseFolder(t, w, folder.ID, true)
		must(t, m.sdb.DropAllIndexIDs())
		pauseFolder(t, w, folder.ID, false)
		scan()
		intact, id, maxSeq := announcement()
		for _, d := range intact.Folders[0].Devices {
			if d.ID == device1 && (d.IndexID != 0 || d.MaxSequence != 0) {
				t.Fatal("unexpected prior peer knowledge")
			}
		}
		if id == old || maxSeq != 1 {
			t.Fatalf("unexpected delta refresh %d -> %d", seq, maxSeq)
		}
		pauseFolder(t, w, folder.ID, true)
		must(t, m.ResetFolder(folder.ID))
		writeFile(t, disk, "note", []byte("unique Z"))
		pauseFolder(t, w, folder.ID, false)
		scan()
		reset, newID, after := announcement()
		if newID == id || newID == old || after != 1 || !reflect.DeepEqual(intact, reset) {
			t.Fatalf("announcements differ %#v %#v", intact, reset)
		}
		t.Logf("normal delta refresh vs reset: %d -> %d, identical announcements except new index ID", seq, after)
	}
}

func TestRooIndexRebuildMixed(t *testing.T) {
	_, f := setupSendReceiveFolder(t)
	rebuilt := protocol.FileInfo{Name: "note", ModifiedBy: myID.Short(), Version: protocol.Vector{}.Update(myID.Short())}
	legacy := rebuilt
	legacy.Version = rebuilt.Version.Copy()
	for range 20 {
		legacy.Version = legacy.Version.Update(myID.Short())
	}
	outgoing := legacy
	outgoing.ModifiedBy = device1.Short()
	outgoing.BlocksHash = []byte("Y")
	updated, err := f.rooScanWriter()
	must(t, err)
	upgraded := rebuilt
	upgraded.Version = protocol.Vector{}.Update(updated)
	f.model.id, f.shortID = device1, device1.Short()
	sender, err := f.rooScanWriter()
	must(t, err)
	outgoing.Version = legacy.Version.Copy().Update(device1.Short())
	if outgoing.InConflictWith(rebuilt) {
		t.Fatal("expected an old sender to dominate the reused counter")
	}
	for _, writer := range []protocol.ShortID{device1.Short(), sender} {
		outgoing.Version = legacy.Version.Copy().Update(writer)
		wire := prepareFileInfoForIndex(outgoing)
		if wire.InConflictWith(rebuilt) || !wire.InConflictWith(upgraded) {
			t.Fatal("changed legacy comparison or failed to protect upgraded resetter")
		}
		t.Logf("legacy receiver sees %s dominate %s before any content check", wire.Version.String(), rebuilt.Version.String())
	}
}
