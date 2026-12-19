// Copyright 2026 Roo Industries
// SPDX-License-Identifier: LicenseRef-MITNC-1.0

package roosyncmobile

import (
	"context"
	cryptorand "crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"net"
	"os"
	"runtime"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/events"
	"github.com/syncthing/syncthing/lib/locations"
	"github.com/syncthing/syncthing/lib/protocol"
	"github.com/syncthing/syncthing/lib/svcutil"
	"github.com/syncthing/syncthing/lib/syncthing"
	"github.com/thejerf/suture/v4"
)

type session struct {
	app        *syncthing.App
	cfg        config.Wrapper
	cert       tls.Certificate
	cancel     context.CancelFunc
	earlyDone  <-chan error
	apiAddress string
}

var (
	mu             sync.Mutex
	current        *session
	memoryLimitMB  atomic.Int64
	thermalProfile atomic.Int32
)

func init() {
	memoryLimitMB.Store(160)
}

// StartCore starts the official Syncthing core with its REST API bound to loopback.
func StartCore(configDir, dataDir, defaultFolder, apiAddress, apiKey string) error {
	raiseFileDescriptorLimit()
	runtime.GOMAXPROCS(mobileMaxProcs(int(thermalProfile.Load()), runtime.NumCPU()))
	debug.SetGCPercent(100)
	debug.SetMemoryLimit(memoryLimitMB.Load() << 20)
	log.Print("RooSync core: stage=start")
	mu.Lock()
	defer mu.Unlock()
	if current != nil {
		return fmt.Errorf("Syncthing is already running")
	}
	if apiKey == "" || apiAddress == "" {
		return fmt.Errorf("REST API address and key are required")
	}
	ephemeral := isEphemeralAPIAddress(apiAddress)
	bindAddress := apiAddress
	var err error
	if ephemeral {
		bindAddress, err = allocateEphemeralAPIAddress(apiAddress)
		if err != nil {
			return err
		}
	}
	for _, path := range []string{configDir, dataDir, defaultFolder} {
		if err := os.MkdirAll(path, 0o700); err != nil {
			return err
		}
	}
	if err := locations.SetBaseDir(locations.ConfigBaseDir, configDir); err != nil {
		return err
	}
	if err := locations.SetBaseDir(locations.DataBaseDir, dataDir); err != nil {
		return err
	}
	if err := locations.Set(locations.DefFolder, defaultFolder); err != nil {
		return err
	}
	log.Print("RooSync core: stage=locations-ready")

	cert, err := syncthing.LoadOrGenerateCertificate(locations.Get(locations.CertFile), locations.Get(locations.KeyFile))
	if err != nil {
		return err
	}
	localDeviceID := protocol.NewDeviceID(cert.Certificate[0])
	log.Print("RooSync core: stage=certificate-ready")

	ctx, cancel := context.WithCancel(context.Background())
	early := suture.New("early", svcutil.SpecWithDebugLogger())
	earlyDone := early.ServeBackground(ctx)
	stopEarly := func() {
		cancel()
		waitForEarly(earlyDone, time.Second)
	}
	evLogger := events.NewLogger()
	early.Add(evLogger)
	cfg, err := syncthing.LoadConfigAtStartup(locations.Get(locations.ConfigFile), cert, evLogger, false, true)
	if err != nil {
		stopEarly()
		return err
	}
	log.Print("RooSync core: stage=config-loaded")
	var guiUser, guiPasswordHash string
	if !cfg.GUI().IsAuthEnabled() {
		var err error
		guiUser, guiPasswordHash, err = newUnexposedGUICredentials()
		if err != nil {
			stopEarly()
			return err
		}
	}
	early.Add(cfg)
	log.Print("RooSync core: stage=config-service-added")

	gui := cfg.GUI()
	allowWatcher := os.Getenv("ROOSYNC_IOS_FSWATCHER") == "1"
	needsModify := !gui.Enabled ||
		gui.RawAddress != bindAddress ||
		gui.APIKey != apiKey ||
		gui.RawUseTLS ||
		!gui.IsAuthEnabled() ||
		needsMobileConfigUpdate(cfg.RawCopy(), localDeviceID, allowWatcher)
	if needsModify {
		log.Print("RooSync core: stage=config-modify-begin")
		waiter, err := cfg.Modify(func(c *config.Configuration) {
			c.GUI.Enabled = true
			c.GUI.RawAddress = bindAddress
			c.GUI.APIKey = apiKey
			c.GUI.RawUseTLS = false
			if !c.GUI.IsAuthEnabled() {
				c.GUI.User = guiUser
				c.GUI.Password = guiPasswordHash
			}
			for i := range c.Devices {
				if c.Devices[i].DeviceID == localDeviceID {
					c.Devices[i].Name = "RooSync"
				}
			}
			applyMobileConfigDefaults(c, allowWatcher)
		})
		if err != nil {
			stopEarly()
			return err
		}
		log.Print("RooSync core: stage=config-modify-returned")
		waiter.Wait()
		log.Print("RooSync core: stage=config-modify-applied")
	}

	attempts := 1
	if ephemeral {
		attempts = 3
	}
	for attempt := 0; ; attempt++ {
		database, err := syncthing.OpenDatabase(locations.Get(locations.Database), 365*24*time.Hour)
		if err != nil {
			stopEarly()
			return err
		}
		log.Print("RooSync core: stage=database-opened")
		app, err := syncthing.New(cfg, database, evLogger, cert, syncthing.Options{
			NoUpgrade:             true,
			DBMaintenanceInterval: 0,
		})
		if err != nil {
			_ = database.Close()
			stopEarly()
			return err
		}
		log.Print("RooSync core: stage=app-created")
		log.Print("RooSync core: stage=app-start-begin")
		if err := app.Start(); err != nil {
			startErr := err
			if ephemeral && isAddressInUse(startErr) && attempt+1 < attempts {
				bindAddress, err = allocateEphemeralAPIAddress(apiAddress)
				if err != nil {
					stopEarly()
					return err
				}
				waiter, modifyErr := cfg.Modify(func(c *config.Configuration) {
					c.GUI.RawAddress = bindAddress
				})
				if modifyErr != nil {
					stopEarly()
					return modifyErr
				}
				waiter.Wait()
				continue
			}
			stopEarly()
			return startErr
		}
		log.Print("RooSync core: stage=api-ready")
		current = &session{app: app, cfg: cfg, cert: cert, cancel: cancel, earlyDone: earlyDone, apiAddress: bindAddress}
		return nil
	}
}

