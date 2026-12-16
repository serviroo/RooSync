package api

import (
	"net/http"
	"time"

	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/discover"
	"github.com/syncthing/syncthing/lib/model"
	"github.com/syncthing/syncthing/lib/protocol"
	"github.com/syncthing/syncthing/lib/stats"
	"github.com/syncthing/syncthing/lib/ur"
)

func (s *service) getRooSyncPing(w http.ResponseWriter, _ *http.Request) {
	w.WriteHeader(http.StatusNoContent)
}

type rooSyncFolderDevice struct {
	DeviceID  protocol.DeviceID `json:"deviceID"`
	Encrypted bool              `json:"encrypted,omitempty"`
}

type rooSyncSnapshot struct {
	MyID           string                                       `json:"myID"`
	StartTime      time.Time                                    `json:"startTime"`
	Devices        []rooSyncDeviceSnapshot                      `json:"devices"`
	Folders        []rooSyncFolderSnapshot                      `json:"folders"`
	Connections    map[string]any                               `json:"connections"`
	DeviceStats    map[protocol.DeviceID]stats.DeviceStatistics `json:"deviceStats"`
	PendingDevices any                                          `json:"pendingDevices,omitempty"`
	PendingFolders any                                          `json:"pendingFolders,omitempty"`
	Options        rooSyncOptionsSnapshot                       `json:"options"`
	Discovery      map[string]discover.CacheEntry               `json:"discovery,omitempty"`
}

type rooSyncDeviceSnapshot struct {
	DeviceID        protocol.DeviceID `json:"deviceID"`
	Name            string            `json:"name"`
	Untrusted       bool              `json:"untrusted"`
	Paused          bool              `json:"paused"`
	Addresses       []string          `json:"addresses"`
	AllowedNetworks []string          `json:"allowedNetworks"`
}

type rooSyncFolderSnapshot struct {
	ID           string                `json:"id"`
	Label        string                `json:"label"`
	Path         string                `json:"path"`
	ResolvedPath string                `json:"resolvedPath"`
	Type         config.FolderType     `json:"type"`
	Paused       bool                  `json:"paused"`
	Devices      []rooSyncFolderDevice `json:"devices"`
	Status       *model.FolderSummary  `json:"status,omitempty"`
	Transfer     *rooTransfer          `json:"transfer,omitempty"`
}

type rooSyncOptionsSnapshot struct {
	LocalAnnounceEnabled  bool `json:"localAnnounceEnabled"`
	GlobalAnnounceEnabled bool `json:"globalAnnounceEnabled"`
	RelaysEnabled         bool `json:"relaysEnabled"`
	NATEnabled            bool `json:"natEnabled"`
	MaxSendKbps           int  `json:"maxSendKbps"`
	MaxRecvKbps           int  `json:"maxRecvKbps"`
}

func (s *service) getRooSyncSnapshot(w http.ResponseWriter, r *http.Request) {
	qs := r.URL.Query()
	includeTransfers := qs.Get("includeTransfers") == "1"
	includeDiscovery := qs.Get("includeDiscovery") == "1"

	snapshot := rooSyncSnapshot{
		MyID:        s.id.String(),
		StartTime:   ur.StartTime,
		Devices:     []rooSyncDeviceSnapshot{},
		Folders:     []rooSyncFolderSnapshot{},
		Connections: s.model.ConnectionStats(),
		DeviceStats: map[protocol.DeviceID]stats.DeviceStatistics{},
	}
	for _, device := range s.cfg.Devices() {
		row := rooSyncDeviceSnapshot{
			DeviceID:        device.DeviceID,
			Name:            device.Name,
			Untrusted:       device.Untrusted,
			Paused:          device.Paused,
			Addresses:       device.Addresses,
			AllowedNetworks: device.AllowedNetworks,
		}
		if row.Addresses == nil {
			row.Addresses = []string{}
		}
		if row.AllowedNetworks == nil {
			row.AllowedNetworks = []string{}
		}
		snapshot.Devices = append(snapshot.Devices, row)
	}
	for _, folder := range s.cfg.FolderList() {
		row := rooSyncFolderSnapshot{
			ID:     folder.ID,
			Label:  folder.Label,
			Path:   folder.Path,
			Type:   folder.Type,
			Paused: folder.Paused,
		}
		if folder.FilesystemType == config.FilesystemTypeBasic {
			row.ResolvedPath = folder.Filesystem().URI()
		}
		for _, device := range folder.Devices {
			row.Devices = append(row.Devices, rooSyncFolderDevice{
				DeviceID:  device.DeviceID,
				Encrypted: device.EncryptionPassword != "",
			})
		}
		if row.Devices == nil {
			row.Devices = []rooSyncFolderDevice{}
		}
		if includeTransfers {
			transfer, summary, _, err := s.buildRooTransferSummary(folder.ID, folder)
			if summary != nil {
				row.Status = summary
			} else if fallbackSummary, sErr := s.fss.Summary(folder.ID); sErr == nil {
				row.Status = fallbackSummary
			}
			if err == nil {
				t := transfer
				row.Transfer = &t
			}
		} else if summary, err := s.fss.Summary(folder.ID); err == nil {
			row.Status = summary
		}
		snapshot.Folders = append(snapshot.Folders, row)
	}
	if deviceStats, err := s.model.DeviceStatistics(); err == nil && deviceStats != nil {
		snapshot.DeviceStats = deviceStats
	}
	if pendingDevices, err := s.model.PendingDevices(); err == nil {
		if pendingDevices == nil {
			snapshot.PendingDevices = map[string]any{}
		} else {
			snapshot.PendingDevices = pendingDevices
		}
	}
	if pendingFolders, err := s.model.PendingFolders(protocol.EmptyDeviceID); err == nil {
		if pendingFolders == nil {
			snapshot.PendingFolders = map[string]any{}
		} else {
			snapshot.PendingFolders = pendingFolders
		}
	}
	if includeDiscovery {
		discovery := make(map[string]discover.CacheEntry)
		if s.discoverer != nil {
			for device, entry := range s.discoverer.Cache() {
				discovery[device.String()] = entry
			}
		}
		snapshot.Discovery = discovery
	}
	options := s.cfg.Options()
	snapshot.Options = rooSyncOptionsSnapshot{
		LocalAnnounceEnabled:  options.LocalAnnEnabled,
		GlobalAnnounceEnabled: options.GlobalAnnEnabled,
		RelaysEnabled:         options.RelaysEnabled,
		NATEnabled:            options.NATEnabled,
		MaxSendKbps:           options.MaxSendKbps,
		MaxRecvKbps:           options.MaxRecvKbps,
	}
	sendJSON(w, snapshot)
}
