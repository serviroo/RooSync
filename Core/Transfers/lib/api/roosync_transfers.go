package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"

	"github.com/julienschmidt/httprouter"

	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/fs"
	"github.com/syncthing/syncthing/lib/model"
	"github.com/syncthing/syncthing/lib/protocol"
)

type rooTransfer struct {
	Folder    string    `json:"folder"`
	Sequence  int64     `json:"sequence"`
	Order     string    `json:"order"`
	DataSaver bool      `json:"dataSaver"`
	Metered   bool      `json:"metered"`
	Peers     []rooPeer `json:"peers"`
	Files     []rooFile `json:"files"`
	More      bool      `json:"more"`
}

type rooPeer struct {
	DeviceID    string `json:"deviceID"`
	State       string `json:"state"`
	NeedItems   int    `json:"needItems"`
	NeedBytes   int64  `json:"needBytes"`
	NeedDeletes int    `json:"needDeletes"`
	GlobalBytes int64  `json:"globalBytes"`
}

type rooFile struct {
	Name     string `json:"name"`
	Size     int64  `json:"size"`
	State    string `json:"state"`
	DeviceID string `json:"deviceID,omitempty"`
}

type rooNetworkModel interface {
	RooNetwork(metered bool)
	RooNetworkMetered() bool
	RooDataSaverActive(folder string) bool
	RooIndexCurrent(device protocol.DeviceID, folder string, sequence int64) bool
}

type rooRetryService interface {
	RooRetryOffline(usable bool)
}

type rooScanModel interface {
	RooScheduleScan(folder string) error
	RooScheduleScanAll()
}

func (s *service) registerRooSyncTransfers(restMux *httprouter.Router) {
	restMux.HandlerFunc(http.MethodGet, "/rest/roosync/v1/transfers", s.getRooSyncTransfers)
	restMux.HandlerFunc(http.MethodPost, "/rest/roosync/v1/network", s.postRooSyncNetwork)
	restMux.HandlerFunc(http.MethodPost, "/rest/roosync/v1/scan", s.postRooSyncScan)
	restMux.HandlerFunc(http.MethodPatch, "/rest/roosync/v1/folder", s.patchRooSyncFolder)
	restMux.HandlerFunc(http.MethodPost, "/rest/roosync/v1/accept-new", s.postRooNewOffer)
}

