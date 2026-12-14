package config

import (
	"os"
	"path/filepath"
	"testing"
	"testing/synctest"

	"github.com/syncthing/syncthing/lib/events"
	"github.com/syncthing/syncthing/lib/protocol"
)

func TestRooDeviceNamePublicationOrders(t *testing.T) {
	local := protocol.NewDeviceID([]byte("local"))
	peers := []protocol.DeviceID{protocol.NewDeviceID([]byte("one")), protocol.NewDeviceID([]byte("two"))}
	names := []string{"Notebook", "Phone"}
	for first := range peers {
		t.Run(names[first], func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				dir := t.TempDir()
				path := filepath.Join(dir, "config.xml")
				initial := New(local)
				for _, id := range peers {
					initial.SetDevice(DeviceConfiguration{DeviceID: id})
				}
				live := wrap(path, initial, local)
				defer live.stop()
				if err := live.Save(); err != nil {
					t.Fatal(err)
				}
				expected := [2]string{}
				check := func() {
					t.Helper()
					disk, _, err := Load(path, local, events.NoopLogger)
					if err != nil {
						t.Fatal(err)
					}
					for i, id := range peers {
						visible, shown := live.Device(id)
						saved, exists := disk.Device(id)
						if !shown || !exists || visible.Name != expected[i] || saved.Name != expected[i] {
							t.Fatalf("peer %d: visible %q, saved %q, want %q", i, visible.Name, saved.Name, expected[i])
						}
					}
				}
				setName := func(i int, name string) error {
					_, err := live.Modify(func(c *Configuration) {
						d, _, ok := c.Device(peers[i])
						if ok {
							d.Name = name
							c.SetDevice(d)
						}
					})
					return err
				}
				check()
				for _, i := range []int{first, 1 - first} {
					if err := setName(i, names[i]); err != nil {
						t.Fatal(err)
					}
					expected[i] = names[i]
					check()
				}
				if err := live.Save(); err != nil {
					t.Fatal(err)
				}
				check()
				moved := filepath.Join(t.TempDir(), "unavailable")
				if err := os.Rename(dir, moved); err != nil {
					t.Fatal(err)
				}
				err := setName(first, "Replacement")
				if restoreErr := os.Rename(moved, dir); restoreErr != nil {
					t.Fatal(restoreErr)
				}
				if err == nil {
					t.Fatal("published a name while the config directory was unavailable")
				}
				check()
				if err := setName(first, "Replacement"); err != nil {
					t.Fatal(err)
				}
				expected[first] = "Replacement"
				check()
			})
		})
	}
}
