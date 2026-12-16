package sqlite

import (
	"context"
	"database/sql"
	"errors"
	"iter"
	"runtime"

	"github.com/syncthing/syncthing/internal/db"
	"github.com/syncthing/syncthing/internal/itererr"
	"github.com/syncthing/syncthing/lib/config"
	"github.com/syncthing/syncthing/lib/osutil"
	"github.com/syncthing/syncthing/lib/protocol"
)

func rooPoolLimits() (int, int) {
	if runtime.GOOS == "ios" {
		return 6, 2
	}
	return maxOpenConns, maxIdleConns
}

func (s *folderDB) initRooSyncIndexes() error {
	stmts := []string{
		`CREATE INDEX IF NOT EXISTS roo_files_local_needed ON files (size, modified, name_idx, sequence, type, deleted, local_flags) WHERE local_flags & {{.FlagLocalNeeded}} != 0 AND local_flags & {{.FlagLocalIgnored}} = 0`,
		`CREATE INDEX IF NOT EXISTS roo_files_global_live ON files (name_idx, version_idx, type, size, deleted, local_flags) WHERE local_flags & {{.FlagLocalGlobal}} != 0 AND deleted = 0 AND local_flags & {{.LocalInvalidFlags}} = 0`,
		`CREATE INDEX IF NOT EXISTS roo_files_global_deleted ON files (name_idx, version_idx, type, size, deleted, local_flags) WHERE local_flags & {{.FlagLocalGlobal}} != 0 AND deleted != 0 AND local_flags & {{.LocalInvalidFlags}} = 0`,
	}
	for _, tpl := range stmts {
		if _, err := s.sql.Exec(s.expandTemplateVars(tpl)); err != nil {
			return wrap(err, "initRooSyncIndexes")
		}
	}
	return nil
}

func (s *folderDB) bumpWriteGen() {
	s.writeGen.Add(1)
}

func (s *DB) RooFolderWriteGen(folder string) uint64 {
	s.folderDBsMut.RLock()
	fdb, ok := s.folderDBs[folder]
	s.folderDBsMut.RUnlock()
	if !ok {
		return 0
	}
	return fdb.writeGen.Load()
}

func (s *DB) RooCompletionSnapshot(folder string, device protocol.DeviceID) (db.Counts, int64, db.Counts, uint64, bool, error) {
	fdb, err := s.getFolderDB(folder, false)
	if errors.Is(err, errNoSuchFolder) {
		return db.Counts{}, 0, db.Counts{}, 0, true, nil
	}
	if err != nil {
		return db.Counts{}, 0, db.Counts{}, 0, true, err
	}
	need, seq, glob, gen, err := fdb.rooCompletionSnapshot(device)
	return need, seq, glob, gen, true, err
}