func (s *service) getRooSyncTransfers(w http.ResponseWriter, r *http.Request) {
	qs := r.URL.Query()
	folder := qs.Get("folder")
	if folder == "" {
		http.Error(w, "folder is required", http.StatusBadRequest)
		return
	}
	page, err := strconv.Atoi(qs.Get("page"))
	if err != nil || page < 1 {
		page = 1
	}
	if page > 10000 {
		page = 10000
	}
	perpage, err := strconv.Atoi(qs.Get("perpage"))
	if err != nil || perpage < 1 {
		perpage = 100
	}
	if perpage > 500 {
		perpage = 500
	}

	folderCfg, ok := s.cfg.Folder(folder)
	if !ok {
		http.Error(w, "No folder with given ID", http.StatusNotFound)
		return
	}

	sequenceBefore, err := s.model.Sequence(folder, protocol.LocalDeviceID)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	type peerReading struct {
		deviceID       protocol.DeviceID
		completion         model.FolderCompletion
		completionErr      error
		sequenceBefore     int64
		sequenceAfter      int64
		sequenceErr        error
		remoteState    string
		connectedStart bool
		connectedEnd   bool
		devicePaused   bool
		deviceKnown    bool
	}
	readings := make([]peerReading, 0, len(folderCfg.Devices))
	for _, sharedDevice := range folderCfg.Devices {
		deviceID := sharedDevice.DeviceID
		if deviceID == s.id || deviceID == protocol.LocalDeviceID {
			continue
		}
		reading := peerReading{deviceID: deviceID, remoteState: "unknown"}
		reading.connectedStart = s.model.ConnectedTo(deviceID)
		reading.sequenceBefore, reading.sequenceErr = s.model.Sequence(folder, deviceID)
		reading.completion, reading.completionErr = s.model.Completion(deviceID, folder)
		var afterErr error
		reading.sequenceAfter, afterErr = s.model.Sequence(folder, deviceID)
		if reading.sequenceErr == nil {
			reading.sequenceErr = afterErr
		}
		reading.connectedEnd = s.model.ConnectedTo(deviceID)
		reading.deviceKnown = false
		if deviceCfg, deviceOK := s.cfg.Device(deviceID); deviceOK {
			reading.deviceKnown = true
			reading.devicePaused = deviceCfg.Paused
		}
		if reading.completionErr == nil {
			reading.remoteState = reading.completion.RemoteState.String()
		}
		readings = append(readings, reading)
	}

	sequenceAfter, err := s.model.Sequence(folder, protocol.LocalDeviceID)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	stableLocalSequence := sequenceBefore == sequenceAfter
	quietLocalFolder := false
	var summarySequence int64
	var summaryNeedBytes int64
	if summary, summaryErr := s.fss.Summary(folder); summaryErr == nil && summary != nil {
		summarySequence = summary.Sequence
		summaryNeedBytes = summary.NeedBytes
		quietLocalFolder = summary.State == "idle" && summary.Error == "" && summary.Errors == 0 && summary.PullErrors == 0 && summary.NeedFiles == 0 && summary.NeedDirectories == 0 && summary.NeedSymlinks == 0 && summary.NeedDeletes == 0 && summary.ReceiveOnlyTotalItems == 0
	}

	peers := make([]rooPeer, 0, len(readings))
	for _, reading := range readings {
		state := "unknown"
		switch {
		case !reading.deviceKnown:
			state = "unknown"
		case folderCfg.Paused || reading.devicePaused || reading.remoteState == "paused":
			state = "paused"
		case !reading.connectedStart || !reading.connectedEnd:
			state = "offline"
		case reading.remoteState == "notSharing":
			state = "notSharing"
		case reading.completionErr != nil || reading.sequenceErr != nil || reading.remoteState != "valid":
			state = "unknown"
		default:
			state = "pending"
		}
		connectedFresh := state != "offline" && s.model.ConnectedTo(reading.deviceID)
		completion := reading.completion
		indexCurrent := false
		if networkModel, ok := s.model.(rooNetworkModel); ok {
			indexCurrent = networkModel.RooIndexCurrent(reading.deviceID, folder, reading.sequenceAfter)
		}
		if state == "pending" && !folderCfg.Paused && connectedFresh && completion.NeedItems == 0 && completion.NeedBytes == 0 && completion.NeedDeletes == 0 && reading.sequenceBefore == reading.sequenceAfter && reading.sequenceAfter == completion.Sequence && indexCurrent && stableLocalSequence && quietLocalFolder && summarySequence == sequenceAfter && summaryNeedBytes == 0 {
			state = "confirmed"
		}
		peers = append(peers, rooPeer{
			DeviceID:    reading.deviceID.String(),
			State:       state,
			NeedItems:   completion.NeedItems,
			NeedBytes:   completion.NeedBytes,
			NeedDeletes: completion.NeedDeletes,
			GlobalBytes: completion.GlobalBytes,
		})
	}

	scanSize := page * perpage
	if scanSize < perpage {
		scanSize = perpage
	}
	if scanSize > 5000 {
		scanSize = 5000
	}
	queryLimit := scanSize + 1
	progress, queued, rest, needErr := s.model.NeedFolderFiles(folder, 1, queryLimit)
	if needErr != nil {
		http.Error(w, needErr.Error(), http.StatusInternalServerError)
		return
	}

	metered := true
	dataSaverActive := folderCfg.RooDataSaver && metered
	if networkModel, ok := s.model.(rooNetworkModel); ok {
		metered = networkModel.RooNetworkMetered()
		dataSaverActive = networkModel.RooDataSaverActive(folder)
	}

	rawNeedCount := len(progress) + len(queued) + len(rest)
	remotePotentialMore := false
	allFiles := make([]rooFile, 0, queryLimit)
	appendFiles := func(files []protocol.FileInfo, state string) {
		for _, file := range files {
			if file.Name == "" || file.Type != protocol.FileInfoTypeFile || file.IsDeleted() {
				continue
			}
			fileState := state
			if dataSaverActive && file.Size > model.RooDataSaverLargeFileSize {
				fileState = "deferred"
			}
			allFiles = append(allFiles, rooFile{Name: file.Name, Size: file.Size, State: fileState})
		}
	}
	appendFiles(progress, "progress")
	appendFiles(queued, "queued")
	appendFiles(rest, "waiting")

	if dataSaverActive {
		seen := make(map[string]struct{})
		for _, sharedDevice := range folderCfg.Devices {
			deviceID := sharedDevice.DeviceID
			if deviceID == s.id || deviceID == protocol.LocalDeviceID {
				continue
			}
			remoteFiles, remoteErr := s.model.RemoteNeedFolderFiles(folder, deviceID, 1, queryLimit)
			if remoteErr != nil {
				continue
			}
			if len(remoteFiles) == queryLimit {
				remotePotentialMore = true
			}
			for _, file := range remoteFiles {
				if file.Name == "" || file.Type != protocol.FileInfoTypeFile || file.IsDeleted() || file.Size <= model.RooDataSaverLargeFileSize {
					continue
				}
				key := deviceID.String() + "\x00" + file.Name
				if _, ok := seen[key]; ok {
					continue
				}
				seen[key] = struct{}{}
				allFiles = append(allFiles, rooFile{Name: file.Name, Size: file.Size, State: "deferred", DeviceID: deviceID.String()})
			}
		}
	}

	hasBeyondScan := rawNeedCount == queryLimit || remotePotentialMore || len(allFiles) > scanSize
	if len(allFiles) > scanSize {
		allFiles = allFiles[:scanSize]
	}

	start := (page - 1) * perpage
	end := start + perpage
	if start < 0 {
		start = 0
	}
	if end < start || end > len(allFiles) {
		end = len(allFiles)
	}
	files := make([]rooFile, 0, perpage)
	if start < len(allFiles) {
		files = append(files, allFiles[start:end]...)
	}
	more := end < len(allFiles) || (len(allFiles) == scanSize && hasBeyondScan)
	if start >= len(allFiles) {
		more = false
	}

	sendJSON(w, rooTransfer{
		Folder:    folder,
		Sequence:  sequenceAfter,
		Order:     folderCfg.Order.String(),
		DataSaver: folderCfg.RooDataSaver,
		Metered:   metered,
		Peers:     peers,
		Files:     files,
		More:      more,
	})
}

