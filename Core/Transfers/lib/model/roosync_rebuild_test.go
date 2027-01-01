package model

import (
	"reflect"
	"testing"
	"testing/synctest"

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

	var names []string
	var copies []fs.Filesystem
	for _, data := range []string{"X", "Z"} {
		m, f := setupSendReceiveFolder(t)
		disk := f.Filesystem()
		writeFile(t, disk, path, []byte(data))
		must(t, f.scanSubdirs(t.Context(), nil))
		cur, ok := m.testCurrentFolderFile(f.ID, path)
		if !ok {
			t.Fatal("missing scan")
		}
		winner.ModifiedS = cur.ModifiedS + 1
		tmp := fs.TempName(path)
		writeFile(t, disk, tmp, []byte("new Y"))
		rescan := make(chan string, 1)
		synctest.Test(t, func(t *testing.T) {
			must(t, f.performFinish(winner, cur, true, tmp, make(chan dbUpdateJob, 1), rescan))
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
}

func TestRooIndexRebuildLegacy(t *testing.T) {
	m, f := setupSendReceiveFolder(t)
	const old = protocol.IndexID(12345)
	must(t, f.db.SetIndexID(f.ID, protocol.LocalDeviceID, old))
	must(t, f.db.SetIndexID(f.ID, device1, 54321))
	legacy := protocol.FileInfo{Name: "note", ModifiedBy: myID.Short(), Version: protocol.Vector{}.Update(myID.Short()), BlocksHash: []byte("X")}
	must(t, f.db.Update(f.ID, protocol.LocalDeviceID, []protocol.FileInfo{legacy}))
	tombstone := protocol.FileInfo{Name: "expired"}
	for i := 0; i < 20; i++ {
		tombstone.SetDeleted(myID.Short())
		must(t, f.db.Update(f.ID, protocol.LocalDeviceID, []protocol.FileInfo{tombstone}))
	}
	previous, err := f.db.GetDeviceSequence(f.ID, protocol.LocalDeviceID)
	must(t, err)
	if previous <= 1 {
		t.Fatal("expected prior sequence above remaining row")
	}
	must(t, f.db.DropFilesNamed(f.ID, protocol.LocalDeviceID, []string{"expired"}))
	observe := func() *protocol.ClusterConfig {
		cc, _ := m.generateClusterConfig(device1)
		if len(cc.Folders) != 1 || len(cc.Folders[0].Devices) != 2 {
			t.Fatal("incomplete announcement")
		}
		for i, d := range cc.Folders[0].Devices {
			if d.ID == myID {
				if d.IndexID == 0 || d.IndexID == old || d.MaxSequence != 1 {
					t.Fatalf("unexpected new generation %v %v", d.IndexID, d.MaxSequence)
				}
				cc.Folders[0].Devices[i].IndexID = 0
			} else if d.IndexID != 0 || d.MaxSequence != 0 {
				t.Fatal("unexpected prior peer knowledge")
			}
		}
		return cc
	}
	must(t, f.db.DropAllIndexIDs())
	intact := observe()
	must(t, f.db.DropFolder(f.ID))
	rebuilt := legacy
	rebuilt.Version = legacy.Version.Copy()
	rebuilt.BlocksHash = []byte("Z")
	rebuilt.Version.Counters[0].Value--
	must(t, f.db.Update(f.ID, protocol.LocalDeviceID, []protocol.FileInfo{rebuilt}))
	t.Logf("prior sequence %d, delta refresh and rebuilt announcements both have max 1", previous)
	if !reflect.DeepEqual(intact, observe()) {
		t.Fatal("different announcements beyond fresh random ID")
	}
	outgoing := legacy
	outgoing.ModifiedBy = device1.Short()
	outgoing.BlocksHash = []byte("Y")
	updated, err := f.rooScanWriter()
	must(t, err)
	upgraded := rebuilt
	upgraded.Version = protocol.Vector{}.Update(updated)
	outgoing.Version = legacy.Version.Copy().Update(device1.Short())
	original := outgoing.InConflictWith(rebuilt)
	for _, writer := range []protocol.ShortID{device1.Short(), 0x1234} {
		outgoing.Version = legacy.Version.Copy().Update(writer)
		wire := prepareFileInfoForIndex(outgoing)
		if wire.InConflictWith(rebuilt) != original || !wire.InConflictWith(upgraded) {
			t.Fatal("changed legacy comparison or failed to protect upgraded resetter")
		}
		t.Logf("legacy receiver sees %s dominate %s before any content check", wire.Version.String(), rebuilt.Version.String())
	}
}