func newUnexposedGUICredentials() (string, string, error) {
	var random [32]byte
	if _, err := cryptorand.Read(random[:]); err != nil {
		return "", "", err
	}
	username := "roosync-" + hex.EncodeToString(random[:8])
	password := hex.EncodeToString(random[8:])
	gui := config.GUIConfiguration{}
	if err := gui.SetPassword(password); err != nil {
		return "", "", err
	}
	return username, gui.Password, nil
}

func ActiveAPIAddress() string {
	mu.Lock()
	defer mu.Unlock()
	if current == nil {
		return ""
	}
	return current.apiAddress
}

func SetMemoryLimitMB(mb int) {
	clamped := int64(clampedMemoryLimitMB(mb))
	memoryLimitMB.Store(clamped)
	debug.SetMemoryLimit(clamped << 20)
}

func SetThermalProfile(level int) int {
	if level < 0 {
		level = 0
	} else if level > 3 {
		level = 3
	}
	thermalProfile.Store(int32(level))
	procs := mobileMaxProcs(level, runtime.NumCPU())
	runtime.GOMAXPROCS(procs)
	return procs
}

func mobileMaxProcs(level, numCPU int) int {
	if numCPU < 1 {
		numCPU = 1
	}
	if level >= 1 {
		return 1
	}
	return min(2, numCPU)
}