func (s *folderDB) rooCompletionSnapshot(device protocol.DeviceID) (db.Counts, int64, db.Counts, uint64, error) {
	ctx := context.Background()
	genBefore := s.writeGen.Load()
	conn, err := s.sql.Connx(ctx)
	if err != nil {
		return db.Counts{}, 0, db.Counts{}, 0, wrap(err)
	}
	defer conn.Close()
	if _, err := conn.ExecContext(ctx, "BEGIN DEFERRED"); err != nil {
		return db.Counts{}, 0, db.Counts{}, 0, wrap(err)
	}
	defer func() {
		_, _ = conn.ExecContext(ctx, "ROLLBACK")
	}()

	var deviceIdx int64
	deviceFound := false
	if device == protocol.LocalDeviceID {
		deviceIdx = s.localDeviceIdx
		deviceFound = true
	} else {
		err := conn.GetContext(ctx, &deviceIdx, `SELECT idx FROM devices WHERE device_id = ?`, device.String())
		if err == nil {
			deviceFound = true
		} else if !errors.Is(err, sql.ErrNoRows) {
			return db.Counts{}, 0, db.Counts{}, 0, wrap(err)
		}
	}

	var needRows []countsRow
	if device == protocol.LocalDeviceID {
		q := s.expandTemplateVars(`
			SELECT s.type, s.count, s.size, s.local_flags, s.deleted FROM counts s
			WHERE s.local_flags & {{.FlagLocalNeeded}} != 0
		`)
		if err := conn.SelectContext(ctx, &needRows, q); err != nil {
			return db.Counts{}, 0, db.Counts{}, 0, wrap(err)
		}
	} else if !deviceFound {
		q := s.expandTemplateVars(`
			SELECT s.type, s.count, s.size, s.local_flags, s.deleted FROM counts s
			WHERE s.local_flags & {{.FlagLocalGlobal}} != 0 AND s.deleted = 0 AND s.local_flags & {{.LocalInvalidFlags}} = 0
		`)
		if err := conn.SelectContext(ctx, &needRows, q); err != nil {
			return db.Counts{}, 0, db.Counts{}, 0, wrap(err)
		}
	} else {
		q := s.expandTemplateVars(`
			SELECT g.type, count(*) as count, sum(g.size) as size, g.local_flags, g.deleted FROM files g
			WHERE g.local_flags & {{.FlagLocalGlobal}} != 0 AND g.deleted = 0 AND g.local_flags & {{.LocalInvalidFlags}} = 0 AND NOT EXISTS (
				SELECT 1 FROM files f
				WHERE f.device_idx = ? AND f.name_idx = g.name_idx AND f.version_idx = g.version_idx
			)
			GROUP BY g.type, g.local_flags, g.deleted

			UNION ALL

			SELECT g.type, count(*) as count, sum(g.size) as size, g.local_flags, g.deleted FROM files g
			WHERE g.local_flags & {{.FlagLocalGlobal}} != 0 AND g.deleted != 0 AND g.local_flags & {{.LocalInvalidFlags}} = 0 AND EXISTS (
				SELECT 1 FROM files f
				WHERE f.device_idx = ? AND f.name_idx = g.name_idx AND f.deleted = 0 AND f.local_flags & {{.LocalInvalidFlags}} = 0
			)
			GROUP BY g.type, g.local_flags, g.deleted
		`)
		if err := conn.SelectContext(ctx, &needRows, q, deviceIdx, deviceIdx); err != nil {
			return db.Counts{}, 0, db.Counts{}, 0, wrap(err)
		}
	}

	var seq int64
	if deviceFound {
		var seqVal sql.NullInt64
		err := conn.GetContext(ctx, &seqVal, `SELECT sequence FROM indexids WHERE device_idx = ?`, deviceIdx)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return db.Counts{}, 0, db.Counts{}, 0, wrap(err)
		}
		if seqVal.Valid {
			seq = seqVal.Int64
		}
	}

	var globRows []countsRow
	globQ := s.expandTemplateVars(`
		SELECT s.type, s.count, s.size, s.local_flags, s.deleted FROM counts s
		WHERE s.local_flags & {{.FlagLocalGlobal}} != 0 AND s.local_flags & {{.LocalInvalidFlags}} = 0
	`)
	if err := conn.SelectContext(ctx, &globRows, globQ); err != nil {
		return db.Counts{}, 0, db.Counts{}, 0, wrap(err)
	}

	var cacheGen uint64
	if genBefore != 0 && s.writeGen.Load() == genBefore {
		cacheGen = genBefore
	}
	return summarizeCounts(needRows), seq, summarizeCounts(globRows), cacheGen, nil
}

func (s *folderDB) lookupDeviceIdx(device protocol.DeviceID) (int64, bool, error) {
	if device == protocol.LocalDeviceID {
		return s.localDeviceIdx, true, nil
	}
	var idx int64
	err := s.stmt(`SELECT idx FROM devices WHERE device_id = ?`).Get(&idx, device.String())
	if errors.Is(err, sql.ErrNoRows) {
		return 0, false, nil
	}
	if err != nil {
		return 0, false, wrap(err)
	}
	return idx, true, nil
}

