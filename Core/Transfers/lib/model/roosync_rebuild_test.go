package model

import (
	"testing"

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