func needsMobileConfigUpdate(c config.Configuration, localDeviceID protocol.DeviceID, allowWatcher bool) bool {
	for _, device := range c.Devices {
		if device.DeviceID == localDeviceID && device.Name != "RooSync" {
			return true
		}
	}
	return applyMobileConfigDefaults(&c, allowWatcher)
}

func applyMobileConfigDefaults(c *config.Configuration, allowWatcher bool) bool {
	changed := false
	if c.Options.StartBrowser {
		c.Options.StartBrowser = false
		changed = true
	}
	if c.Options.URAccepted != 0 {
		c.Options.URAccepted = 0
		changed = true
	}
	if c.Options.CREnabled {
		c.Options.CREnabled = false
		changed = true
	}
	if c.Options.RawMaxFolderConcurrency != 1 {
		c.Options.RawMaxFolderConcurrency = 1
		changed = true
	}
	if c.Options.ProgressUpdateIntervalS <= 0 || c.Options.ProgressUpdateIntervalS < 15 {
		c.Options.ProgressUpdateIntervalS = 15
		changed = true
	}
	if c.Options.RawMaxCIRequestKiB == 0 || c.Options.RawMaxCIRequestKiB > 8192 {
		c.Options.RawMaxCIRequestKiB = 8192
		changed = true
	}
	if applyMobileFolderDefaults(&c.Defaults.Folder, allowWatcher) {
		changed = true
	}
	for i := range c.Folders {
		if applyMobileFolderDefaults(&c.Folders[i], allowWatcher) {
			changed = true
		}
	}
	return changed
}

func applyMobileFolderDefaults(folder *config.FolderConfiguration, allowWatcher bool) bool {
	changed := false
	if !allowWatcher && folder.FSWatcherEnabled {
		folder.FSWatcherEnabled = false
		if folder.RescanIntervalS <= 0 {
			folder.RescanIntervalS = 3600
		}
		changed = true
	}
	if folder.Hashers != 1 {
		folder.Hashers = 1
		changed = true
	}
	if folder.Copiers != 1 {
		folder.Copiers = 1
		changed = true
	}
	if folder.PullerMaxPendingKiB == 0 || folder.PullerMaxPendingKiB > 4096 {
		folder.PullerMaxPendingKiB = 4096
		changed = true
	}
	if folder.ScanProgressIntervalS >= 0 {
		folder.ScanProgressIntervalS = -1
		changed = true
	}
	if folder.MaxConcurrentWrites == 0 || folder.MaxConcurrentWrites > 2 {
		folder.MaxConcurrentWrites = 2
		changed = true
	}
	return changed
}

func clampedMemoryLimitMB(mb int) int {
	return min(256, max(24, mb))
}

func FreeMemory() {
	debug.FreeOSMemory()
}

// StopCore stops the embedded Syncthing core and releases its database.
func StopCore() error {
	mu.Lock()
	defer mu.Unlock()
	active := current
	current = nil
	if active == nil {
		return nil
	}
	active.app.Stop(svcutil.ExitSuccess)
	active.cancel()
	waitForEarly(active.earlyDone, 5*time.Second)
	runtime.GC()
	debug.FreeOSMemory()
	return active.app.Error()
}

func waitForEarly(done <-chan error, timeout time.Duration) {
	select {
	case <-done:
	case <-time.After(timeout):
	}
}

func isEphemeralAPIAddress(address string) bool {
	return address == "127.0.0.1:0" || address == "[::1]:0"
}

func allocateEphemeralAPIAddress(requested string) (string, error) {
	listenAddress := "127.0.0.1:0"
	if requested == "[::1]:0" {
		listenAddress = "[::1]:0"
	}
	listener, err := net.Listen("tcp", listenAddress)
	if err != nil {
		return "", err
	}
	defer listener.Close()
	return listener.Addr().String(), nil
}

func isAddressInUse(err error) bool {
	if errors.Is(err, syscall.EADDRINUSE) {
		return true
	}
	return strings.Contains(strings.ToLower(err.Error()), "address already in use")
}