func (s *service) postRooSyncNetwork(w http.ResponseWriter, r *http.Request) {
	var request struct {
		Metered bool `json:"metered"`
		Usable  bool `json:"usable"`
		Changed bool `json:"changed"`
	}
	if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	if networkModel, ok := s.model.(rooNetworkModel); ok {
		networkModel.RooNetwork(request.Metered)
	}
	if request.Changed {
		if retryService, ok := s.connectionsService.(rooRetryService); ok {
			retryService.RooRetryOffline(request.Usable)
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *service) postRooSyncScan(w http.ResponseWriter, r *http.Request) {
	scanModel, ok := s.model.(rooScanModel)
	if !ok {
		http.Error(w, "scan scheduling unavailable", http.StatusNotImplemented)
		return
	}
	folder := r.URL.Query().Get("folder")
	if folder != "" {
		if err := scanModel.RooScheduleScan(folder); err != nil {
			status := http.StatusInternalServerError
			if errors.Is(err, model.ErrFolderMissing) {
				status = http.StatusNotFound
			} else if errors.Is(err, model.ErrFolderPaused) || errors.Is(err, model.ErrFolderNotRunning) {
				status = http.StatusConflict
			}
			http.Error(w, err.Error(), status)
			return
		}
	} else {
		scanModel.RooScheduleScanAll()
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *service) patchRooSyncFolder(w http.ResponseWriter, r *http.Request) {
	folderID := r.URL.Query().Get("folder")
	if folderID == "" {
		http.Error(w, "folder is required", http.StatusBadRequest)
		return
	}
	var body map[string]json.RawMessage
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	var order *config.PullOrder
	var dataSaver *bool
	for key, raw := range body {
		switch key {
		case "order":
			var value string
			if err := json.Unmarshal(raw, &value); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			parsed := config.PullOrderRandom
			valid := true
			switch value {
			case "random":
				parsed = config.PullOrderRandom
			case "alphabetic":
				parsed = config.PullOrderAlphabetic
			case "smallestFirst":
				parsed = config.PullOrderSmallestFirst
			case "largestFirst":
				parsed = config.PullOrderLargestFirst
			case "oldestFirst":
				parsed = config.PullOrderOldestFirst
			case "newestFirst":
				parsed = config.PullOrderNewestFirst
			default:
				valid = false
			}
			if !valid {
				http.Error(w, "unknown folder order", http.StatusBadRequest)
				return
			}
			order = &parsed
		case "rooDataSaver":
			var value bool
			if err := json.Unmarshal(raw, &value); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			dataSaver = &value
		default:
			http.Error(w, fmt.Sprintf("unsupported folder field %q", key), http.StatusBadRequest)
			return
		}
	}
	if order == nil && dataSaver == nil {
		http.Error(w, "no folder change supplied", http.StatusBadRequest)
		return
	}
	var errMsg string
	var status int
	waiter, err := s.cfg.Modify(func(cfg *config.Configuration) {
		folder, _, ok := cfg.Folder(folderID)
		if !ok {
			errMsg = "No folder with given ID"
			status = http.StatusNotFound
			return
		}
		updated := folder.Copy()
		if order != nil {
			updated.Order = *order
		}
		if dataSaver != nil {
			updated.RooDataSaver = *dataSaver
		}
		cfg.SetFolder(updated)
	})
	if errMsg != "" {
		http.Error(w, errMsg, status)
		return
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	waiter.Wait()
	if err := s.cfg.Save(); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func rooValidMutationPath(name string) bool {
	if name == "" || strings.HasPrefix(name, "/") || strings.HasPrefix(name, `\`) {
		return false
	}
	parts := strings.FieldsFunc(name, func(r rune) bool { return r == '/' || r == '\\' })
	for _, part := range parts {
		if part == ".." {
			return false
		}
	}
	_, err := fs.Canonicalize(name)
	return err == nil
}
