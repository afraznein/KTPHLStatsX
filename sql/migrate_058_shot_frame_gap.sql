-- ENGINE: mysql (hlstatsx on the data server -- NOT the Supabase editor)
-- KTP HLStatsX Migration 058: shot-row frame_gap, how late the server frame that
-- ran the shot's command was (stats_logging 1.40.0).
--
-- STATUS: APPLIED to production 2026-12-09.
--
-- Apply once as: sudo mysql hlstatsx < migrate_058_shot_frame_gap.sql
-- Idempotent: the column is added only when information_schema says it is
-- missing, so a second run is a DO 0.
--
-- DEPLOY ORDER: this migration, then the daemon. The daemon names frame_gap in
--   every batched shot INSERT, so a daemon ahead of this migration loses EVERY
--   shot row. Schema ahead of code is harmless; code ahead of schema is data
--   loss. The producer can go in any order against both: an older producer sends
--   no frame_gap and the daemon stores NULL. No KSC_SCHEMA_CONTRACT bump.
--
-- WHY. Hit-registration research phase 3. A late server frame delays when a
-- command is run, and the window aggregates ([KTP_PROFILE], 10 s, and the
-- 1-per-second spike lines) are too coarse to put one shot in a late or a clean
-- frame. The engine (KTP-ReHLDS ktp_rewind_frame_v1) keeps realtime - oldrealtime
-- of the frame running each packet beside its rewind record, and dodx stamps it
-- per cmd with the rewind group. On the 1500 fps grid a clean frame reads about
-- 667 us. Phase 4 compares within-shooter hit share on shots whose frame followed
-- a gap > 2 ms against shots in clean frames.
--
-- NULL semantics: NULL is "no value", never 0. The value rides the rewind record,
-- so it is NULL wherever rw_flags is NULL (a bot, an engine without the rewind
-- API, a producer before 1.40.0), and also where the engine has the record but
-- not ktp_rewind_frame_v1 (the producer sends -1). It does NOT depend on rw_flags
-- bit0: a shot that was not lag-compensated still waited out its frame.

SET @clauses := CONCAT_WS(', ',
    IF((SELECT COUNT(*)=0 FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='ktp_shot_events' AND COLUMN_NAME='frame_gap'), 'ADD COLUMN frame_gap MEDIUMINT UNSIGNED DEFAULT NULL COMMENT ''us: realtime - oldrealtime of the server frame that ran the shot''''s command, 0-999999; NULL when the shot has no rewind record, the engine lacks ktp_rewind_frame_v1, or the producer predates stats_logging 1.40.0''', NULL)
);
SET @ddl := IF(@clauses IS NULL OR @clauses = '', 'DO 0', CONCAT('ALTER TABLE ktp_shot_events ', @clauses));
PREPARE stmt FROM @ddl; EXECUTE stmt; DEALLOCATE PREPARE stmt;

-- Verify the column (expect one row, MEDIUMINT UNSIGNED, nullable):
--
--   SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE FROM information_schema.COLUMNS
--   WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'ktp_shot_events' AND COLUMN_NAME = 'frame_gap';
--
-- Once a 1.40.0 producer on an engine with ktp_rewind_frame_v1 has played a human half:
--
--   SELECT COUNT(*) AS shots, SUM(frame_gap IS NOT NULL) AS with_gap,
--          SUM(frame_gap > 2000) AS late_2ms, MAX(frame_gap) AS max_us
--   FROM ktp_shot_events
--   WHERE event_time >= '<first 1.40.0 half>' AND rw_flags IS NOT NULL;
