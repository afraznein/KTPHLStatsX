-- ENGINE: mysql (hlstatsx on the data server -- NOT the Supabase editor)
-- KTP HLStatsX Migration 056: ktp_matches.end_status, the reason a match ended.
--
-- STATUS: APPLIED to production 2026-12-02.
--
-- Apply once as: sudo mysql hlstatsx < migrate_056_match_end_status.sql
-- Idempotent: guarded on information_schema, so a second run is one catalog
--   lookup and a `DO 0`.
--
-- DEPLOY ORDER: this migration, THEN the daemon. The paired daemon writes the
--   column at every KTP_MATCH_END and reads it in its unaggregated-match scan
--   every five minutes. Started first, that scan fails as an SQL_ERROR each run
--   and the end status of every match until the migration is lost.
--
-- WHAT IT HOLDS: KTPMatchHandler's KTP_MATCH_END carries an optional
--   (status "...") or (reason "...") -- cancelled, forcereset, abandoned,
--   abandoned_2nd_half, abandoned_ot..., test. The daemon stores that value on
--   every half row of the match, and 'completed' for a bare KTP_MATCH_END.
--   NULL means no end was seen: the match predates this column, or its
--   KTP_MATCH_END never arrived. Every exit is still aggregated into
--   ktp_match_stats exactly as before; this column only marks which kind it was.
--
-- LOCKS: ktp_matches is InnoDB and small (one row per half). A nullable column
--   with no default is an INSTANT add on MySQL 8: a metadata change, no rebuild.

SET @exists := (SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='ktp_matches' AND COLUMN_NAME='end_status');
SET @ddl := IF(@exists, 'DO 0', 'ALTER TABLE ktp_matches ADD COLUMN end_status VARCHAR(32) DEFAULT NULL COMMENT ''why the match ended: completed, or the status/reason KTP_MATCH_END named; NULL = no end seen''');
PREPARE stmt FROM @ddl; EXECUTE stmt; DEALLOCATE PREPARE stmt;

-- Verify:
--
--   SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT
--   FROM information_schema.COLUMNS
--   WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'ktp_matches'
--     AND COLUMN_NAME = 'end_status';
--
-- Then, after the next match ends:
--
--   SELECT match_id, half, end_time, end_status
--   FROM ktp_matches ORDER BY id DESC LIMIT 4;
