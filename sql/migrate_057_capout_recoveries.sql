-- ENGINE: mysql (hlstatsx on the data server -- NOT the Supabase editor)
-- KTP HLStatsX Migration 057: ktp_capout_recoveries, the record of every final
-- score KTPScoreTracker changed (or tried to change) at timelimit.
--
-- STATUS: APPLIED to production 2026-12-07.
--
-- Apply once as: sudo mysql hlstatsx < migrate_057_capout_recoveries.sql
-- Idempotent: CREATE TABLE IF NOT EXISTS, so a second run is a no-op.
--
-- DEPLOY ORDER: this migration, then the daemon, then KTPScoreTracker enabled
--   in any plugins.ini. The daemon writes this table on KTP_CAPOUT_RECOVERY and
--   KTP_CAPOUT_RECOVERY_FAILED; a daemon ahead of the table loses the row, and
--   the row is the only server-side record of a score the plugin changed.
--   Fielded today the table stays empty: the plugin is disabled fleet-wide.
--
-- WHY. When a team takes the last flag in the same engine frame mp_timelimit
--   fires, the game DLL never adds the capout bonus. KTPScoreTracker detects
--   that at "Final Scores" and adds it through dodx_set_team_score. That
--   mutates a final score, so each outcome is kept here:
--     KTP_CAPOUT_RECOVERY (team "Allies") (bonus "60") (old_score "12")
--       (new_score "72") (cps "5") (matchid "...") (elapsed "0.031")
--     KTP_CAPOUT_RECOVERY_FAILED (team "Allies") (bonus "60") (matchid "...")
--   A failed write carries no scores, so old_score, new_score, cps and elapsed
--   are NULL on 'failed' rows. NULL there is "not sent", never 0.
--
-- half / half_source. The line carries no half. 'context' means the daemon's
--   live match context named this match when the line arrived -- the expected
--   order, since Final Scores fires before the changelevel that ends the half.
--   'interval' means the context was already gone (the half end arrived first)
--   and the half was taken from the match's newest ktp_matches row on this
--   server. An 'interval' row is the case where KTPMatchHandler may have read
--   the scores before the bonus landed, so the half total in ktp_matches can
--   lack it. NULL/NULL: neither resolved.
--
-- event_time is the daemon's receipt NOW() (America/New_York, like every
--   daemon-stamped column); the line carries no producer epoch.
--
-- Volume: at most one row per server per half, and only when a capout lands in
--   the last 2 s of a half. Small InnoDB table, no rebuild of anything else.
--
-- GRANTS: none. No reader exists yet; it is read by hand as root when a final
--   score is disputed. Grant per table, SELECT only, if a consumer appears.

CREATE TABLE IF NOT EXISTS ktp_capout_recoveries (
    id INT UNSIGNED AUTO_INCREMENT,
    server_id INT UNSIGNED NOT NULL,
    match_id VARCHAR(64) NOT NULL,
    half TINYINT UNSIGNED DEFAULT NULL COMMENT '1/2=half, 3+=OT; NULL when neither the context nor ktp_matches resolved it',
    half_source ENUM('context','interval') DEFAULT NULL COMMENT 'context = live match context at receipt; interval = context already gone, newest ktp_matches half used',
    outcome ENUM('awarded','failed') NOT NULL COMMENT 'failed = dodx_set_team_score refused, no points changed',
    team ENUM('Allies','Axis') NOT NULL COMMENT 'the side that capped out',
    bonus INT UNSIGNED NOT NULL COMMENT 'mp_clan_scoring_bonus_<team> at the time',
    old_score INT DEFAULT NULL COMMENT 'team score before the award; NULL on failed rows',
    new_score INT DEFAULT NULL COMMENT 'team score after the award; NULL on failed rows',
    cps TINYINT UNSIGNED DEFAULT NULL COMMENT 'control points on the map; NULL on failed rows',
    elapsed DECIMAL(8,3) DEFAULT NULL COMMENT 'seconds from the last ownership change to Final Scores; NULL on failed rows',
    map_name VARCHAR(64) DEFAULT NULL COMMENT 'the server''s map when the line arrived',
    event_time DATETIME NOT NULL COMMENT 'daemon receipt time',
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,

    PRIMARY KEY (id),
    KEY idx_match (match_id, half),
    KEY idx_server (server_id),
    KEY idx_event_time (event_time)
    -- No FOREIGN KEY to hlstats_Servers: the HLStatsX base tables are MyISAM.
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
COMMENT='KTPScoreTracker timelimit capout recoveries: the audit trail of a final score the plugin changed';

-- Verify, as root:
--
--   SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE
--   FROM information_schema.COLUMNS
--   WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'ktp_capout_recoveries'
--   ORDER BY ORDINAL_POSITION;
--
-- Expect one row per column above. The daemon's startup schema check (KTP_SCHEMA_MISSING) names
-- this table if it is absent.
--
-- After a half where a recovery fired:
--
--   SELECT r.match_id, r.half, r.half_source, r.outcome, r.team, r.bonus,
--          r.old_score, r.new_score, r.elapsed, r.event_time,
--          m.end_time, m.end_status
--   FROM ktp_capout_recoveries r
--   LEFT JOIN ktp_matches m
--     ON m.match_id = r.match_id AND m.half = r.half AND m.server_id = r.server_id
--   ORDER BY r.id DESC LIMIT 5;
--
-- event_time before m.end_time with half_source = 'context' is the order the
-- plugin depends on.
