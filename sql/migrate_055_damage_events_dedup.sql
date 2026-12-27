-- ENGINE: mysql (hlstatsx on the data server -- NOT the Supabase editor)
-- KTP HLStatsX Migration 055: dedup guard on ktp_damage_events.
--
-- STATUS: APPLIED to production 2026-12-02.
--
-- Apply once as: sudo mysql hlstatsx < migrate_055_damage_events_dedup.sql
-- Idempotent: every step is skipped once uniq_damage_producer_sequence exists.
--
-- DEPLOY ORDER: before or after the daemon that pairs with it; both orders are
--   safe. The daemon's damage INSERT now ends ON DUPLICATE KEY UPDATE id=id, which
--   is a plain INSERT until this key exists. Apply it first anyway, per the repo
--   rule, so the guard is live the moment the new daemon starts.
--
-- WHY: execNonQuery retries a failed statement once. If the first attempt
--   committed and only its reply was lost, the retry writes the same hit again,
--   and ktp_damage_events had no key to stop it. Migration 028 closed the same
--   hole for ktp_shot_events.
--
-- THE KEY: (server_id, producer_match_id, producer_half, producer_sequence). The
--   producer keeps one sequence space per (match, half), so two different hits
--   can never share a value and a retried hit always does.
--   An untracked hit carries sequence 0, and a pre-sequence producer's rows carry
--   0 or NULL. Those are not unique and must not collide, so the last key part is
--   NULLIF(producer_sequence, 0): NULL is never equal to NULL in a UNIQUE index.
--   That is a functional key part (MySQL 8.0.13+), which adds no visible column.
--   A row whose producer context was not proven has producer_match_id NULL and is
--   excluded the same way.
--
-- LOCKS: ktp_damage_events is InnoDB, so both index builds are online (INPLACE,
--   concurrent DML allowed) and hold the metadata lock only briefly at start and
--   end. The helper index goes first so the dedup DELETE is a seek, not a rescan
--   of every row of the match per row. The DELETE itself is ONE transaction over
--   the whole table, and under REPEATABLE READ it holds next-key locks on what it
--   scans, so the daemon's damage INSERTs wait behind it while it runs. Run it
--   with no match live. A duplicate the live daemon writes between the DELETE and
--   the UNIQUE build fails the build with ER_DUP_ENTRY; re-running the file then
--   finishes the job.
--
-- EXISTING DUPLICATES: a row is deleted only when an earlier row has the same
--   key AND the same hit (attacker, victim, weapon, damage, game_time, epoch),
--   which is what a retried write leaves. An older producer could restart its
--   sequence inside a half (a context that closed and reopened, or a server
--   restart), so two DIFFERENT hits can share a key. Those are kept, and the
--   UNIQUE build then fails with ER_DUP_ENTRY instead of deleting a real hit.
--   Run this first; it must return 0 for the build to succeed:
--
--   SELECT COUNT(*) FROM (
--     SELECT server_id, producer_match_id, producer_half, producer_sequence
--     FROM ktp_damage_events
--     WHERE producer_match_id IS NOT NULL AND producer_sequence <> 0
--     GROUP BY server_id, producer_match_id, producer_half, producer_sequence
--     HAVING COUNT(DISTINCT attacker_id, victim_id, weapon, damage, game_time, event_epoch) > 1
--   ) collided;
--
--   A non-zero answer is a ruling, not a re-run: those groups hold real hits.

SET @done := (SELECT COUNT(*) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='ktp_damage_events' AND INDEX_NAME='uniq_damage_producer_sequence');

SET @have_tmp := (SELECT COUNT(*) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='ktp_damage_events' AND INDEX_NAME='tmp_damage_producer_dedup');
SET @ddl := IF(@done OR @have_tmp, 'DO 0', 'ALTER TABLE ktp_damage_events ADD INDEX tmp_damage_producer_dedup (server_id, producer_match_id, producer_half, producer_sequence)');
PREPARE stmt FROM @ddl; EXECUTE stmt; DEALLOCATE PREPARE stmt;

SET @ddl := IF(@done, 'DO 0', 'DELETE t1 FROM ktp_damage_events t1
INNER JOIN ktp_damage_events t2
    ON t1.server_id = t2.server_id
   AND t1.producer_match_id = t2.producer_match_id
   AND t1.producer_half = t2.producer_half
   AND t1.producer_sequence = t2.producer_sequence
   AND t1.attacker_id = t2.attacker_id
   AND t1.victim_id = t2.victim_id
   AND t1.weapon = t2.weapon
   AND t1.damage = t2.damage
   AND t1.game_time = t2.game_time
   AND t1.event_epoch <=> t2.event_epoch
   AND t1.id > t2.id
WHERE t1.producer_match_id IS NOT NULL
  AND t1.producer_half IS NOT NULL
  AND t1.producer_sequence IS NOT NULL
  AND t1.producer_sequence <> 0');
PREPARE stmt FROM @ddl; EXECUTE stmt; DEALLOCATE PREPARE stmt;

SET @ddl := IF(@done, 'DO 0', 'ALTER TABLE ktp_damage_events ADD UNIQUE INDEX uniq_damage_producer_sequence (server_id, producer_match_id, producer_half, (NULLIF(producer_sequence, 0)))');
PREPARE stmt FROM @ddl; EXECUTE stmt; DEALLOCATE PREPARE stmt;

SET @have_tmp := (SELECT COUNT(*) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='ktp_damage_events' AND INDEX_NAME='tmp_damage_producer_dedup');
SET @ddl := IF(@have_tmp, 'ALTER TABLE ktp_damage_events DROP INDEX tmp_damage_producer_dedup', 'DO 0');
PREPARE stmt FROM @ddl; EXECUTE stmt; DEALLOCATE PREPARE stmt;

-- Verify: the key exists, and no duplicate group remains.
--
--   SELECT INDEX_NAME, NON_UNIQUE, SEQ_IN_INDEX, COLUMN_NAME, EXPRESSION
--   FROM information_schema.STATISTICS
--   WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'ktp_damage_events'
--     AND INDEX_NAME = 'uniq_damage_producer_sequence'
--   ORDER BY SEQ_IN_INDEX;
--
--   SELECT server_id, producer_match_id, producer_half, producer_sequence, COUNT(*) c
--   FROM ktp_damage_events
--   WHERE producer_match_id IS NOT NULL AND producer_sequence <> 0
--   GROUP BY server_id, producer_match_id, producer_half, producer_sequence
--   HAVING c > 1;