func (s *folderDB) rooNeedSizeRemote(device protocol.DeviceID) (db.Counts, error) {
	deviceIdx, found, err := s.lookupDeviceIdx(device)
	if err != nil {
		return db.Counts{}, err
	}
	var res []countsRow
	if !found {
		if err := s.stmt(`
			SELECT s.type, s.count, s.size, s.local_flags, s.deleted FROM counts s
			WHERE s.local_flags & {{.FlagLocalGlobal}} != 0 AND s.deleted = 0 AND s.local_flags & {{.LocalInvalidFlags}} = 0
		`).Select(&res); err != nil {
			return db.Counts{}, wrap(err)
		}
		return summarizeCounts(res), nil
	}
	if err := s.stmt(`
		SELECT g.type, count(*) as count, sum(g.size) as size, g.local_flags, g.deleted FROM files g
		WHERE g.local_flags & {{.FlagLocalGlobal}} != 0 AND g.deleted = 0 AND g.local_flags & {{.LocalInvalidFlags}} = 0 AND NOT EXISTS (
			SELECT 1 FROM files f
			WHERE f.device_idx = ? AND f.name_idx = g.name_idx AND f.version_idx = g.version_idx
		)
		GROUP BY g.type, g.local_flags, g.deleted

		UNION ALL

		SELECT g.type, count(*) as count, sum(g.size) as size, g.local_flags, g.deleted FROM files g
		WHERE g.local_flags & {{.FlagLocalGlobal}} != 0 AND g.deleted != 0 AND g.local_flags & {{.LocalInvalidFlags}} = 0 AND EXISTS (
			SELECT 1 FROM files f
			WHERE f.device_idx = ? AND f.name_idx = g.name_idx AND f.deleted = 0 AND f.local_flags & {{.LocalInvalidFlags}} = 0
		)
		GROUP BY g.type, g.local_flags, g.deleted
	`).Select(&res, deviceIdx, deviceIdx); err != nil {
		return db.Counts{}, wrap(err)
	}
	return summarizeCounts(res), nil
}

func (s *DB) RooGetGlobalFileMeta(folder, file string) (db.FileMetadata, bool, error) {
	fdb, err := s.getFolderDB(folder, false)
	if errors.Is(err, errNoSuchFolder) {
		return db.FileMetadata{}, false, nil
	}
	if err != nil {
		return db.FileMetadata{}, false, err
	}
	return fdb.rooGetGlobalFileMeta(file)
}

func (s *folderDB) rooGetGlobalFileMeta(file string) (db.FileMetadata, bool, error) {
	norm := osutil.NormalizedFilename(file)
	var meta db.FileMetadata
	err := s.stmt(`
		SELECT f.sequence, n.name, f.type, f.modified as modnanos, f.size, f.deleted, f.local_flags as localflags
		FROM files f
		INNER JOIN file_names n ON f.name_idx = n.idx
		WHERE n.name = ? AND f.local_flags & {{.FlagLocalGlobal}} != 0
	`).Get(&meta, norm)
	if errors.Is(err, sql.ErrNoRows) {
		return db.FileMetadata{}, false, nil
	}
	if err != nil {
		return db.FileMetadata{}, false, wrap(err)
	}
	meta.Name = osutil.NativeFilename(meta.Name)
	return meta, true, nil
}

func (s *DB) RooAllNeededGlobalFileMetas(folder string, device protocol.DeviceID, order config.PullOrder, limit, offset int) (iter.Seq[db.FileMetadata], func() error) {
	fdb, err := s.getFolderDB(folder, false)
	if errors.Is(err, errNoSuchFolder) {
		return func(yield func(db.FileMetadata) bool) {}, func() error { return nil }
	}
	if err != nil {
		return func(yield func(db.FileMetadata) bool) {}, func() error { return err }
	}
	return fdb.rooAllNeededGlobalFileMetas(device, order, limit, offset)
}

func (s *folderDB) rooAllNeededGlobalFileMetas(device protocol.DeviceID, order config.PullOrder, limit, offset int) (iter.Seq[db.FileMetadata], func() error) {
	selectOpts := rooPullOrderClause(order, true)
	if limit <= 0 {
		limit = -1
	}
	offset = max(0, offset)
	selectOpts += " LIMIT ? OFFSET ?"

	if device == protocol.LocalDeviceID {
		it, errFn := iterStructs[db.FileMetadata](s.stmt(`
			SELECT g.sequence, n.name, g.type, g.modified as modnanos, g.size, g.deleted, g.local_flags as localflags
			FROM files g
			INNER JOIN file_names n ON g.name_idx = n.idx
			WHERE g.local_flags & {{.FlagLocalNeeded}} != 0 AND g.local_flags & {{.FlagLocalIgnored}} = 0
		`+selectOpts).Queryx(limit, offset))
		return itererr.Map(it, errFn, func(m db.FileMetadata) (db.FileMetadata, error) {
			m.Name = osutil.NativeFilename(m.Name)
			return m, nil
		})
	}

	deviceIdx, found, err := s.lookupDeviceIdx(device)
	if err != nil {
		return func(yield func(db.FileMetadata) bool) {}, func() error { return err }
	}
	if !found {
		it, errFn := iterStructs[db.FileMetadata](s.stmt(`
			SELECT g.sequence, n.name, g.type, g.modified as modnanos, g.size, g.deleted, g.local_flags as localflags
			FROM files g
			INNER JOIN file_names n ON g.name_idx = n.idx
			WHERE g.local_flags & {{.FlagLocalGlobal}} != 0 AND g.deleted = 0 AND g.local_flags & {{.LocalInvalidFlags}} = 0
		`+selectOpts).Queryx(limit, offset))
		return itererr.Map(it, errFn, func(m db.FileMetadata) (db.FileMetadata, error) {
			m.Name = osutil.NativeFilename(m.Name)
			return m, nil
		})
	}

	unionOpts := rooPullOrderClause(order, false) + " LIMIT ? OFFSET ?"
	it, errFn := iterStructs[db.FileMetadata](s.stmt(`
		SELECT g.sequence, n.name, g.type, g.modified as modnanos, g.size, g.deleted, g.local_flags as localflags
		FROM files g
		INNER JOIN file_names n ON g.name_idx = n.idx
		WHERE g.local_flags & {{.FlagLocalGlobal}} != 0 AND g.deleted = 0 AND g.local_flags & {{.LocalInvalidFlags}} = 0 AND NOT EXISTS (
			SELECT 1 FROM files f
			WHERE f.device_idx = ? AND f.name_idx = g.name_idx AND f.version_idx = g.version_idx
		)

		UNION ALL

		SELECT g.sequence, n.name, g.type, g.modified as modnanos, g.size, g.deleted, g.local_flags as localflags
		FROM files g
		INNER JOIN file_names n ON g.name_idx = n.idx
		WHERE g.local_flags & {{.FlagLocalGlobal}} != 0 AND g.deleted != 0 AND g.local_flags & {{.LocalInvalidFlags}} = 0 AND EXISTS (
			SELECT 1 FROM files f
			WHERE f.device_idx = ? AND f.name_idx = g.name_idx AND f.deleted = 0 AND f.local_flags & {{.LocalInvalidFlags}} = 0
		)
	`+unionOpts).Queryx(deviceIdx, deviceIdx, limit, offset))
	return itererr.Map(it, errFn, func(m db.FileMetadata) (db.FileMetadata, error) {
		m.Name = osutil.NativeFilename(m.Name)
		return m, nil
	})
}

func rooPullOrderClause(order config.PullOrder, qualified bool) string {
	nameCol, sizeCol, modCol := "name", "size", "modnanos"
	if qualified {
		nameCol, sizeCol, modCol = "n.name", "g.size", "g.modified"
	}
	switch order {
	case config.PullOrderRandom:
		return " ORDER BY RANDOM()"
	case config.PullOrderAlphabetic:
		return " ORDER BY " + nameCol + " ASC"
	case config.PullOrderSmallestFirst:
		return " ORDER BY " + sizeCol + " ASC"
	case config.PullOrderLargestFirst:
		return " ORDER BY " + sizeCol + " DESC"
	case config.PullOrderOldestFirst:
		return " ORDER BY " + modCol + " ASC"
	case config.PullOrderNewestFirst:
		return " ORDER BY " + modCol + " DESC"
	default:
		return ""
	}
}
