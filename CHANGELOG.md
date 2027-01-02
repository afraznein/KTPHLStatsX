# KTP HLStatsX Changelog

## [Unreleased]

### Fixed - a half replayed on another map is totalled from the replay alone

Needs a daemon restart with no match live. No migration.

- `ktp_match_stats` added the abandoned attempt's kills, deaths, headshots, team kills, suicides, damage
  and score to the replay's. A half whose `start_time` was moved by a replay (it leads `created_at` by
  more than 30 seconds) is now counted from `start_time`, the stored score is set back to 0 when the
  half moves, and a late headshot refresh keeps the same floor. Every other half is counted as before.
- A player who only played the abandoned attempt stays in `ktp_match_players` and gets a row of zeros.
- A replay on the same map still counts both attempts: its `start_time` does not move.
- A half marked `score_unverified` now keeps that status, as `completed` does. Its match was played to
  the end, so a reset under the same id must not mark it abandoned and let another map take its row.

### Fixed - a half abandoned on one map and replayed on another keeps its capture rows

Needs a daemon restart with no match live. No migration (it reads `ktp_matches.end_status`,
migration 056, already applied in production).

- A 1.3 match id is built from the queue id and the server, so a match reset in its first half and
  started again on another map has the same id and half. The reopen refused it because the map
  differed, and every stream that is checked against the half's interval was dropped (#224).
- It now reopens when the closed half started within one session and its `end_status` says it ended
  without a result: `forcereset`, `cancelled` or an `abandoned` status. `completed`, `expired`,
  `score_unverified` and a missing status are still refused, and so is a half from another session:
  those are the shapes of a reused id, where the row belongs to another match.
- A match end no longer changes the status of a half already marked `completed`. Without that, an id
  typed again after its match finished could be reset, which marked the finished halves `forcereset`
  and let the next start on another map take their row.
- A first half played to its end also qualifies when its second half was abandoned, because the match
  has no result. The log line names the map and start time it replaced.
- The row takes the replay's map and start time. Rows were otherwise stamped with the old map or
  refused for naming the new one, and the half's length would have included the map change.
- **The abandoned attempt's rows stay under the same match and half**, as they do after a replay on
  the same map. Their `event_epoch` is before the row's `start_time`. Where a stream is unique on `producer_sequence` they use up the first
  numbers, so a replay loses about as many rows as the abandoned attempt stored.

### Removed - `deploy.ps1`

- It copied the scripts, SQL and docs to a folder on the workstation that nothing installs from. The data server
  is updated with `ktp-install`, from the bytes on `main` (see the `service-dev` skill). Nothing to deploy.

### Fixed - a kill rebuilt in a half played after an earlier match end keeps its match

Needs a daemon restart with no match live. No migration (it reads `ktp_matches.end_status`,
migration 056, already applied in production).

- A match counted as ended, for every server, once any `KTP_MATCH_END` had named it or it had a
  total. Both are true while a moved match plays its second half on another server, and in overtime
  or a replayed half under an id that already ended once. Kills rebuilt there were stored with no
  match, so they were missing from that half and from the total.
- The question is now asked of the half: it has ended when its `ktp_matches` row on that server has an
  `end_status` other than `expired`. That survives a daemon restart, so the in-memory list of ended
  matches is gone. `KTP_MATCH_END` still runs the match's held markers first, so those keep the tag.
- A replayed half that is reopened also clears its `end_status`; it used to keep the reason the
  aborted run ended until the next `KTP_MATCH_END`.
- `selftest-frag-recovery.pl` now drives the shipped start, half-end and match-end handlers over a
  normal match, a moved one, a restart between and during halves, overtime and a repeated id.

### Changed - the shot row accepts rewind flag bit 7

Needs a daemon restart with no match live. No migration: `ktp_shot_events.rw_flags` is
`TINYINT UNSIGNED`, which holds 0-255.

- `rw_flags` 0-255 is stored; it was 0-127. The engine sets bit 7 (128) while `sv_unlag_percmd` is
  on, and the old limit would have stored flags, depth, want and frame gap NULL for every such shot.
  A value over 255 still voids the whole group.
- **Deploy this before the dodx that passes bit 7.** Today's dodx masks the bit off, so nothing
  changes until then. The cvar defaults to 0.
- Split any figure that spans both settings of the cvar on `rw_flags & 128`. A 0 there also means a
  dodx that masked the bit, so do not read it as "off" for halves before that module.

### Fixed - a kill whose log line was lost is rebuilt from its frag_context marker

Needs a daemon restart with no match live. No migration.

- **A `frag_context` marker that finds no frag row is held, not refused.** The engine's `killed`
  line is the only line a kill produces with no sequence, so the producer cannot re-send it when
  UDP drops it. Its marker is sequenced and re-sent, and carries killer, victim, weapon, both
  positions, `event_epoch`, match, half and sequence. A marker with a validated producer context
  that matches no row now waits `$KTP_FRAG_RECOVERY_DELAY` (12 s) and retries the same match. A
  late kill line in that time is claimed normally.
- **If no row turns up, the kill is rebuilt from the marker through `doEvent_Frag`**, the handler
  the kill line uses, so kills, deaths, skill, streaks, weapon and map counters and match players
  all move. The row is stamped at `event_epoch`, tagged with the marker's validated match and half,
  and left untagged when a `KTP_ROUND_FREEZE` logged before the kill's second was still in force.
  The marker then claims the row as usual. One `KTP_FRAG_RECOVERED` line is logged per rebuilt kill.
- **A kill line that arrives after its kill was rebuilt is not counted again.** For
  `$KTP_FRAG_RECOVERY_GUARD_TTL` (300 s) a kill line on the same server with the same killer and
  victim, logged within 2 s of the marker's `event_epoch`, is skipped and logged as
  `KTP_FRAG_RECOVERED ... late kill line not counted again`. A late line for that death that
  names a different killer (DODX and the engine can credit one death differently) is not stored,
  so the victim dies once; the rebuilt kill is kept and `KTP_FRAG_RECOVERY_CONFLICT` names both
  killers. The guard stays after the first late line, so a second UDP copy of that line is skipped
  too. Its 300 s are counted in the game host's log time.
- **A victim already dead in that second is never rebuilt.** Every kill line and both suicide
  branches note the victim's death by log second, whoever it credits, and a rebuild is refused
  when the victim has any death within 2 s of the marker's `event_epoch`. That memory is kept for
  `$KTP_FRAG_RECOVERY_GUARD_TTL`, since a resent marker can arrive minutes late, and a marker older
  than the memory is refused.
- **A kill for a match whose end already ran is rebuilt untagged**, as a late kill line would
  land, so it cannot sit in a match whose totals are already written. What counts as ended is in
  the entry above. The journal line says so.
- **Not rebuilt (refused as before, with the reason on `KTP_NO_ROW_MATCHED`):** the marker's weapon
  is `mortar` (DODX's unresolved slot), either player has left or resolves to another player id,
  the two are now on one team, the victim already has a death logged within 2 s,
  or a row already carries the marker's producer match, half, epoch and sequence. Markers with no
  producer context, log imports (`--stdin`) and a full queue (256) are refused at once, as before.
- A capture health row for the frag stream and `KTP_MATCH_END` both run that half's or match's held
  markers first, so neither runs ahead of a kill still waiting. A clean shutdown runs every held
  marker before its final flush. A held marker whose server is gone is counted as refused.
- The `frag_context` handling moved verbatim from the dispatch branch into
  `ktpApplyFragContextMarker` so the retry can run it again.
- Rebuilt rows carry no marker of their own: every existing column already has a meaning. Telling
  them apart in SQL would need a new `hlstats_Events_Frags` column (for example
  `frag_rebuilt TINYINT(1) NOT NULL DEFAULT 0`), added in the same single `ALTER` as any other
  Frags change because the table is MyISAM. Until then the journal line names each one by match,
  half and sequence.
- New selftest `scripts/selftest-frag-recovery.pl`, run in CI.

### Added - shot rows store `frame_gap`, how late the server frame that ran the shot was (migration 058)

Needs migration 058 applied first, then a daemon restart with no match live: the batched shot
INSERT names the column, so a daemon ahead of the migration loses every shot row.

- stats_logging 1.40.0 appends `frame_gap` to the shot line: `realtime - oldrealtime` of the
  frame that ran the shot's command, in microseconds (KTP-ReHLDS `ktp_rewind_frame_v1`). It is
  stored in `ktp_shot_events.frame_gap` (`MEDIUMINT UNSIGNED`). It rides the rewind record, so it
  is NULL wherever `rw_flags` is NULL, but it does not need `rw_flags` bit0. The producer's `-1`,
  a value past the 0-999999 clamp, a non-integer and an absent property (older producers) all
  store NULL. No `KSC_SCHEMA_CONTRACT` bump.
- `selftest-shot-hitgroup-rewind.pl` covers the new column and migration 058.

### Added - KTPScoreTracker's log lines have a handler, and a capout recovery is stored

Needs migration 057 applied first, then a daemon restart with no match live. KTPScoreTracker
stays disabled on the fleet until one real timelimit half proves plugin and daemon together.

- **`KTP_CAPOUT_RECOVERY` and `KTP_CAPOUT_RECOVERY_FAILED` are stored in
  `ktp_capout_recoveries`** (migration 057): match, half, team, bonus, the score before and
  after, the control-point count and the seconds since the last flip. A failed award has no
  scores and stores them NULL. The line carries no half, so it comes from the live match context
  (`half_source = 'context'`) or, if the half end already cleared it, from the match's newest
  `ktp_matches` half on that server (`'interval'`). An `'interval'` row means KTPMatchHandler
  may have read the half's score before the bonus landed. A line with no match id, a team other
  than Allies or Axis, or a bonus that is not a positive integer is dropped and reported.
- **`KTP_CP_CAPTURED`, `ktp_cap_score` and `ktp_cap_summary` are consumed without a row.**
  `ktp_flag_state_events` and `ktp_score_events` already hold the same facts from stats_logging,
  with producer clocks. Before, the two player lines fell through to the generic action path,
  which raises an unresolved-action alarm because no `hlstats_Actions` row exists for them.
- New selftest `scripts/selftest-scoretracker-events.pl`, run in CI: routes each line through
  the dispatch chain's own regexes in order, runs the shipped handler on lines in the plugin's
  exact format, and holds migration 057's columns to the handler's INSERT and the startup
  schema check.

### Fixed - an expired match closes its half, a rebuilt context must be confirmed, and the unaggregated alarm fires only on real losses

Needs a daemon restart with no match live. No migration (migration 056's `end_status` must already
be applied, which it is in production).

- **An expired context closes its `ktp_matches` half.** When a context goes 30 minutes with no line
  naming its match, the daemon now sets that server's open row for the match and half to
  `end_status = 'expired'` and `end_time` = the last line that named it, then writes and drops the
  match's in-memory scores (unless another server still holds the same match id; a failed write
  keeps them for the shutdown flush). The close never moves `end_time` before `start_time`. Before,
  the row stayed open for good: the live-match precheck reported it as live, a restart could rebuild
  from it, and the half's score waited for a clean shutdown. A closed half refuses later producer
  lines for it, so if a line names the match again (a long pause or a log outage, not a lost end)
  the daemon reopens the half, restores the context and raises a second `KTP_CONTEXT_EXPIRED`
  saying the first was wrong.
- **A context rebuilt after a restart is provisional.** It expires after 11 minutes
  (`$KTP_REBUILT_CONTEXT_DEADLINE`) unless a line names the match, which lifts it to the normal
  30-minute ceiling. A live half names its match every few seconds; 11 minutes clears two
  back-to-back 5-minute tech pauses, the longest a live half goes without naming it. Before, a half
  whose end was lost during the restart tagged inter-half warmup or pub frags into the match for up
  to 30 minutes.
- **`KTP_MATCH_UNAGGREGATED` fires only on a real loss.** It reports a match whose end was lost
  (`end_status` NULL or `expired`), or whose end arrived with rostered players and no totals row (a
  failed aggregation). A match that ended with no enemy frag, such as an early cancel, has nothing
  to aggregate and is no longer reported. The alarm text says which case it is.
- **A restart no longer re-raises every unaggregated match of the last day.** The first scan runs
  one interval after start, once live servers have rebuilt their contexts, and raises one summary alarm naming what was already missing, without moving
  `unaggregated_matches=`; later scans report new matches as before.
- **`KTP_HEALTH` prints when a counter changes**, not every 5 minutes while any is non-zero. The
  ingest monitor reads the last line in its window as lifetime totals, so it is unaffected.

### Fixed - a stored half score adds up across restarts, and a score-only row no longer reads as a played half

Needs a daemon restart with no match live. No migration.

- **Every per-half score write now adds to the stored score.** `ktpPersistMatchScores` used to
  replace it, and the accumulator starts empty after a restart, so a half-end write after a restart
  overwrote what shutdown had written for the same half. It now adds (`score = COALESCE(score, 0) +
  VALUES(score)`) and drops what it wrote from memory, at `KTP_HALF_END`, `KTP_MATCH_END` and
  shutdown alike; the match-end per-player `UPDATE ... SET score` is gone and calls the same helper.
  It reads `ktp_match_players` first: a player not listed yet keeps the score in memory for a later
  write, and an unreadable list or a failed write keeps everything.
- **A score-only half row holds `NULL` counts, not zeros.** Between `KTP_HALF_END` and
  `KTP_MATCH_END`, and for good when the end is lost, the row the score write creates used to read
  `kills = 0`, `deaths = 0`, `damage = 0`. Those columns are now written `NULL`; aggregation sets
  them at match end and leaves the score alone.
- **A half that fails to aggregate leaves the match without a totals row**, with an `SQL_ERROR`
  line, so the unaggregated-match scan still reports it instead of a total summed over score-only
  rows.

### Added - alarms for rows the dedup keys discard, and for columns the database lacks

Needs a daemon restart with no match live. No migration.

- **A game server that restarts inside a half raises `KTP_SEQUENCE_RESTART`, per stream.** The
  damage, shot and shot-miss dedup keys each include the producer's per-stream sequence, which
  starts again at 1 in a new game-server process. When the same match and half carry on (a crash,
  then the same queue id replayed on the same server), every row numbered at or below that stream's
  old high-water mark collides with a stored row and is discarded with no log line. The daemon now
  spots a sequence that goes back while the producer clock moves forward, and raises one alarm per
  stream naming the stream, server, match, half and how far the collisions can reach. The counts
  ride the `KTP_HEALTH` line as `damage_seq_restarts=`, `shot_seq_restarts=` and
  `shot_miss_seq_restarts=`. The keys are unchanged, so those rows are still lost; this makes the
  loss visible. The marks are bounded at 512; a full table drops marks idle past the 30-minute
  context ceiling, then only the least recently seen one.
- **At startup the daemon checks the columns it writes.** One `information_schema.COLUMNS` read,
  under a 10 s execution-time hint, covers every `ktp_*` table the KTP paths write, the KTP columns
  on `hlstats_Events_Frags` and `hlstats_Events_PlayerActions`, and the stock event batch columns.
  Each missing column raises `KTP_SCHEMA_MISSING` by name (a missing table raises one alarm), and a
  read that fails raises `KTP_SCHEMA_UNCHECKED` and counts toward `sql_failed=`. It never refuses
  to start.
  `scripts/selftest-schema-columns.pl` holds the list to the shipped INSERTs and UPDATEs.

### Fixed - a database blip no longer kills the daemon, and a lost match end no longer tags later play

Needs migrations 055 and 056 applied first, then a daemon restart with no match live.

- **A failed read retries once and returns undef instead of dying.** `doQuery` used to `die` on any
  failed SELECT, which lost every in-memory queue and every server's match context. It now has the
  retry-and-report shape `execNonQuery` already had: one retry, an `SQL_ERROR` line, the
  `sql_failed`/`sql_retried` health counters, then undef. The KTP readers treat undef as "could not
  prove": the producer-interval proof, the replayed-half reopen, the objective and grenade dedup
  reads, the frag-context skip read and the startup actions check all fail closed. A match end whose
  half list cannot be read is left unaggregated instead of writing an all-zero total. Upstream
  callers that do not check for undef still stop the process, now after a retry.
- **A match context ends after 30 minutes with no line naming its match.** Every line carrying
  `(matchid "<id>")` keeps it alive, and a live half sends several a second. Past the ceiling the
  housekeeping pass drops it and raises a `KTP_CONTEXT_EXPIRED` alarm, so a lost `KTP_MATCH_END`
  or a game server that died mid-match no longer tags pub and warmup frags into the finished match.
- **A daemon restart mid-half rebuilds the match context.** The first line from each server reads
  its open `ktp_matches` row and restores `match_id`/half, but only when it is the server's single
  open row, on the current map, and younger than the same 30-minute ceiling.
- **`ktp_matches.end_status` records why a match ended** (migration 056): `completed` for a bare
  `KTP_MATCH_END`, otherwise the status or reason the handler named (`cancelled`, `forcereset`,
  `abandoned`, ...). Every kind is still aggregated the same way.
- **Matches that never aggregated are reported.** Every 5 minutes the daemon looks back one day for
  matches with no `ktp_match_stats` totals row and an hour of quiet, raises one
  `KTP_MATCH_UNAGGREGATED` alarm per match and counts them as `unaggregated_matches=` on the
  `KTP_HEALTH` line. It never aggregates them itself.
- **Per-half scores are written at `KTP_HALF_END` and at shutdown**, so a restart no longer zeroes
  `ktp_match_stats.score` for the halves before it. Only players already in `ktp_match_players` get
  a row, and the aggregation upsert leaves the score alone.
- **A retried damage write can no longer double a hit** (migration 055). The ledger INSERT ends
  `ON DUPLICATE KEY UPDATE id=id` against a unique key on
  `(server_id, producer_match_id, producer_half, NULLIF(producer_sequence, 0))`, the same guard
  migration 028 gave shots. Untracked and legacy hits, which carry sequence 0, are outside the key.
- **A failed batch INSERT costs only its bad rows, and says how many.** After a batch fails twice,
  each row gets one attempt of its own, and one `SQL_ERROR` line gives stored and lost counts plus
  the first error. This covers the stock `hlstats_Events_*` batch, which used to drop up to 100 rows
  with no count, and the shot, shot-miss and position batches. A database that refuses the first
  three rows outright is treated as down and the rest are counted lost.
- **The late-headshot refresh runs only within 30 s of a `KTP_MATCH_END`/`KTP_HALF_END` on that
  server.** It used to run two reads of `hlstats_Events_Frags` on every untracked frag_context.
- **The three match-boundary lines have one dispatcher.** The plugin-prefixed and bare branches had
  drifted: only the bare one printed the `KTP_DEBUG ... parsed` lines, and the plugin-prefixed
  `KTP_HALF_END` never parsed its properties, so it did nothing.
- **CI runs the selftests that ran nowhere:** `selftest-wave1-additive-fields.pl` and
  `selftest-wave2-streams.pl` in `capture-contract-selftests`, and `selftest-flag-capture-backfill.py`
  with `KTP_SELFTEST_MYSQL_IMAGE=mysql:8.0` in the MySQL job. New: `selftest-match-context-lifetime.pl`
  and `selftest-write-path-recovery.pl`.

### Fixed - capture gap repair resent only the first sequence of every request

`ktpFlushResendRequests` sent `ktp_capture_resend <stream> 192,193,...` unquoted. The engine tokenizer
(`COM_Parse`) makes `,` a token of its own, so the producer's `read_argv(2)` saw only `192` and every
later sequence in the request stayed missing. Measured 2026-11-24 on one half: 19 requests asked for 58
sequences and 19 lines came back. The list is now sent quoted, which the tokenizer keeps as one argument
and the producer's existing comma loop already splits; no plugin change is needed. New
`selftest-capture-resend-tokenizer.pl` runs the real request through replicas of `SV_Rcon`,
`Cmd_TokenizeString`/`COM_Parse` and `ksc_cmd_resend`. Needs a daemon restart to take effect.

### Fixed - three stats traps had no home

`CLAUDE.md` now records: drops on the daemon's UDP socket with a full-size buffer mean a stalled reader
(usually a MyISAM read lock), not a small buffer, so `rmem_max` is not the fix; a `tgt_shift` figure
pooled across the estimator A/B must be split on `rw_flags` bit 5 before it is cited; and the
`weaponstats` score is a cross-check only, not a source for the scoreboard or the stats export.

### Fixed - the CONVERT-literal and `_bin` collation traps had no home

`CLAUDE.md` now records two `match_id` collation traps found while making BINARY match-id tests
index-usable in KTPInfrastructure: a `CONVERT(… USING utf8mb4)` literal is `utf8mb4_0900_ai_ci` with
IMPLICIT coercibility, so comparing it to `ktp_matches.match_id` raises ERROR 1267, and a plain twin
against a `utf8mb4_bin` column compares in `_bin` and misses `ktp_matches`' index unless it carries
`COLLATE utf8mb4_unicode_ci`.

### Fixed - CHANGELOG.md had two `[Unreleased]` headings, and four stats traps had no home

The second `## [Unreleased]`, sitting between 0.3.4 and 0.3.3, held migrations 003-010 that shipped
without a version cut. It is now `## [Unversioned]`, so only the heading at the top of the file matches
`[Unreleased]` and a first-match insert can no longer land in the wrong block.

`CLAUDE.md` now records four traps that lived only on the board: `information_schema.TABLES.UPDATE_TIME`
is cached for a day, so it cannot show whether a table is idle; a game host whose clock runs ahead
of the data server loses the last rows of each half; the migration-048 verify query cannot see hand
signals with a NULL `match_id`; and the Lane-B migration section described a workflow that no
longer exists.

### Changed - the move census stores untracked windows, labelled, instead of refusing them

Ruled 2026-11-02. A `move_census` marker carrying the producer's untracked sentinel -- `matchid "-"`,
`half 0`, sequence 0 or absent -- is now admitted without a capture manifest and stored as
`match_id NULL`, `half 0`, `producer_sequence NULL`. Until now dispatch authorised every move marker
against a manifest, and `ktpCaptureContextKey` refuses half 0, so the schema's `0=no match context`
could never be written: play outside a tracked half -- warm-up, pubs, the gap between halves -- was
unmeasured, and for that population this table is the only duck evidence there is.

This loosens "a valid manifest is the only allocator" for ROWS, and says so at the gate. It does not
loosen it for state: the untracked path mints no context key, no manifest entry and no sequence slot,
so the memory bound the rule protects still holds. `ktpCaptureContextKey` itself is unchanged, so no
other stream's gate moved.

Three things the admission refuses to do, each held by `selftest-move-census.pl` running the shipped
handler: it accepts exactly the sentinel (an empty match id, `half "00"` or a non-zero sequence is a
broken marker and is dropped as before); it never stamps an untracked window with the daemon's own
receipt-time match context, which would label warm-up as match time; and it requires a well-formed
`event_epoch`, the check that keeps `event_time` off `FROM_UNIXTIME(0)` when no match interval proves
the clock.

Tracked rows are byte-identical. A before/after replay of the handler lifted from `origin/main` and from
this branch over 32 tracked fixtures (16 marker shapes, with and without a live daemon match context)
produced the same status and the same SQL for all 32, and two seeded mutations were each caught by it.

Inert until the producer emits the sentinel (`stats_logging`, a separate `KTPAMXX` change), and that
order is load-bearing: a producer that ships first has every untracked line refused here, silently.

**Readers:** a tracked figure must now say so -- `match_id IS NOT NULL`, or a join to `ktp_matches`. A
read bounded only by time or player mixes the two populations with no error. No schema change; the
columns already allowed this. Migration 038's note that the state is unreachable is rewritten in the
same change, as it asked to be, and 042's pointer to it is corrected. Both DDLs are byte-identical.

### Fixed - a half's start and end come from the producer's clock, not from when the daemon read them

`ktp_matches.start_time` was this daemon's `NOW()` at the moment it processed `KTP_MATCH_START`,
while every capture event carries the producer's `event_epoch` and is proved against that interval.
Any ingest backlog of a second or more therefore put the go-live snapshot before the half's start,
and those rows were rejected as *found 0 event-time match intervals* -- 282 rows over 12 streams on
one NY1 half with a 25 s backlog, none with a 0 s one.

KTPMatchHandler 0.10.185 appends `(event_epoch "N")` to `KTP_MATCH_START` and `KTP_HALF_END`. Both
handlers now write `FROM_UNIXTIME(N)` when N is within 120 s behind and 2 s ahead of this clock, held to
`NOW()` if it is ahead at all (the resolver refuses an interval that starts after its own proof clock).
An end is `GREATEST(start_time, ...)`, so it can never precede a start that fell back to a late
`NOW()`. The half-2 start that closes a half 1 whose `KTP_HALF_END` was lost uses the same clock.

A line with no epoch -- every producer before 0.10.185 -- writes exactly the old SQL, so this is inert
until the plugin ships, and the plugin is harmless to a daemon without this change. An epoch that is
malformed or out of bounds falls back to `NOW()` and raises `KTP_BOUNDARY_CLOCK` through `printAlarm`,
at most twice a half. No grace was added to the resolver: the backlog reached 25 s, and a grace that
wide would weaken the reused-id refusal.

`ktpReopenReplayedHalfInterval` is unaffected. It runs before the upsert, reads `start_time` only for
its session-age bound, and the upsert still never refreshes `start_time`, so a replayed half keeps its
first start. `selftest-boundary-event-epoch.pl` runs the shipped handlers, the reopen and the resolver
against a fake `ktp_matches` that evaluates the boundary expressions, and reproduces the 25 s rejection
before showing it resolve.

### Added - selftest-frag-context.pl now pins the marker's width

That file checked everything the daemon DOES with a frag_context marker and nothing about the marker
arriving whole. The producer's ring truncates silently, a truncated line stops matching the dispatch
regex, and the loss then reads as missing context rather than as an error -- which is how the
life-boundary stream lost its sequence field. `selftest-move-census.pl` already carried that pin for
its own stream; this is the same block for this one, and it lands with the causal parent property the
producer is adding.

Two things make the pin worth more than its length suggests.

IT PINS 997, NOT 1,024. `KSC_BUF_LINE_LEN` is the producer's ring and it is the wrong number: the
line leaves through `log_message()`, and ReHLDS's `Log_Printf` formats into 1,024 bytes that already
hold a 25-byte timestamp, the newline and the terminator. Asserting the ring passes while the real
line truncates. Both assertions are present, and a padded worst case was shown to break only the
997 one -- so the test fails on the ceiling that binds.

IT PINS THE RESERVED GEOMETRY, NOT TODAY'S. Every numeric field renders a full-width Pawn cell, both
position variants are present, and the causal parent is at the widest sequence the producer can mint.
Pinning what a live kill happens to carry would pass today and say nothing about the next field added
to the format.

`getProperties` and `ktpLinkSeqOrNull` are lifted out of `hlstats.pl` and executed rather than
mirrored, same as the payload block above them: a reimplementation of the 0-is-not-a-parent rule
would pass against a reverted daemon. The absence case is checked from both sides -- an unparented
marker carries no property at all, and the shipped helper turns that into NULL rather than a parent.

### Fixed - a replayed half now gets a match interval that holds its own events

A half whose interval had already been closed could start again — a replay the same evening — and
`doEvent_KTPMatchStart`'s upsert refreshed neither `start_time` nor `end_time`. The row therefore kept
the aborted interval, and `ktpResolveProducerEventContext` found no interval containing the replay's
event epochs, so every event-time-gated stream in that half was dropped: position, shots, life
boundaries, player state and grenade entities. The games were played and the rows are simply absent;
a half captured without an interval cannot be re-derived afterwards.

The shape it was measured in is an eight-second interval in front of a half whose markers run
twenty-two minutes past it. Nothing refused that, and nothing reported it either — the drop is per
stream, inside the resolver, and the match row looks ordinary.

`ktpReopenReplayedHalfInterval` runs before the upsert and clears `end_time` on a half that is
starting again. It deliberately does **not** touch `start_time`: the half owns events from before the
replay began, and moving the lower boundary forward would push those outside their own interval —
the same loss by another route. It is also what keeps a duplicated log line inert, since a duplicate
arrives while the interval is still open and so finds nothing closed to reopen.

A match id reused by two genuinely distinct matches is the shape this resembles, and it must keep
failing closed rather than have a foreign match's row relabelled onto it. Two bounds separate them,
and both are measured properties of the collision rather than guesses: the interval's `map_name` must
equal the map the half is starting on, and its `start_time` must be inside one session
(`$KTP_REPLAY_REOPEN_MAX_AGE`). A reuse inherits an interval from an earlier month, so the age bound
holds even where the maps happen to agree — and the age is read from `start_time`, not `end_time`,
because an inherited interval left open gets closed by tonight's match end and would otherwise look
recent.

Both refusals are now logged by name. A declined reopen is the collision shape, and until now it was
indistinguishable from a half that never had a row at all. A successful reopen logs the aborted
interval's length, which is the only forensic this daemon holds for what closed it early; the trigger
itself is only in the game server's own log.

No schema change, so there is no apply ordering to get wrong and nothing is inert until an operator
runs something. `scripts/selftest-replayed-half-interval.pl` lifts the shipped code and exercises
both directions of each bound, including the two sides of the session boundary; it is enumerated in
`corpus-regression.yml`, because a selftest that is committed and not listed there never runs.

Deploy: `systemctl restart hlstatsx.service`, in a match-free window, and verify `MainPID` changed.
A SIGHUP will not load it — `HUP_handler` re-reads the database config and keeps running the old
code, and every file-based check passes through that.

### Added - the daemon now persists the causal parent links migration 054 made room for

Migration 054 added the columns; nothing wrote to them. The daemon reads two new optional producer
properties, `causal_parent_life` and `causal_parent_frag`, and persists them to
`hlstats_Events_Frags.causal_parent_life_sequence` and the two matching columns on
`ktp_assist_events`.

No parser change was needed. Both arrive in the existing property hash, so this is plumbing plus one
helper, not a new line format.

`ktpLinkSeqOrNull` sits beside `ktpAngleOrNull` and `ktpNonNegOrNull` because it does the same job
for a different sentinel. A link is a `producer_sequence`, and `0` on that wire already means
*untracked* -- so only a positive integer is a parent and everything else becomes NULL. Storing a 0
would have been indistinguishable from a real untracked sequence, and since the untracked path is
rare that confusion would have sat unnoticed for a long time. The pattern is anchored `/^\d+\z/`,
not `\Z`, so a trailing newline cannot slip through as a valid sequence.

Replay behaviour comes from the storage rather than from new code, which is why there is none. The
assist insert is `INSERT IGNORE` against `uk_ktp_assist (server_id, match_id, half, assister_id,
victim_id, game_time)` -- a key that does not include `producer_sequence` -- so a replayed marker
dedupes on real identity and the stored links are retained rather than overwritten. The
`frag_context` update is already bounded by `AND frag_context_recorded = 0`, so it claims a row once.
Both are what the spec asks for: replays idempotent, original link values kept, a conflicting replay
rejected. The duplicate-ignored log line now reports the links the replay carried, so a mismatch is
traceable without a SELECT on every duplicate.

This half is inert until the producer emits the properties. That is deliberate and it is the safe
ordering: a daemon ahead of its producer simply writes NULL, while a producer ahead of its daemon
would emit fields nothing reads and lose them silently.

Deploy: `systemctl restart hlstatsx.service`, in a match-free window, and verify `MainPID` changed.
A SIGHUP will not load this: `HUP_handler` calls `reloadConfiguration` and nothing else, so a HUP
re-reads the database config and keeps running the old code. That failure is silent and every
file-based check passes through it -- new script on disk, correct md5, clean install report, unit
active, none of the new code running. The daemon is a single fleet-wide process, so the restart
drops ingest for every instance; between halves if play is on.

### Added - migration 054: the two causal parent links a death group already observes but could not record

`docs/TELEMETRY_CAUSAL_LINKS_V1.md` has described these links since it was written and nothing at
either end implemented them, so a frag and the assists credited beside it have never been tied to the
life-end they belong to. A consumer wanting the death group has had to infer it from timestamps,
which is exactly what the producer already knows and was throwing away.

`hlstats_Events_Frags` takes one column, `causal_parent_life_sequence`: the life-end observed in the
same death hook as the frag. `ktp_assist_events` takes that column and a second,
`causal_parent_frag_sequence`, for the frag queued by that same hook, plus
`idx_assist_causal_life (match_id, half, causal_parent_life_sequence)` so the group can be read from
the assist side.

**Each column names its referent's event type, and that is load-bearing rather than verbose.**
`producer_sequence` on these streams is per-event-type, not producer-global:
`ksc_next_type_sequence` draws from one counter per stream and each resets at the half. So a life-end
marker and a frag marker in the same match and half routinely carry the same integer while being
unrelated events, and the resolving key is `(server_id, match_id, half, EVENT_TYPE,
producer_sequence)`. Collapsing the two columns into one generic `causal_parent_sequence` reads
tidier and makes every link unresolvable. The spec's own key omits both the event type and
`server_id`.

**A link column holds NULL for "no parent", never 0.** Zero is already taken: it is the untracked
sentinel these streams store when a producer sequence is unavailable, and the daemon hardens a
missing value to a stored `0` rather than a NULL. The sentinel has never fired on either table, which
is why a 0-for-NULL mistake here would sit invisible for months instead of failing.

Only `hlstats_Events_Frags` gets a single column and no index, deliberately: it is MyISAM at roughly
two million rows, so an `ADD COLUMN` there copies the whole table under a write lock, and every
column added is another copy.

**Deploy order: the Lane B harness entry, then migration 054, then the daemon.** The harness errors on
any migration it has no apply position for, so `KTPInfrastructure` had to learn about this file before
the migration could pass its own corpus check (KTPInfrastructure#806). The daemon comes last because
schema ahead of code is inert, while code ahead of schema loses data silently. The producer leg is not
written yet; the wire property names are frozen in the migration's header so the three repos agree
when it is: `causal_parent_life` on frag context and assist, `causal_parent_frag` on assist only.

### Added - the `shot_miss` stream and migration 052: a shot that hit nobody now records something

`dodx_get_shot_miss` and `dodx_get_shot_traces` have been fielded on all 24 instances since the
dodx `2.7.33.6004` activation on 2026-10-22 and nothing consumed either one. The shot row cannot
hold what they expose: its whole diagnostic group -- target state, ping/loss, trace mechanics,
hitgroup -- is stamped from inside the player-hit filter, so a shot that resolved against the world
carries sentinels across all of it and its ray is lost with them. That is the population the
zero-spread counterfactual needs most, because a shot that missed is the only one with a
counterfactual to ask about.

`ktp_shot_miss_events` (migration 052) takes a row per usercmd in which the shooter owned a trace:
the ray's start, where it was aimed and where it stopped, the fraction, the trace flags, what it
resolved against, the weapon held at trace time, and how many traces that cmd owned. It joins
`ktp_shot_events` on `(server_id, match_id, half, shot_sequence)` against that table's
`producer_sequence`, so the map, position, angles and weapon state are not duplicated.

A separate table because the wire could not carry it: the shot line's worst case sits inside fifty
bytes of the ceiling where ReHLDS's `Log_Printf` truncates it, and the ray is three coordinate
triples.

**NULL discipline, which differs per group and is the easiest thing here to get wrong.** `trace_frac`
is the ray group's presence key, and the native says why in terms: a real fraction is 0-10000 and a
world coordinate has no out-of-range value to test instead. `cmd_traces_any` has its OWN key -- it is
a separate stash on the same cmd and survives when the ray does not, so a count with no ray is a
legitimate row. `trace_ent` and `trace_weapon_id` are SIGNED, because -1 is real data on both once a
ray exists and is the array's pre-read fill when it does not; the presence key is what tells those
apart. The coordinates land NULL together or not at all -- an absent ray arrives as an empty field
and must never become `0 0 0`, which is a legal world coordinate. `trace_flags` 0 is real.

⚠️ `trace_flags` bit3 means the cmd's first trace hit a PLAYER, so that row is not a miss at all.
Those rows are stored rather than filtered: the native declines to make that call, and filtering
producer-side would make the table's population a producer guess instead of a stored fact. Filter on
`trace_flags & 8` at read time.

No schema ordinal: the capability bit is the gate, as for `move` and `aim_vis`, so a producer without
it loses only this stream rather than having its whole manifest refused.

🔴 **The daemon must land before the producer is FIELDED, which is a stronger constraint than this
stream's own rows.** `ksc_emit_health` loops the producer's whole event enum, so a plugin that gains a
stream emits a health row for it whether or not it announces the capability -- and a type missing from
the capture-health allow-list is rejected for the WHOLE half, taking every other stream's accounting
with it. `move` did exactly that on 2026-09-29. `KTPInfrastructure`'s
`CAPTURE_EVENT_TYPES_OPTIONAL` needs the name for the same reason, and first.

`scripts/selftest-shot-miss.pl` pins the stream in all nine hand-maintained whitelists plus the three
drain points, and runs the shipped handler over the row discipline above. Every one of 27 mutations
reds at least one of its assertions -- including deleting the stream from each whitelist in turn,
zeroing an absent ray, gating the trace count on the ray, making `trace_ent` unsigned, dropping the
dedup key, and executing a `GRANT`. Two of its own assertions were wrong first and mutation caught
both: one matched the comment that explains a rule rather than the statement that obeys it, and one
needle appears at two sites, so it passed with the site under test deleted.

It also pins a DELIBERATE exclusion that reads exactly like a missed tenth site: the
identity-unresolved rejection path keeps its own shorter whitelist, and `shot`, `move_census` and
`aim_vis` are all already absent from it, so adding `shot_miss` there would change this stream's
behaviour relative to every sibling it was modelled on.

🔴 **Reading-end obligation.** A new `ktp_*` table is unreadable by the analytics and API accounts
until a per-table `GRANT SELECT` is applied, and the symptom is not "denied": `information_schema`
hides a table the asking account cannot see, so a probe reports it ABSENT and the reader concludes
the migration never ran. Three tables have been lost that way. The grant is staged for the operator
rather than run in the migration, where `ERROR 1410` on a missing account would break a fresh install
and the parity container.

### Fixed - migration 051 said "not applied" within hours of applying, and its SIGHUP is still owed

The same class as 045-049 below, caught one file later and one day after that sweep: 051's
authorship-time `STATUS:` line still read "proposed, not applied" while `own_weapon_kill` was already
live in `hlstats_Actions`. Confirmed by effect on 2026-10-30, not inferred -- this file's own verify
SELECT returns the `own_weapon_kill 1 0` it was written to print, the row is id 794 and
`MAX(id)` sitting immediately after 049's 27 voicemenu rows, and `own_weapon_kill` appears 0 times in
`install.sql` and `ktp_schema.sql` against positive controls in the same read (`hlstats_Actions` 4,
`Target_Bombed` 3) and a `voicemenu` negative at 0, so the row came from a migration rather than the
install.

This one's provenance is weaker than any of 045-049, stated rather than flattened: **the apply sitting
was not recorded anywhere** -- no `dpl-c8b6` tick, no CHANGELOG sentence written at the time, and no
copy of the file on the data server. 049 at least had a sentence after the fact. Who ran it is not
recoverable; that it ran is.

The STATUS line also now records what the old one implied was fine and is not: **the SIGHUP half of
this migration's own DEPLOY ORDER had not happened.** `Reading database config` appears 0 times in the
hlstatsx journal since 2026-10-30 19:00 ET across 39,116 lines, against 1 occurrence in the 2026-10-27
daemon-start window as the control, with the daemon PID unchanged and `NRestarts` 0. The action cache
does not carry this code yet, so the reload is owed before `stats_logging` 1.35.0 is fielded. Nothing
is being lost in the meantime: the fleet runs 1.33.0, 24/24 by md5 (`7aed80db3390c3d9b736dc22e0fc2161`).

Comment-only -- the executable SQL is unchanged. Migration 050 is still untouched and still correct:
`tgt_shift` is absent from `ktp_shot_events` (43 columns, `rw_want` present as the control), so its
"proposed, not applied" describes production.

### Fixed - migrations 045-049 said "not applied" after they had all applied

Every one of them carried an authorship-time `STATUS:` line and none was updated at apply time, so
the file an operator reads to decide whether to run something said the opposite of the truth: 045
applied 2026-10-20, 046 2026-10-20, 047 2026-10-23, 048 2026-10-24, 049 2026-10-25. Each STATUS line
now carries the apply date and the evidence that settles it -- ledger row, file md5 verified on both
ends, or the schema/row read taken afterwards -- and 049 says plainly that its evidence is weaker than
its siblings' (a CHANGELOG sentence written after the fact, no `dpl-` row of its own), with the query
to re-derive it.

048's DEPLOY ORDER also named `stats_logging 1.32.0` as the producer to ship next. The `signal_` hook
does first exist in 1.32.0, but **1.32.0 was never fielded**: 1.32.1 shipped 2026-10-26 and the fleet
runs 1.33.0, 24/24 by md5 on 2026-10-28. Read it as provenance, not as a build anyone can observe.

Comment-only -- the executable SQL of all five files is byte-identical to `origin/main` with comment
lines stripped. Migration 050 is untouched: its "proposed, not applied" is correct.

### Added - migration 051: `own_weapon_kill`, a player-vs-player action

What KTPAMXX `stats_logging` 1.35.0 logs when a player is killed with their own gun -- one they spawned
with, dropped, and someone else picked up. Same row shape as 003's `assist` (PlayerPlayerActions only,
reward 0), idempotent. No daemon code; apply, SIGHUP, then 1.35.0.

### Added - shot rows store `tgt_shift`, how far the rewind moved the victim (migration 050)

stats_logging 1.34.0 appends `tgt_shift` to the shot line. It is how far the shooter's
lag-compensation rewind had moved the victim from where the victim really was when the shot was
judged, in units, read from the engine's `ktp_rewind_shift_v1` at trace time. It is the "died
behind the wall" a victim feels, measured per hit. The value rides the target group: it is stored
only when `tgt_dead` is, 0 is real, and the producer's -1 and anything past the 0-9999 clamp
store NULL. A producer before 1.34.0 sends nothing and the row lands NULL. No schema-contract
bump: the property is read by name.

**Deploy order: migration 050, then this daemon.** The batched shot INSERT names `tgt_shift`, so
a daemon ahead of the column loses every shot row. The producer can go in any order.

### Fixed - a config reload now clears the unresolved-action tally it just invalidated

`%g_ktpUnresolvedActions` was cleared only at process start, so `reloadConfiguration`
(SIGHUP, and the frontend's `RELOAD`) rebuilt the action cache while leaving in place every
verdict reached against the old one. Migrations 045 and 048, and 049's DEPLOY ORDER, all
prescribe that SIGHUP as the way to make newly seeded codes resolvable without a restart --
but the tally the hourly ingest monitor alerts on survived it, so a correct seed plus the
documented reload could not clear the alert and only a daemon restart would.

Measured on the data server: after 049 was applied and SIGHUP'd on 2026-10-25 the daemon
(same PID since 2026-10-24 16:03) still reported `unresolved_actions=4` every hour, and all
four codes were ones that must never be in `hlstats_Actions` -- `voice_menu1`/`2`/`3`, the
menu-opens 045 deliberately excludes and which KTPAMXX `stats_logging` 1.32.1 stopped emitting
when it went live fleet-wide, plus `voice_bazooka`, a player's own bind that is absent from
`dod.so` (33 distinct `voice_*` tokens in the binary; the only `voice_bazooka*` string there is
`voice_bazookaspotted`). The daemon logs each code's FIRST sighting only, and no fifth code has
appeared since 2026-10-25 16:00, so the set the count reports has been frozen for over a day
-- and its "Seed the table" remedy was wrong for every member of it.

### Added - migration 049: the 27 DoD voice-menu picks as their own actions

`voicemenu_negative` and 26 more: what KTPAMXX `stats_logging` 1.33.0 logs when a player picks a voice from
DoD's server-drawn voice menu rather than a bound key. A separate family from 045's `voice_*` so the database
keeps bound-vs-menu. Reward 0, PlayerActions only, idempotent. No daemon code; apply, SIGHUP, then 1.33.0.

### Fixed - an empty optional move-census histogram no longer drops the whole row

`doEvent_KTPMove` treated `(air_ms_standing "")` -- what a stats_logging newer than its dodx
module emits, because the native has no such histogram and returns 0 cells -- as a present
field with 0 buckets, and rejected the row. A plugin-only wave of 1.31.0+ onto a pre-1.31.0
dodx would have dropped every `ktp_move_census` row on the fleet. Present-but-empty is now
stored as `''`, the column's existing "not reported", for all three optional histograms.

### Added - migration 048: the 16 DoD hand signals as generic actions

`sql/migrate_048_hand_signal_actions.sql` seeds `signal_yes`, `signal_grenade` and the other 14
`signal_*` strings `dod.so` handles by name -- the voice-command family's twin (045). Reward 0,
PlayerActions only, `INSERT IGNORE`. No daemon code. Apply, then reload the action cache
(`systemctl kill -s HUP hlstatsx.service`; `readDatabaseConfig()` rebuilds it), then KTPAMXX
`stats_logging` 1.32.0 emits the lines.

### Added - migration 047: `air_ms_standing` on the move census, optional on the wire

`sql/migrate_047_move_census_air_standing.sql` adds `air_ms_standing` (`varchar(160) NOT NULL
DEFAULT ''`) to `ktp_move_census`; `doEvent_KTPMove` validates it like the other optional
histograms and stores `''` when a pre-1.31.0 producer omits it. Pairs with KTPAMXX
stats_logging 1.31.0, from which `steps_ducked` also excludes landing steps -- rows from the
two producers are told apart by whether `air_ms_standing` is empty.

`selftest-move-census.pl` now pins the worst-case line against the ceiling that actually
binds: ReHLDS's `Log_Printf` buffer, 1,024 bytes less its 25-byte timestamp, newline and
terminator (997), not the plugin's 1,023. The previous pin let a 999-character worst case
through. Its worst-case player string is the engine's name limit plus the uid/steamid/team
suffix, not the plugin's 96-byte buffer, and counters are five digits (KTPMove::WIRE_MAX).

### Added - migration 046: two more move-census histograms, optional on the wire

`sql/migrate_046_move_census_step_stance.sql` adds `steps_ducked` and `ground_ms_ducked_silent`
to `ktp_move_census`, both `varchar(160) NOT NULL DEFAULT ''`. `doEvent_KTPMove` validates
them exactly like the five required histograms (bucket count, digits, column width) but
only when present; a producer that omits them (stats_logging 1.25.0-1.28.0) stores `''`,
never a row of zeros. Pairs with KTPAMXX stats_logging 1.29.0, which appends the two
fields after `step_timer_fires`. `selftest-move-census.pl` carries them in its worst-case
line and mirrors `KSC_MOVE_MAX_BUCKETS` at its new value of 6 (999 of 1,023 characters;
8 buckets no longer fit).

### Added - migration 045: the 27 DoD voice-menu commands as generic actions

`sql/migrate_045_voice_command_actions.sql` seeds `voice_negative`, `voice_grenade` and the other 25
`voice_*` strings `dod.so` handles by name into `hlstats_Actions` (reward 0, PlayerActions only,
`INSERT IGNORE`). No daemon code: the stock PlayerAction path already records any
`"<player>" triggered "<code>"` line whose code resolves, and `recordEvent()` injects `match_id` gated
on `KTP_ROUND_LIVE`. Pairs with KTPAMXX `stats_logging` 1.28.0, which emits one such line per voice
command through its untracked ring. Apply, then **restart the daemon** -- `HLstats_Game.pm` caches the
table at startup, so until then the codes are reported as unresolved and dropped.

### Added - a refused capture marker now records WHY, per event type

`correlation_failure_count` was the only reason column `ktp_capture_health` had, so a rejection for
any other cause arrived with every reason column at zero. Measured on production: 9,831 of 11,700
rejections carried every reason column at zero, and there is no rejection-reason table to join to —
`ktp_capture%` is exactly two tables and nothing matches `%reject%`. The capture-loss alert could
therefore page but not diagnose, and the only working discriminator was the per-event-type partition
(five core types always accepted, eleven extended types always rejected), which says which stream and
not which fault.

- **The reason already existed at every rejection site and was discarded.** Dispatch computes a status
  string (`Move census dropped: manifest does not carry the move capability`), tests it to decide
  whether the marker was refused, and threw it away. `ktpRejectCaptureMarker` and
  `ktpRejectUnobservedCaptureMarker` now take it as a fourth argument, and all 37 call sites pass one.
- **Tallied per (match, half, stream) and written to the new `ktp_capture_health.rejection_reasons`**
  (migration 044) as `reason=count;reason=count`, most frequent first and name-ordered on a tie so two
  identical halves produce identical bytes. A site that passes nothing records `unspecified` — visible,
  rather than silence that reads like the old all-zero row.
- **Bounded both ways.** Past 12 distinct reasons for one stream the rest fold into `other=N`, and the
  encoder drops a reason that would overflow the column rather than truncating it mid-token, so a
  malformed stream cannot grow this column with the flood it exists to describe.
- **Nothing per-player reaches the column.** Two status strings interpolate an internal player id and a
  raw position; `ktpNormalizeRejectReason` strips `for player=<id>`, quoted payload literals and
  SteamID-shaped tokens before storing, and the selftest asserts that directly.
- **The two tunables are declared above the main loop.** A file-scope assignment below it never runs in
  daemon mode, which is what `scripts/selftest-no-code-after-main-loop.pl` exists to catch — and did,
  on the first draft of this change.
- **`scripts/selftest-capture-reject-reason.pl`** covers the normaliser, the tally and its ceiling, the
  encoding, a known-bad marker recording the expected reason, and a structural check that every
  rejection site passes one, with the three-argument control that proves that check can fire.
- **DEPLOY ORDER: migration 044 first, then the daemon.** The INSERT names the new column, so a daemon
  swapped ahead of the migration fails every health write. The column is nullable, so an applied
  migration with today's daemon is a no-op.

### Fixed - the flag-state writer warned about an unprovable producer context and stored the row anyway

`doEvent_KTPFlagState` was the only one of the five handlers that derive a stored `DATETIME` from
`event_epoch` whose clock-error path did not return. It called `ktpWarnProducerClock` and then fell
through to the receipt-time `$g_ktpMatchContext` branch, so the row was written from daemon memory —
stamped `FROM_UNIXTIME(0)` when the producer reported no clock, and tagged with whatever match the
daemon happened to be holding when the producer's own matchid could not be proved against
`ktp_matches`. The status it returned read `Flag state logged`, so dispatch classified it a success
while the journal carried a warning about that same row.

- **It now takes the same hard return as position, shot, move and aim_vis**, through the
  `ktpResolveValidatedProducerEventContext` call it already made — one gate, not a second copy of
  the judgement.
- **A refused row is not dropped silently.** The status matches dispatch's reject classifier at the
  `KTP_FLAG_STATE` branch, so it increments `rejected{flag_state}` in capture health, and
  `ktpWarnProducerClock` emits `KTP_FLAG_STATE_CLOCK_DROP`. Where the matchid is one no manifest was
  ever observed for, `ktpRejectCaptureMarker` has no context to key on and the journal line is the
  only record — asserted as such rather than left to be rediscovered.
- **The existing tests could not have caught it.** Every clock-failure case ran during
  `KTP_ROUND_FREEZE`, where the receipt-time gate is closed and the handler refuses for its own
  reason, so the fall-through was reachable only inside a live round.
  `scripts/selftest-round-state.pl` now seeds both sides of the floor in one live round — a sound
  producer clock that must still be written, and an unusable one that must not — with the straddle
  asserted from the fixture, so a one-sided or softened fixture fails by name instead of passing
  while testing nothing.
- **The `// 0` default stays in the INSERT, deliberately.** It is now unreachable for a producer
  that claims a match, which is what the other four already had. A producer sending no matchid at
  all still reaches the receipt-time branch, which is the legacy path that branch exists to serve.
- **The refused set is wider than "no interval", and that is worth knowing before a deploy.**
  `ktpResolveValidatedProducerEventContext` validates the envelope before it proves the interval, so
  a producer that sends a matchid together with an invalid `half`, an unparseable `game_time` or a
  matchid failing the charset rule is also refused now — where before it downgraded to receipt-time
  tagging and wrote a row. The direction is the same one the other four already take, but on a host
  where such a producer exists this stops writing rows rather than re-attributing them. It is a
  journal question, not a code one: count `KTP_FLAG_STATE_CLOCK_DROP` lines whose reason is
  `invalid producer half`, `invalid game_time` or `invalid matchid` over a match day, and a zero
  means that population is empty.
- **What this does not do:** `flag_state` is still absent from `ktpCaptureManifestAuthorizes`'
  permitted event types, so the stream has no dispatch-time manifest gate even though `flag_state`
  is a *required* manifest capability on every supported schema. Adding one would refuse rows from
  any producer whose manifest was never accepted, including the legacy producers the receipt-time
  branch serves, so it is a separate decision and not a side effect of this fix.

### Fixed - migration 038 carried two false claims, and the no-match-context gate is now enforced

`sql/migrate_038_move_census.sql` said the daemon and producer that write `ktp_move_census` are
not deployed, and that the daemon is prepared to store a no-match-context row. Both were read as
current by two agents on 2026-10-06, each of whom nearly implemented against them.

- **The deploy status was eight days stale.** The daemon shipped with #131 (live 2026-09-26) and
  the producer with `stats_logging` 1.25.0, which activated at the 03:00 ET swap on 2026-09-28.
  The table held 15,207 rows by 09-30 and ~104,819 across 112 matches by 10-06. A deploy-status
  line in a migration is trusted more than a board note, because the file reads as a record of
  what happened — so it now carries the date it stopped being true.
- **The producer is not the only refusal, and naming it as such was the dangerous direction.**
  Dispatch authorises before the handler runs: `ktpCaptureManifestAuthorizes` goes through
  `ktpCaptureContextKey`, which returns undef unless `matchid` matches its pattern and `half` is
  1..255. The handler's `$match_id_sql = "NULL"` / `$half = 0` defaults are unreachable code.
  Flipping the producer alone — what the old text invited — would have emitted a wide row per
  player per window, through warm-up, on all 24 instances, into a path that drops every one of
  them, and reported success.
- **That pairing is enforced now rather than requested.** `scripts/selftest-move-census.pl` gains
  six assertions: the context key still refuses `half < 1`, authorisation still routes through it,
  the move dispatch is still gated on it, and 038 still names it. Each was proved to fail against
  a deliberately widened gate and against a 038 rewritten away from the mechanism — including one
  first cut that passed against a renamed function until a `\b` was added.
- **The reading end is documented where it was missing.** The table was unreadable server-side for
  eight days: `information_schema` hides a table the asking account cannot see, so a probe reports
  it ABSENT, not denied, and the reader concludes the migration never ran. The required per-table
  `GRANT SELECT` is spelled out in 038 but deliberately not executed there — MySQL refuses a grant
  to an account that does not exist, so an executable grant would make the schema file fail to
  apply on a fresh database. The production copy is staged for the operator in the root migration
  queue as `3_MYSQL_hlstatsx_move_census_aim_vis_select_grants.sql`.

### Fixed - frag context for a kill outside a match no longer depends on when the daemon read the marker

- `scripts/hlstats.pl`: the `frag_context` join used `event_epoch` only when the marker's `matchid`
  resolved to a match. Everything else fell back to `eventTime >= now - 10s`, which is the daemon's
  own processing clock on both sides, so correlation depended on the producer's buffer flush and on
  how far behind the daemon was. `ksc_emit_frag_context` stamps `event_epoch` before it looks the
  match up, so an untracked kill carries the kill's own second too; the join now uses it, through the
  same logged-second index the tracked path uses.
- Two directions of error, both reproduced as failing tests against the previous code: a marker read
  more than 10 s after its kill lost its context entirely, and a repeat kill of the same victim with
  the same weapon inside the window had its context attached to the *earlier* unclaimed kill.
  Measured since the 2026-10-05 daemon deploy: 16 of 19 `frag_context` misses were on this path.
- The producer clock columns (`game_time`, `event_epoch`, `producer_match_id`, `producer_half`,
  `producer_sequence`) are unchanged — still written only for a resolved match context, so an
  untracked kill is never stamped with a match it did not belong to.
- Nothing bounds an untracked epoch the way a match's start and end bound a tracked one, so it is
  used only while it agrees with the daemon clock; past a minute the old receipt window still applies
  and the journal still names it. `scripts/selftest-frag-context.pl` covers both fallbacks.

### Added - a time-ordered index on ktp_position_samples for the shot-placement join

- `sql/migrate_043_position_samples_time_index.sql` adds `idx_pos_match_half_time (match_id, half,
  game_time)`, online (`ALGORITHM=INPLACE, LOCK=NONE`). KTPInfrastructure's
  `shot_placement_fact.sql` joins each shot to the enemy samples within one second of it, and the
  only index starting `(match_id, half)` ended in the BSP hash, so every shot read its whole half.
  Idempotent; an index of the same name over other columns stops the run with a named error
  instead of being accepted. `lock_wait_timeout` is 10 s so a run that collides with a long report
  read fails instead of queueing the daemon's INSERTs behind its metadata-lock wait.
- The index alone changes nothing: the existing join still plans a `ref` on
  `idx_position_map_revision`. KTPInfrastructure ships the join rewrite separately, after this is
  applied, because that rewrite is slower than today's join on a table without the index.
- `scripts/selftest-migration43.py` (clean apply, rerun, repair, same-name guard) runs in the
  production-parity MySQL job alongside migration 022.

### Added - a destination for the aim-vs-transmission sensor that has been recording with no reader

KTPAMXX's `dodx_get_aim_vis_stats` / `dodx_reset_aim_vis_stats` are live on the whole fleet and
nothing has ever called them: the pack recorder registers unconditionally in `OnAmxxAttach`, so the
production instances sample pack visibility and throw the result away. A sweep of KTPAMXX
`origin/main` finds the two natives only in the module, the include, the README and the changelog --
no caller under `plugins/` -- against a control on `dodx_get_move_stats`, which resolves to
`plugins/dod/ktp_stats_capture.inc`. Until now there was also nowhere for the numbers to go.

This is the destination, and it deliberately lands before any producer: schema and daemon ahead of
code is the safe direction, and the reverse order is what the move-census rows record being burned
by. Nothing writes the table yet.

- `sql/migrate_042_aim_vis.sql` creates `ktp_aim_vis`, one row per player per producer interval:
  `samples_known` (the denominator), `samples_unpacked` (the subset that was in no pack),
  `samples_unknown` (neither side), the per-sample lookback window actually used, and
  `recorder_live`. MEASURE-ONLY -- no threshold, no ratio, no verdict, here or downstream.
- There is **no `samples_packed` column and nothing derives one.** Only the absence is sound: "not
  packed inside the window" says the server sent that client nothing to draw, while "packed" says
  nothing at all, because PVS is leaf-based and entities stay packed behind walls. A query that
  reads the complement as "legitimately seen" measures level geometry, not behaviour.
- `doEvent_KTPAimVis` **drops a malformed counter instead of defaulting it to 0.** Every other
  `ktp_*` stream funnels counters through a sub returning 0 for anything unparseable, which is right
  there and would be destructive here: a 0 denominator reads as "this player took no samples" rather
  than as a malformed marker, and the denominator is the whole instrument. The subset invariant
  (`samples_unpacked <= samples_known`) is enforced at the door, where it can be blamed on the
  producer that sent it, rather than as a `CHECK` against a MySQL version this repo pins nowhere.
- `match_id` and `half` are NOT NULL, with no no-match-context sentinel. `ktp_move_census` took the
  other choice and its producer gates on tracked context, so its nullable `match_id` and its
  `0=no match context` half describe a state that has never occurred -- and the next reader believes
  that data exists. The schema here advertises only what the producer contract can reach.
- Registered in all nine hand-maintained places in `hlstats.pl`, including the capture-health
  allow-list and the silent-stream classification -- the two `shot` was missed on. No new schema
  ordinal: the capability bit gates the stream, so a producer that does not announce `aim_vis` is
  refused on the bit rather than having its whole manifest rejected.
- `selftest-aim-vis.pl` pins the registration points, the denominator rule, the absent
  `samples_packed`, the measure-only contract and the wire format through the daemon's own
  `getProperties`. Registered in `corpus-regression.yml`, which is an explicit enumeration -- a
  committed selftest that is not listed there never runs. 32 of its 77 assertions fail against
  `origin/main`'s `hlstats.pl`.

Lane B applies every `sql/migrate_*.sql` from an enumerated list in KTPInfrastructure and **fails
the build on an unlisted one**, so this needs `afraznein/KTPInfrastructure` to register 042 first.
That PR also adds `aim_vis` to `CAPTURE_EVENT_TYPES_OPTIONAL`, which has to be in place before any
producer emits an `aim_vis` health row -- the `move` stream failed four Lane B assertions and a
report authorization for exactly that reason on 2026-09-29.

### Fixed - three move-census assertions that break whenever a different stream is added

`selftest-move-census.pl` pinned three shared whitelists as literal tails of their alternation
(`position_sample|shot|move_census)$/) {` and two more), so adding `aim_vis` to those lists failed
all three at once -- reporting the move stream as unregistered because a different stream arrived.
They now assert MEMBERSHIP in the alternation, across every list of that shape in the file, each with
a control that a name in no list is not matched. There are two whitelists of each shape, one for the
unbuffered streams and one for the buffered standalone markers, so taking only the first match reads
the wrong list and reports the stream as missing.

### Fixed - a fresh install no longer recreates the false `step_timer_fires` COMMENT

Migration 038's `CREATE TABLE` now gives `ktp_move_census.step_timer_fires` the same COMMENT the
live correction set on 2026-09-30, and its two prose claims carry a correction note pointing at the
"documented as a control it cannot be" entry below. Only the COMMENT text moved: the column is still `INT UNSIGNED NOT NULL DEFAULT 0`, and
because 038 is `CREATE TABLE IF NOT EXISTS`, re-running it on a database that has the table does
nothing. Production already has the corrected comment, so this edit makes the file agree with the
database. The bytes that ran on 2026-09-26 are still the md5 the header records.

Why edit an applied migration instead of waiting for the next one that touches `ktp_move_census`:
none is planned, and a new numbered migration breaks Lane B until KTPInfrastructure registers it.
This repo already edits applied migrations' comments (029's COMMENT semicolon, 038's own header),
and applied-ness here is probed by schema effect, not by file content.

`selftest-move-census.pl` now pins the COMMENT text, that it no longer claims to be a control, and
that it has no semicolon. Two of its new assertions fail against `origin/main`'s 038.

### Added - `docs/ENGINE_STATS_EXPANSION_PLAN.md`, reconstructed from its citations

Migrations 032 and 033, the shot-stream batching in `hlstats.pl`, and the KTPAMXX capture code cite
`ENGINE_STATS_EXPANSION_PLAN_20260909.md` by section number, and no repo has ever held that file.
The new doc rebuilds it from the citing sites: a citation index, and for each cited section what the
shipped code and migrations actually do, with sources. Uncited sections are marked as gaps, not
filled in. The 032 and 033 headers and the wave-0 entry below now point at it.
`hlstats.pl`'s four citations are left alone on purpose: editing them would move the daemon's md5
off the deployed build for a comment.

### Added - `ktp_flag_captures` provenance, and a backfill for the captures before its go-live

`ktp_flag_captures` holds nothing before its own go-live, while every earlier capture still sits in
`hlstats_Events_PlayerActions` as `dod_capture_area` / `dod_control_point`. Those rows carry the
daemon's match_id tag but no half, no side and no flag name, so anything backfilled from them is
derived, and without a marker it would read as measured forever.

- `sql/migrate_040_flag_captures_provenance.sql` adds `provenance` (`recorded` | `inferred`, NOT NULL,
  default `recorded`) and `source_action_id` (the PlayerActions id, unique). The daemon's one INSERT
  names its columns, so it needs no change and no restart; live rows take the default.
- `scripts/backfill-flag-captures-inferred.py` writes `inferred` rows. Dry run by default; writes only
  with `--apply --expect N`. half comes from the `ktp_matches` window that contains the event (none or
  several: skipped and counted, never guessed); team from the latest same-map `ChangeTeam` no older
  than the half's start; `flag_name` is always NULL. Re-runs insert nothing. The dry run ends with a
  control that re-derives half and team for recent recorded rows and scores the agreement.
- `dod_control_point` has a second gap: the daemon began writing that code into the table later than
  `dod_capture_area`. `--control-point-until` covers it, with a guard that drops any candidate a
  recorded row already covers.
- Tests: `scripts/selftest-flag-capture-backfill.py` (set `KTP_SELFTEST_MYSQL_IMAGE=mysql:8.0` for the
  database half, which runs the migration twice, the daemon's INSERT lifted from `hlstats.pl`, and the
  backfill end to end in a throwaway container).

### Added - schema 26: shot hitgroup, per-shot rewind, and the sv_maxunlag in force

Daemon side of schema 26 (design: KTPInfrastructure
`docs/handover/SCHEMA_26_SHOT_HITGROUP_AND_REWIND.md`; the four open questions in its
section 10 were ruled yes on 2026-09-29).

- `ktpValidateCaptureManifestPayload` accepts schema 26 alongside 21-25. No stream is added
  and the required capabilities are unchanged, so 26 authorizes what 24/25 do.
- The manifest envelope gains one exact shape: `sv_maxunlag` after the revision pair. The
  value lands in `ktp_capture_manifests.sv_maxunlag`; a malformed value is stored NULL and
  never refuses the manifest, because a refused manifest drops every gated stream for the
  half. A pre-26 manifest that carries the field is refused, as a pre-23 one carrying the
  revision pair already is.
- Shot rows store `hitgroup`, `rw_flags`, `rw_depth`, `rw_want`. `hitgroup` is gated on the
  target group's presence key (`tgt_dead`); the rewind group has its own, because a miss has
  a rewind record and no target. `-1` is NULL. `rw_flags` outside 0-127 voids the group;
  `rw_depth`/`rw_want` are NULL unless bit0 (attempted) is set.
- Schema 26 no longer sends `trace_start_off` (0 on every stored sample). Its column stays;
  an absent property is NULL, as for every older-producer field.
- `sql/migrate_041_shot_hitgroup_rewind.sql` adds the five columns, guarded on
  `information_schema`. **It must be applied before this daemon runs**: the shot INSERT names
  the four shot columns and the manifest INSERT names `sv_maxunlag`.
- New `scripts/selftest-shot-hitgroup-rewind.pl`, listed in `corpus-regression.yml`. The
  move-census ordinal pin moves to 21..26 and the telemetry22 refusal probe to 27.

### Fixed - `ktp_move_census.step_timer_fires` was documented as a control it cannot be

Migration 038 and the 038 note further down both call `step_timer_fires` the sensor control
for the footstep half -- "an independent sensor for the same event as `steps_ground`", to be
read before any per-player footstep figure. Measured against 15,207 live `ktp_move_census`
rows on 2026-09-30, it is not:

- it co-moves with the exposure under test -- coefficient on ducked fraction **+4.02**
  [+3.72, +4.32], on duck-tap rate **+0.49** [+0.24, +0.76];
- its row-level correlation with emitted steps per second is **r = 0.005**, so it is not
  tracking the event the comment said it observed;
- so `steps_ground / step_timer_fires` is a ratio whose denominator is the variable under
  test, and it renders a clean, monotone "footstep suppression" of **-4% to -28%** across
  the duck range that is entirely the denominator moving. That was drafted as a finding
  before the co-movement was measured.

What resets `v.flTimeStepSound` across a duck transition is not readable from our trees --
DoD owns those constants and `pm_shared` is not in KTP-ReHLDS (only `pm_defs.h`) -- so the
correction states the co-movement and stops rather than theorising a mechanism.

The hazard 038's text named is real and now has no remedy in this stream: a server that
stopped emitting footsteps reads exactly like quiet players. **A per-player footstep figure
has no control here**, and saying so is the correction -- substituting this column is what
went wrong.

⛔ **Migration 038 is applied and is NOT edited here.** Its header prose, its column
`COMMENT` and its closing query note still carry the old claim, as the record of what
shipped. The **live** column `COMMENT` is corrected by a forward migration staged in the
operator queue as `1_MYSQL_hlstatsx_move_census_step_timer_comment.sql` (`-- ENGINE: mysql`,
staged and **not applied**), deliberately not as a numbered `sql/migrate_0NN`: a migration
Lane B has no apply position for is a hard build error, and 040 is spoken for by schema 26.
⚠️ A **fresh** install still runs 038 and recreates the old comment, so the next migration
that legitimately touches `ktp_move_census` should carry the corrected `COMMENT`.
Superseded: 038 now carries the corrected `COMMENT` itself (see the entry above).
Producer-side comments are corrected in afraznein/KTPAMXX#151.

Documentation only: no daemon change, no schema change, nothing to deploy.

### Added - `ktp_score_events.round_time_left` (schema 25, migration 039)

Schema 25 is one bundle (ruled 2026-09-23): #135 made the validator accept it, and
this gives score rows the half clock that migration 032 gave objective_attempt and
flag_state rows. KTPAMXX stats_logging 1.26.1 emits `(round_time_left "%.1f")` on
`KTP_SCORE_EVENT`; the daemon stores it through `ktpNumOrNull`, the same helper and
the same NULL semantics as the other two tables (absent or malformed -> NULL, the
producer's -1.0 "no time limit" stored as sent).

The field is optional, not required. The live fleet runs schema 24 until the plugin
swap, and a 1.26.0 build (#144 alone) is schema 25 without it, so a score row that
lacks the field is stored with NULL rather than dropped.

`shooter_flags` bit2 (IN_ATTACK2) also leaves the shot wire in 1.26.1. Nothing here
changes for it: the column is an opaque TINYINT UNSIGNED the daemon passes through, and
bit2 was 0 on every production row that carries the field.

**Deploy order: migration 039, then this daemon, then stats_logging 1.26.1.** The
score INSERT names the new column, so this daemon ahead of the migration loses every
score row.

### Fixed - the manifest validator accepts capture schema 25 (KTPAMXX stats_logging 1.26.0)

KTPAMXX #144 bumped `KSC_SCHEMA_CONTRACT` to 25 when it dropped `shooter_punch_pitch`
and `shooter_punch_yaw` from the shot line. The shot handler already copes: both
fields go through `$wire_target`, which stores an absent property as NULL. The
manifest validator did not cope. It whitelisted 21-24 exactly, so a 1.26.0 producer
would have had every manifest refused as `unsupported schema`, and a refused manifest
drops every manifest-gated stream for that half (shot, position, objective attempt,
grenade entity, team membership, move), not just the stream that changed.

Schema 25 authorizes exactly what 24 does. No migration: the two columns stay in
`ktp_shot_events` and go NULL from 1.26.0 on.

**Deploy order: this daemon first, then stats_logging 1.26.0.**

### Added - crouch-input and footstep-emission census (migration 038, APPLIED 2026-09-26)

`ktp_move_census`: one row per player per producer window, carrying crouch button
presses and time-in-movement-state as histograms over horizontal speed, plus the
footsteps the server actually emitted for that player. Pairs with KTPAMXX's
`move_census` marker, which is gated by a new `move` **capability** rather than
by a schema ordinal -- see below.

**Measure-only, and that is a contract rather than a phase.** Neither the handler
nor the table applies a threshold; there is no calibrated positive class for what
this measures yet. Time is stored as a distribution rather than as "time above a
cut-point" precisely because the cut-point is the whole open question -- storing one
number above a guessed bound would bake today's guess into every row permanently.

**The one misreading the table must not support:** a footstep count on its own, or
any ratio built from it alone, is not evidence. A player who crouch-walks
deliberately emits few footsteps; that is ordinary play. The tap census and the
footstep counts are written in the same row, by one INSERT, so the two cannot be
queried apart by accident -- `selftest-move-census.pl` asserts that they still are.

`step_timer_fires` is the sensor control: it comes from the engine's own step timer
rather than from the emitted sound, so timer fires with no steps means the server
stopped emitting footsteps, not that the fleet went quiet. Check it before reading
any per-player footstep figure; the migration carries the query.

🔻 **CORRECTED -- see the `step_timer_fires` entry under [Unreleased].** It co-moves
with duck actuation and cannot serve as a control. The paragraph above is what shipped,
not what holds.

**No schema ordinal is taken.** The daemon already authorizes each stream on
`schema >= 23` **and** a per-event capability bit, and its capability list is a
minimum rather than an exact set -- so an extra name validates against a receiver
that has never heard of the stream. That is the difference between a producer
running ahead of its daemon losing *one stream* and having its *whole manifest*
refused, which would take every other capture stream down with it for that half.
It also leaves the next ordinal free for the bump already ruled against it.

✅ **Migration 038 was applied to production 2026-09-26** on operator authorisation
(`hlstatsx` on the data server; `ktp_move_census` verified at 27/27 columns in
declared order and all six indexes, 0 rows). ⚠️ **Only the first of the three
steps has run — the daemon and producer are NOT deployed.** Deploy order is still
migration, then daemon, then producer: schema ahead of code is harmless, code
ahead of schema is data loss, so the table will sit empty until the daemon ships.
The table being present is therefore not evidence the stream works, and an empty
`ktp_move_census` today says nothing about the producer.

### Added - `selftest-move-census.pl`, and it is in the workflow

A `triggered` stream has to be named in nine separate hand-maintained places in
`hlstats.pl`. `shot` was added to four of them and missed in the capture-health
allow-list, which would have left the highest-volume stream of its wave with no drop
detection and nothing would have failed. This test is that miss written down; each
of the nine was verified to break it when removed. It is enumerated in
`corpus-regression.yml`, because a committed selftest that is not listed there never
runs -- which is the state `selftest-position-batching.pl` sat in from the day it was
written.

### Added - hit-registration quality fact table (migration 036, schema only)

`ktp_hitreg_quality`: one row per finished (match, half) with the number the
2026-09 hitreg investigation ended on -- clean live-enemy trace hits
(`tgt_dead = 0`, `tgt_team <> shooter_team`, no trace flag) and how many of
them have a `ktp_damage_events` row for the same attacker/victim within
300 ms (measured 99.9% on 17 real S10 12-mans). The daemon does not write it;
KTPInfrastructure's `ktp-data-server-health.sh` computes it once per finished
half and latches on a trailing 48 h window, so a registration regression
pages instead of waiting for someone to re-run the analysis. Also adds
`idx_damage_pair (match_id, attacker_id, victim_id, game_time)` on
`ktp_damage_events`, INPLACE, which turns that per-shot lookup into a seek.
Apply before deploying the health script that reads the table.

### Added - 0.3.23, capture gap repair over rcon (migration 035)

The capture transport loses ~0.1% of markers in transit (measured 2026-09-18
on the schema-24 fleet: `sequence_gap_count == emitted - daemon_received` on
every stream, no reordering, and this host's socket shows no drops -- the
loss is on the path from the game servers). The daemon now records the
missing sequences when a per-type gap opens and asks the producer to re-log
them: `ktp_capture_resend <stream> <seq,...>` over the rcon session it
already holds, coalesced per (server, stream), at most one rcon per server
every 2 s and 32 sequences per command, sent between drain cycles -- GoldSrc
rcon is two blocking round trips, so never one per gap. A hole wider than
64 is an outage and is counted, not requested.

A resent line carries `(resent "1")` and is admitted only while its sequence
is still missing; a late original closes the gap itself and the resend is
then dropped before dispatch (counted as redundant), so tables with no
producer-sequence key never double-insert. `ktp_capture_health` gains
`repaired_count`; `sequence_gap_count` now means gaps still open, so every
existing invariant and the Lane B check hold unchanged. Producer side:
KTPAMXX 1.24.0 (retention ring + the server command).

`selftest-capture-gap-repair.pl` drives observe -> request -> repair with a
fake rcon: coalescing, rate limit, late-original-then-redundant-resend, a
true duplicate staying a duplicate, and the wide-hole cap.

### Fixed - 0.3.22: SIGTERM flushes and exits 0 instead of dying in can_read

systemd stops the unit with SIGTERM; the daemon handled SIGINT and SIGHUP
only, so every clean restart died inside `IO::Select::can_read` with
`status=6/ABRT` and fired `OnFailure=` for a stop that was asked for
(observed on the 2026-09-17 deploys). `$SIG{TERM}` now takes the same
flush-and-exit path as SIGINT; the message names the signal it got. Verified
with a forked probe blocked in `can_read`: TERM -> flush -> exit 0.

### Added - 0.3.21, grenade throw events (migration 034)

`ktp_grenade_throw_events` from `KTP_GRENADE_THROW` (KTPAMXX 1.23.0): the
throw, with the thrower's position and view angles. The burst was never
missing -- `ktp_grenade_entity_events` kind `tracked` fires from Detonate's
own TraceLine -- so throw -> tracked is flight time and cook time is the fuse
minus that. The producer reads the throw off AmmoX because no module forward
fires at the throw. Same handler shape and dedup key as the wave 2 streams;
health type `grenade_throw` added. The daemon does not correlate throw to
burst; the migration header gives analytics the join rule.

### Added - 0.3.20, expansion wave 2 streams (migration 033)

Three new low-volume streams from KTPAMXX 1.22.0, each its own table and its
own capture-health row: `ktp_score_events` (`KTP_SCORE_EVENT`, the engine's
score attribution per player with the triggering control point when the
producer could resolve DLL index space), `ktp_duel_stats` (`KTP_DUEL`, the
per-(attacker, victim) dodx vstats matrix as a delta per half, eight hit
groups included) and `ktp_player_state_events` (`KTP_PLAYER_STATE`,
prone/unprone and bipod deploy/undeploy edges with position and yaw).

All three share one handler shape: producer-clock validation and (match, half)
interval resolution exactly as grenade_entity does it, then every player
string through the durable identity path; an unresolved player is a
correlation failure in capture health, never a guessed id. `INSERT IGNORE`
on `(server, match, half, producer_sequence)`, the migration-028 dedup
contract. The health validator's type set gains `score`, `duel`,
`player_state`; without that every wave-2 health row would be dropped.

Not in this wave: §3.3 detonations -- they are already captured. The
TraceLine that fires `dod_grenade_explosion` and the `tracked` lifecycle row
is `CGrenade::Detonate`'s own trace: production shows `tracked` -> `removed`
0.00 s apart on 27,827 of 27,830 S10 lifecycles, so `tracked` in
`ktp_grenade_entity_events` IS the burst, position included. An "exploded"
kind would duplicate it. What nothing records is the throw (cook time).
(Corrected 2026-09-16; an earlier version of this paragraph had it backwards.)

`selftest-wave2-streams.pl` pins column/writer parity with migration 033,
the observe/reject dispatch under the health-type name, and the type set.

### Added - 0.3.19, expansion wave 1 additive fields (migration 032)

Twenty nullable columns on rows that already exist, no new stream and no
schema-contract bump: cap `progress`/`peak_progress`/`timetocap`/
`round_time_left` on objective attempts; `health_before`/`health_after`/
`damage_applied` on the damage ledger; per-life `shots`/`shots_hitscan`/
`first_shot_delay`; `round_time_left` on flag state; the flag entity's
`default_owner`/`points_for_cap`/`team_points`/`timetocap`/`identity_resolved`
on `ktp_flag_positions` (refreshed on the upsert path too); and
`k_yaw`/`k_pitch`/`v_yaw`/`v_pitch` on `hlstats_Events_Frags`.

Every field is optional on the wire. A producer older than KTPAMXX 1.21.0
omits them, a garbled marker sends junk, and the producer's own "no value"
sentinels (progress -1, first_shot_delay -1, angle -999) all land as NULL --
never 0, which is a real measurement on each of these. The frag-context angles
are floats and deliberately sit outside the integer-only certification spec,
so an unreadable angle never withholds `frag_context_certified` from a row
whose integer context is complete. `selftest-wave1-additive-fields.pl` pins
the NULL mapping and that every migrated column has a writer.

Deploy order is the usual one: migration 032, then this daemon, then the
1.21.0 plugin. The daemon tolerates either plugin; the old daemon against the
new plugin simply ignores the extra properties.

### Added - 0.3.18, the shooter's stance and movement group (migration 031)

`shooter_flags` (FL_ONGROUND/FL_DUCKING/IN_ATTACK2), `shooter_punch_pitch`/
`_yaw`, `shooter_speed`, `shooter_stamina` on `ktp_shot_events`. Wired through
the same `$wire_target` presence gate migration 029's target-state group
already uses -- same trace-time instant, same lifecycle, so a shot either
carries the whole group or none of it. These fields can legitimately be 0 or
negative, so NULL has to come from the presence gate, never a per-field
sentinel -- verified by round-tripping a real negative punch-pitch value
through the schema.

Why: `errUdeg` already reports how far a shot missed by, not why. A wide
miss from a moving, ducking, or undeployed shooter is DoD's own accuracy
model working as designed; the identical miss from a stationary, deployed
one is not.

### Added - 0.3.17, per-shot registration diagnostics on `ktp_shot_events`

Migrations 028, 029 and 030, and the daemon side that fills them.

**028** adds `UNIQUE (server_id, match_id, half, producer_sequence)` and the
insert becomes `ON DUPLICATE KEY UPDATE id=id`. `flushShotEvents()` batches up
to 200 markers through `execNonQuery`, which retries the whole statement once on
any transient DBI failure — including "a connection that died between the ping
and the write", its own comment. If the first attempt committed before the ack
was lost, a plain INSERT silently doubled every row in that batch. Deliberately
not `INSERT IGNORE`, which would downgrade truncation, out-of-range and bad
datetime to warnings as well.

028 clears pre-existing duplicates before adding the index, and the order it
does that in matters for how long it holds the table. The dedup is a self-join
on the four key columns; with only `idx_match` to work from, MySQL rescans every
row of a match for every row of that match — around 6M comparisons per match at
~2,500 shot rows each, in one transaction, against the database the live daemon
is writing to. So the composite index is built NON-unique first (one online
INPLACE pass, concurrent DML allowed), which turns the self-join into a seek;
then the dedup runs, then the index is upgraded to UNIQUE and the helper
dropped. Each step is skipped once the UNIQUE index exists, so a re-run costs a
few `information_schema` lookups instead of repeating the scan.

**029** adds the target's health/deadflag/team, the shooter's team, ping and
loss, the usercmd's trace counts, trace fraction and flags, the trace's start
offset from the shooter's eye, and the client's `lerp_msec` and dropped-command
count. All NULLABLE, and NULL is the normal state: the producer only sends the
group when a trace-time stash belongs to that exact shot.

`tgt_dead` is the presence key for the group, and it has to be — it is the only
one of the original four that cannot legitimately be -1. `tgt_health` CAN be
negative (a target already below zero in the same tick is precisely the case
this stream exists to catch), so testing health against the sentinel would
discard the most interesting rows it produces.

Together these separate a confirmed hit that produced no damage into
already-dead / teammate / not-damageable / trace-started-in-solid / genuinely
unexplained — a split two independently-ingested tables cannot make after the
fact.

**030** adds `tgt_player_id`: which player the trace hit, so a shot joins
`ktp_damage_events` on the victim and not only on (attacker, time). Without it
a shot that registered nothing is indistinguishable from one that landed,
whenever an unrelated shot by the same player damaged somebody else inside the
window. That error only ever runs in the reassuring direction, so every
registration-failure rate measured before this column is a floor rather than an
estimate -- on a 694-row bot-lane sample the loose join credited 100 of 115
clean live-enemy hits with damage and could not say how many were somebody
else's.

The producer sends an engine userid, not an entindex: same wire cost, but an
entindex is a slot reused after a disconnect and identifies a player only
within a life. `lookupPlayer` cannot resolve a bare userid (it keys on
`"$userid/$uniqueid"`, and the producer has no uniqueid for a player who is not
the actor), so `ktpResolveShotTargetPlayerId` scans the live set read-only. A
reconnect that leaves two live objects sharing a userid returns undef rather
than guessing: NULL is an honest unknown, a wrong player id would credit one
player's damage to another and corrupt the very join the column exists for.

### Changed - `ktp_shot_events` drops the `deployed` column

The producer never emitted a `deployed` value that compiled. It was written as
`dod_is_deployed()`, a **dodfun** native the stats plugin does not include or
depend on, so the shipped plugin failed to build outright (KTPAMXX #106) --
undetected, because the plugin build swallowed the compiler's exit status.

The field is dropped rather than repaired: `#include <dodfun>` would make
stats collection fail to load anywhere that module is absent, and deriving it
from `dod_get_pronestate() == 2` catches only PRONE deploys while silently
missing standing or crouched ones. `prone` already carries dodx's own 0/1/2,
whose contract defines 2 as prone with the weapon deployed, so that case is
still recorded and honestly labelled.

Migration 027 is edited in place rather than superseded by an 028: it has not
been applied to any persistent environment, so there is no deployed column
anywhere to drop.


### Fixed - the `shot` health row was rejected, leaving the new stream with no drop detection

`ktpValidateCaptureHealthPayload` whitelists the health `event_type` it will
accept, and `shot` was missing from it. Schema 24 (KTPAMXX #102) added the
stream and it was added to the four other daemon-side whitelists -- the
capabilities flag, the authorization regex, the sequence-type map and the
silent-stream gate -- but not this one.

`ksc_emit_health` loops over the plugin's whole event enum, so a plugin that
gains a stream emits a health row for it. A row whose type is missing here is
dropped with `Capture health dropped: invalid event type`, taking that
stream's `attempted`/`enqueued`/`dropped`/`emitted` accounting with it. The
stream itself keeps working and its rows keep landing, so the loss shows up
only as a health row that never arrives -- which is the same shape as a dead
producer.

That would have hit the wave-0 canary directly. The canary reads
`ktp_capture_health` per stream to decide whether the rollout is safe, and
`shot` is the highest-volume stream in it and the whole reason the dedicated
buffer and its drop counter exist. The check would have found nothing to read
for exactly the stream it was there to validate.

`selftest-telemetry22.pl` now asserts `shot` is accepted and that an unknown
type is still rejected (155 assertions, up from 153).


### Added - shot-context stream (ktp_shot_events, migration 027)

Pairs with KTPAMXX's `dod_client_weapon_fire` handler (wave 0,
`ENGINE_STATS_EXPANSION_PLAN_20260909.md`, reconstructed as
`docs/ENGINE_STATS_EXPANSION_PLAN.md`; schema 24). Shooter
position/facing/prone/deployed on every weapon actuation, joinable to
KTPMatchHandler's existing per-shot ledger (`ktp_ac_weapon_fires`) by
player + weapon + nearest clock. Not a duplicate ledger.

- `doEvent_KTPShot` / `flushShotEvents`: the first `ktp_*` stream batched
  into multi-row INSERTs (`g_ktpShotQueue`, flushed at 200 rows or on the
  next `KTP_CAPTURE_HEALTH` marker) rather than one INSERT per row.
  Measured production rate is ~2,500 shots/match, bursting to ~120/s -- an
  order of magnitude above every other `ktp_*` stream, and the first one
  sized to risk turning a synchronous per-row INSERT into a UDP-intake
  stall for every stream sharing this daemon's single thread.
- Schema whitelist extended to include 24 (`ktpValidateCaptureManifestPayload`,
  `ktpCaptureManifestAuthorizes`, `doEvent_KTPPosition`'s manifest check):
  each of those previously used an **exact** `== 23` (or `!= 23`) schema
  comparison, which a schema-24 manifest would have failed outright --
  silently dropping every `position_sample` fleet-wide the moment the new
  plugin shipped, not only withholding the new `shot` capability. Changed
  to `>= 23` throughout; schema 24 is a superset of 23's contract, not a
  replacement.
- `shot` added to `ktpAuthorizeCaptureManifest`'s per-capability flags and
  to `ktpCaptureHealthSilentStreamWarning`'s manifest-gated stream set, so
  a busy half producing zero shots is detected the same way a dark
  `position` stream already is.
- New table `ktp_shot_events` (`sql/migrate_027_shot_events.sql`).

Compressed ahead of S10's first match day (2026-09-13) per operator
decision; paired with the KTPAMXX plugin change in the same window.

### Added - capture credit is now asserted, not only reviewed

- `scripts/selftest-capture-credit.pl` covers the path both DoD 1.3
  completion codes take. `capture-contract-selftests` reads as though it
  already did: it covers parse, producer clocks, frag context and telemetry,
  and named none of `dod_capture_area`, `dod_control_point` or
  `doEvent_KTPFlagCapture`. Correctness of the capture path rested on the
  corpus lane and on review.
- It runs the shipped dispatch and the shipped credit sub, lifted out of
  `hlstats.pl` by two new marker pairs, over raw log lines parsed with the
  daemon's own prototype pattern. A harness that built its own fixtures would
  pass over a handler that had stopped, which is the failure being guarded:
  when `dod_capture_area` was diverted on 2026-08-14 nothing errored and every
  total stayed plausible for weeks.
- Asserted per event rather than in totals - which code took which branch, the
  durable player id and team credited, the point name parsed off the tail, the
  match tag a live round adds, and that one line reaches exactly one branch.
  `dod_capture_area` writing no `PlayerAction` row and `dod_control_point`
  still writing one is asserted in both directions, since that asymmetry is
  what `caps` depends on. The control is an unrelated `triggered a` line,
  without which a handler crediting everything would pass.
- The markers are comments; no behaviour changed.

### Fixed - alarms no longer depend on the debug level to be heard

- `printAlarm()`: a logging path that does not consult `DebugLevel`. Every
  alarm in this daemon went through `printEvent`, whose gate is
  `(($g_debug > 0) && ($g_stdin == 0)) || (($g_stdin == 1) && ($force_output
  == 1))`. The daemon reads UDP, so `$g_stdin` is always 0, the second clause
  can never fire, and the `force_output=1` passed at several call sites is
  inert - audibility rested entirely on `DebugLevel`. It worked only because
  the live config carries `DebugLevel 1`; quietening the daemon would have
  disabled a silent-pipeline detector with no other symptom.
  `printAlarm` lifts `printEvent`'s gate for the duration of one call rather
  than reimplementing it, so the line format is unchanged and anything
  grepping these codes is unaffected.
- Routed through it, and nothing else: `KTP_CAPTURE_STREAM_SILENT`, and the
  two `SQL_ERROR` reports for an unseeded `hlstats_Actions` - the silence that
  cost the Philly 2026 LAN every objective capture of the weekend. All three
  are bounded (once per half per stream, once per game/action, once per game
  at discovery) and all three report data being lost or a pipeline gone quiet.
  The per-event `KTP_*_DROP` reports keep `printEvent` deliberately: they are
  unbounded in volume and would flood a daemon someone had quietened on
  purpose. Their `force_output=1` argument stays, still inert; why it buys
  nothing under UDP is recorded at `printAlarm`.
- `scripts/selftest-alarm-audibility.pl` runs the shipped `printEvent` from
  `HLstats.plib` against the shipped `printAlarm` lifted out of `hlstats.pl`
  by marker - stubbing either would test the stub. At `DebugLevel 0` it
  asserts `printEvent` emits nothing *and* `printAlarm` emits, against a
  positive control proving the stdout capture reports output when there is
  any, and it asserts the two produce a byte-identical line at `DebugLevel 1`.

### Added - a declared-but-silent capture stream now warns at health time

- `KTP_CAPTURE_STREAM_SILENT`: when an end-of-half capture health row reports
  `attempted=0` for a stream the half cannot honestly lack, and the half
  produced enough producer markers overall to judge, the daemon prints a loud
  journal line naming the stream instead of only persisting another zero. In
  the ledgers a producer-side wiring break (a fleet module binary built before
  its forwards existed, or a capability skew between plugin and module) is
  byte-identical to "awaiting gameplay" - which is exactly how
  `ktp_grenade_entity_events` sat at zero rows across every completed half
  since schema-22 activation while its sibling streams flowed. `life`,
  `damage` and `frag` warn whenever a manifest was accepted; `grenade_entity`
  and `position` warn only when that manifest declared them; legitimately
  sparse streams (`assist`, `break`, `team_membership`) and
  `objective_attempt` (honestly absent on captureless maps) never warn. The
  marker floor is denominated in a count dominated by position-sampling
  cadence, so it is set to clear what an aborted half accumulates from
  sampling alone. Log-only: no drop, no schema change.
- The same tripwire also fires when capture health arrives for a busy half
  with **no accepted manifest at all** (judged once, on the half's `life`
  row). Health rows exist only in the capture contract and the contract's
  sole authorizer is an accepted manifest, so this case is unambiguously a
  wiring or authorization break - it is exactly what a producer/daemon
  capability-requirement skew looks like, where every manifest-gated stream
  goes dark at once while the daemon's only complaint is a
  `Capture manifest dropped` line nobody reads.

### Added - the repo carries the runtime libraries it loads

- Vendor the seven upstream HLStatsX:CE files `hlstats.pl` loads through
  `$opt_libdir` and that this repo never tracked: `ConfigReaderSimple.pm`,
  `TRcon.pm`, `BASTARDrcon.pm`, `HLstats_Server.pm`, `HLstats_Player.pm`,
  `HLstats_Game.pm`, `HLstats_GameConstants.plib`. Copied from the running
  daemon at `/opt/hlstatsx/scripts/` and byte-identical (md5) to
  `NomisCZ/hlstatsx-community-edition@0b5af096`, the ref Lane B already pins.
  Stock upstream, GPL-2.0-or-later, same licence as this repo; unmodified, and
  they stay that way - the KTP delta remains `hlstats.pl`, `HLstats.plib` and
  `HLstats_EventHandlers.plib`, and `deploy.ps1` still stages only those three.
- `scripts/selftest-runtime-closure.pl` derives the load set from the source
  and walks it transitively, so a bare checkout can no longer be missing a file
  the daemon requires. `require` dies on a gap and `do` only warns, which is
  why the `do` half went unnoticed; the check treats both alike and proves it
  reports a synthetic gap before reporting none on the real tree.

### Documented - why `grep -c '<marker> dropped'` cannot be a verify leg, and what to read instead

A deploy leg written as "`grep -c 'Move census dropped'` stays 0" read **1**, and the 1 was a
different failure from the one the leg guarded: the right number with the wrong cause. `CLAUDE.md`
now carries the three reasons and the fix, all derived from `origin/main`, nothing measured on
production.

The phrase is a catch-all over **13** return sites and **10** distinct message shapes spanning three
unrelated stages -- manifest capability, clock and match context, and field validation -- so a count
over it cannot tell a schema regression from a correlation-window miss.

Worse, and this is the half that makes a zero worthless: `$ev_status` reaches the log through
`printEvent`, which prints only when `$g_debug > 0` in UDP mode, and `$g_debug` is the `DebugLevel`
config directive. A quietened daemon answers 0 to any such grep forever, with nothing saying the
question was not asked. This repo already states the general case in `printAlarm`'s own comment --
"every detector routed through it goes silent the day someone quietens the daemon" -- and
`KTP_CAPTURE_STREAM_SILENT` uses `printAlarm` for exactly that reason. The `dropped` reasons do not,
and `force_output` cannot rescue them: `scripts/selftest-alarm-audibility.pl`, which
`corpus-regression` runs as "Alarms stay audible at DebugLevel 0", records that the gate's second
clause needs `$g_stdin == 1`, that the daemon reads UDP so it is always 0, and that "live config
happens to carry DebugLevel 1, so the detectors work today by coincidence". A deploy leg resting on
that coincidence is the defect, not the count it returns.

The durable, `DebugLevel`-independent home is `ktp_capture_health.rejection_reasons`, which the
hourly `capture-half-reasonless` leg already reads. A leg should match the reason there and keep the
phrase count beside it as a denominator, never as a second expectation. The entry also records the
three bounds that stop a zero in that column from being unconditional -- the unobserved-manifest
early return in `ktpRejectCaptureMarker`, the `$KTP_REJECT_REASON_MAX_DISTINCT` fold into `other`,
and `ktpFormatRejectReasons`' byte budget dropping the least frequent reasons first -- and that
`grep -c` exits 1 on zero, which is what stopped a daemon swap halfway on 2026-10-24, after the file
was installed and before the restart.

Documentation only; no Perl, no SQL and no schema changes.

## [0.3.15] - 2026-08-27

### Added - schema-22 objective and grenade entity facts

- Accept only the paired stats producer schema 22 manifest at the audited
  two-second position interval, with `objective_attempt` and `grenade_entity`
  required in manifest capabilities and end-of-half capture health. Bare
  telemetry uses an exact, 1024-byte-bounded grammar; only a successfully
  persisted schema-22 manifest authorizes and allocates sequence state for its
  exact server/match/half. Authorization stores a canonical manifest
  fingerprint. Any non-identical same-context replacement revokes the prior
  authorization and sequence state before validation or SQL; failure leaves it
  revoked, while an exact accepted replay preserves accumulated health state.
- Parse bare `KTP_OBJECTIVE_ATTEMPT` start/complete/stop markers using their
  producer match, half, map, clocks, and sequence. Migration 022 creates the
  append-only `ktp_objective_attempt_events` ledger with one immutable start
  and at most one terminal per attempt. Identical replay is a no-op;
  conflicting lifecycle facts fail closed. A terminal whose start was lost is
  retained as left-censored rather than fabricating a start.
- Parse bare `KTP_GRENADE_ENTITY` tracked/removed markers for weapon IDs 13,
  14, and 36 only. Canonical weapon names and the cached owner identity must
  validate, the owner resolves through the side-effect-free durable identity
  path, and private XYZ coordinates remain in the database. Rockets, mortar,
  other weapon IDs, and `detonated`/`exploded` kinds are rejected.
- `removed` deliberately means only that a tracked `(entindex, serial)` entity
  was removed. There is no detonation/explosion cause and no grenade-to-damage
  correlation claim in this contract.
- Migration 022 adds replay/lifecycle uniqueness and match timeline,
  objective, entity, and owner indexes. It is rerunnable and repairs missing
  named indexes using the MySQL/MariaDB-compatible information-schema pattern.
  Existing named indexes must have the exact uniqueness and complete ordered
  columns, and extra required/no-default columns are rejected because daemon
  inserts could not populate them.
  A pre-existing partial/incompatible table now fails before index ALTERs with
  a ledger-specific actionable sentinel instead of being silently described as
  repaired. The executable migration selftest covers clean apply, rerun, index
  repair, wrong same-name index uniqueness, extra required columns, and both
  partial-table failures in Infrastructure's ephemeral MySQL. A dedicated CI
  job runs this entry point in the production-parity Lane B database image.
- A duplicate-key race now reselects and compares the complete immutable row:
  only an exact concurrent replay becomes a no-op; a differing row remains a
  rejected conflict.
- `scripts/selftest-telemetry22.pl` executes the shipped validators and ledger
  handlers for validation boundaries, context failure, replay, reordering,
  left-censored terminals, conflicting terminals, weapon rejection, and honest
  removal terminology. It is wired into `capture-contract-selftests`.

### Operations

- The daemon and migration do not purge the new ledgers. KTPInfrastructure's
  match-type retention job must include both tables before production rollout.

### CI — Lane B's `amxx_ref` now comes from the harness lineage

- `corpus-regression.yml` fed `amxx_ref` the pull request's base ref while the
  harness is pinned `@preprod`. For a PR into `main` that paired a preprod
  harness and preprod infrastructure with KTPAMXX `main` — three repositories
  assembled from two lineages, and the lane then dies during artifact assembly
  for a reason no pull request caused. `daemon_ref` stays an expression: this
  repository is the artifact under test, and pinning it would leave the lane
  reporting on code the PR never touched.
- `scripts/check-lane-refs.py` enforces that pairing, with `--selftest` proving
  it rejects each way a call can straddle lineages. Which input is under test is
  per-repository, so this is not KTPAMXX's copy — pointing that one at this
  workflow flags `daemon_ref`, the input that is correct here, and says nothing
  about `amxx_ref`.

## [0.3.14] - 2026-08-25

### Fixed — an empty quoted field now parses as absent, not as a value

- **`getProperties` stored `("")` fields as a present empty string**, which
  defeated every `// default` downstream (defined-or sees `""` as defined) and
  then numified to `0`: a blank `k_prone` read as "standing", a blank `k_clip`
  as an empty magazine instead of the `-1` read-failed sentinel, and a half
  with no real data read as a complete one — a phantom record, with nothing
  erroring. Reachable without a malformed producer, because `formatex`
  truncates markers tail-first.
- An empty quoted field is now skipped: the key is absent from the returned
  hash, indistinguishable from an omitted property — which is what an empty
  field means. The frag-context certification path already renders this as
  `<absent>` rather than `''` in `KTP_BAD_PROPERTY`; certification outcomes do
  not change.
- `scripts/selftest-getproperties-empty.pl` executes the real sub extracted
  from `hlstats.pl` (no mirror), asserting the defect case, the consumer
  defaults, quoted `"0"` staying a value, and the DoD:S `player_a`/`player_b`
  rename surviving an empty first player. Fails 6 of 16 on the pre-fix code.
  Wired into `capture-contract-selftests`.

## [0.3.13] - 2026-08-25

### Added
- Persist per-half capture manifests from `stats_logging` 1.17.0 and reconcile
  producer attempted/enqueued/dropped/emitted counters against daemon receipts,
  accepted rows, rejected rows, correlation failures, duplicate/reordered
  markers, and global producer-sequence gaps (migration 021).
- Persist producer sequence numbers across frag context, damage, position,
  assist, life, objective-state, and cap-break facts. Cap breaks now retain the
  exact flag, stopped victim, and producer incident id instead of requiring a
  lower-bound grouping heuristic.
- Retain the match that most recently refreshed each idempotent static flag
  position, allowing objective metadata coverage to be verified per rollout.
### Fixed — an absent damage ledger no longer publishes as a measured zero

- **`ktp_match_stats.damage` was written as `0` for every player on every instance that does not
  produce `ktp_damage_events`.** `COALESCE(dmg.damage, 0)` cannot tell *this player dealt no damage*
  from *this half was never captured*, and the aggregate feeds the site, the export to ktpleague.gg,
  and anything weighting on damage — so an absence was being published as a measurement.
- The ledger is now probed per match/half before the aggregate is written. A half **with** ledger rows
  keeps `COALESCE(..., 0)`, so a player who dealt no damage still records `0`. A half **without** any
  ledger rows writes `NULL`, and a consumer can tell the two apart.
- No migration: `ktp_match_stats.damage` is already nullable.
- The decision is a named function (`ktpDamageExpr`) so it is testable in isolation;
  `scripts/selftest-damage-absence.pl` executes it out of the source between markers, so a revert
  fails the test rather than silently passing. Wired into `capture-contract-selftests`.

## [0.3.12] - 2026-08-24

### Added
- `frag_context_certified` (migration 020), separating "a marker consumed this
  row" from "the context on this row can be trusted". `frag_context_recorded`
  has to be set on every row a marker takes, or a second marker can rewrite one
  the first already claimed -- the defect migration 018 fixed on the break side.
  Certification asks the opposite question and the two answers diverge exactly
  when a property arrives absent, blank or malformed, so one column cannot carry
  both. Cutover and backfill queries want the new column.
  ⚠️ Migration 020 must be applied before this daemon starts: its
  frag_context UPDATE names the column, and a write to a column that does not
  exist fails inside MySQL with the whole statement lost.
  It ships no backfill. Certification is a claim made from what came off the
  wire, and no query over rows already written can re-derive it: every context
  default is also a legal reading -- `k_prone = 0` is standing, `k_clip = -1` is
  a failed read, `is_last_flag_defense = 0` is not defending -- so a defaulted
  column and a measured one are identical. The header carries the pre-flight and
  the conditions under which an operator may fill it in by hand.

### Fixed
- Validate every frag-context property against the producer's format instead of
  defaulting it with `//`. `getProperties` yields `""` for an empty field and
  this daemon runs without warnings, so a blank or non-numeric value numified
  silently into a measurement: `k_prone` became "standing", `k_clip` became an
  empty magazine rather than the reserved read-failed sentinel. This is the same
  false-default the break-context path was corrected for, still live on the path
  that writes the very column that case is named after. Values are bounded to
  the narrower of the column and the producer's own range, so a bad one cannot
  abort the UPDATE under strict mode; an unusable property is reported as
  `KTP_BAD_PROPERTY` naming the field; and the row is still written and still
  claimed, because a partial payload can carry a real headshot and that feeds
  the ladder. Only the certification is withheld.
  Positions are excluded: those columns are nullable, so NULL already reads as
  unknown.
- Keep the `headshot_kill` branch on FIFO, and record why, after nearly
  changing it. Its emitter buffers the marker and flushes on a timer while the
  engine's kill line reaches the daemon immediately, so the marker is
  systematically late: "newest unclaimed" is routinely a kill that happened
  *after* the one the marker describes. `ktp_stats_capture.inc`'s file header
  documents the technique as newest-first for both markers, which is what
  prompted the change and is not what the buffered emitter does. Neither
  ordering is exact -- this marker fires per headshot rather than per kill, so
  an earlier unmarked body shot can still absorb the flag, and no producer clock
  reaches this branch to settle it. The aggregate `SUM(headshot)` feeding the
  ladder is unaffected either way; what moves is which row carries the flag.
- Guard migration 019 on whether 020 has been applied, and make it a no-op once
  it has. 019 reads "flag set, every context column at its default" as proof the
  flag is false. That inference does not survive this release: the daemon now
  writes exactly that shape for an unusable payload while still claiming the
  row, and a genuinely certified kill can legitimately measure every default at
  once. Re-running it afterwards would withdraw live claims and re-open those
  rows to correlation.

## [0.3.11] - 2026-08-22

### Fixed
- Correlate DODX's precise DoD alternate-fire names (rifle butts, bayonets,
  folding/scoped variants, and the British knife) with the owning weapon name
  emitted by the stock game log. Correlation remains fail-closed on the exact
  server, killer, victim, and producer second; only an explicit one-way weapon
  alias is accepted, so a missing ordinary frag cannot shift context onto an
  unrelated row.

## [0.3.10] - 2026-08-22

### Fixed
- Correlate `break_context` markers exactly once. The UPDATE that attaches
  contester count, time remaining and capout state to a `cap_break` had no claim
  guard, so a dropped `cap_break` UDP line whose context marker still arrived
  would rewrite the player's PREVIOUS break inside the 60-second receipt window
  with the new break's numbers. That UPDATE matched a row, so it reported
  success and the existing `KTP_NO_ROW_MATCHED` diagnostic never fired -- wrong
  data was indistinguishable from right data. Migration 018 adds
  `break_context_recorded`, mirroring the Frags-side guard from migration 012.
  Ordering stays newest-first rather than adopting the frag path's FIFO: that
  path narrows to the exact producer second, this one has only the receipt
  window, where the newest unclaimed break is the better pairing.
- Record an unknown `is_capout` as NULL instead of 0. Migration 007 gave the
  column `NOT NULL DEFAULT 0` while its two siblings defaulted to NULL, so a
  break whose context marker never arrived was stored identically to a break
  the plugin measured and found was not a capout. Migration 018 makes it
  nullable. The column default is what resolves the ambiguity for a row that
  was never correlated; the daemon's matching NULL write is defensive, since
  the current producer emits all three properties unconditionally and only a
  truncated datagram reaches that branch. ⚠️ Note the `MODIFY` changes the
  default for **every** row of the table, not just `cap_break` -- the generic
  event insert does not name `is_capout`, so all future action rows take NULL
  where they took 0.
- Treat a malformed or empty break-context property as unknown rather than
  zero. `contester_count`, `time_remaining` and `is_capout` are validated
  against the producer's own formats and bounded to their columns; anything
  else is stored NULL and logged as `KTP_BAD_PROPERTY`. Previously a bare
  `defined` test let `getProperties`' empty-field `""` -- and any non-numeric
  value, via Perl numification -- land as a measured 0, silently, since this
  daemon runs without warnings enabled. Bounding also stops an out-of-range
  value aborting the whole UPDATE under strict mode.
- Withdraw `frag_context_recorded` from rows that carry no context
  (migration 019). Rows the `headshot_kill` branch flagged assert that their
  context columns are real measurements when every one of them is still at its
  default. The correction keys on that contradiction rather than on a date or a
  server, so it stays correct whenever it runs; `headshot` is left untouched,
  because it is the one thing those rows did measure and it feeds the ladder.
  ⏳ Time-sensitive: today every flagged row came from the defective path, and
  that stops being true once any instance emits `frag_context`.
- Stop the `headshot_kill` branch setting `frag_context_recorded`. That flag is
  read as "the context columns hold real measurements", but this marker carries
  only killer, victim and weapon, so every row it touched certified context that
  was never collected. The branch now sets `headshot` alone and uses
  `headshot = 0` as its own claim guard -- in DoD the stock kill line never
  carries a headshot property, so these markers are the column's only writer.
  The neighbouring comment calling the branch dead code is corrected with it:
  `headshot_kill` was retired in the plugin SOURCE only, and instances still
  running the older `stats_logging` build emit it and never emit `frag_context`.
- Do not report a false `Unresolved action` SQL error when a known action is
  deliberately disabled for the PlayerAction leg. The generic trigger
  dispatcher probes both action shapes, so victim-aware actions such as
  `assist` must be allowed to reject PlayerActions while still recording once
  in PlayerPlayerActions. Truly absent action definitions remain loud.

### Fixed
- Do not report a false `Unresolved action` SQL error when a known action is
  deliberately disabled for the PlayerAction leg. The generic trigger
  dispatcher probes both action shapes, so victim-aware actions such as
  `assist` must be allowed to reject PlayerActions while still recording once
  in PlayerPlayerActions. Truly absent action definitions remain loud.

### Added
- Persist validated per-player life starts and ends through event type 611 and
  migration 016. The new ledger records spawn/context-live starts and
  death/disconnect ends with explicit producer match, half, team, class, engine-time,
  and player correlation context. Live/freeze state remains NULL because the
  emitter cannot observe MatchHandler's private stats-pause flag; receipt-time
  daemon state is deliberately not substituted. Duplicate/replayed markers are
  idempotent, and match/half attribution must resolve to exactly one persisted
  `ktp_matches` start/end interval containing producer `event_epoch`. Zero,
  overlap, explicit-half disagreement, and match-id case mismatch all fail closed.
- Migration `017_capture_clocks_and_assists` adds nullable producer match/half
  and clocks to frag/damage facts, changes new damage rows' `event_time` to the
  producer epoch (with receipt time only as an old-emitter fallback), and creates
  the canonical `ktp_assist_events` companion ledger. The existing generic
  `assist` PlayerPlayerAction remains intact and rating-neutral. Timed analytics
  must use `producer_match_id`/`producer_half`, never the legacy receipt-time
  match fields.
- Every AMXX-buffered player marker (life, assist, frag, damage, cap break,
  break context, and position sample) uses side-effect-free identity parsing
  and durable player ids. The upstream `getPlayerInfo` path can disconnect an
  in-memory player when the same Steam identity appears under an older userid;
  a delayed marker can therefore no longer disconnect a legitimate reconnect.
  Generic assist/cap-break actions retain their rating-neutral stock handlers
  through a copied exact-live tuple. The focused Perl regression is wired into
  pull-request CI.
- Authoritative frag clocks are attached only to a same-tuple frag in the exact
  producer `event_epoch` second, FIFO within that second. Missing UDP markers
  cannot shift a later clock onto an older frag. Frag and damage producer clocks
  require one exact DB match interval and explicit half agreement; a bounded
  interval cache prevents per-hit DB queries. Old/warmup emitters silently keep
  their legacy facts with producer fields NULL, while genuine proof failures are
  aggregated rather than flooding the journal.
- Persist a compact per-match flag-ownership timeline through
  `KTP_FLAG_STATE` markers and migration 015. Each half starts with one
  baseline row per flag and records only subsequent owner changes, allowing
  positional samples to be classified as attacking, holding, or defending.
  A natural unique key makes retry or duplicate-log delivery idempotent.
- Persist KTPMatchHandler's numeric match type on each `ktp_matches` half via
  migration 014. Missing or invalid classifications remain NULL and are never
  eligible for type-based retention.
- Accept the backward-compatible `(type "N")` property on `KTP_MATCH_START`
  markers and fill a previously NULL classification without overwriting an
  existing value.

## [0.3.8] - 2026-08-16

### Fixed
- **KTP-owned tables now use the same collation as the existing HLStatsX
  event tables.** MySQL 8 can otherwise create new `utf8mb4` tables with
  `utf8mb4_0900_ai_ci`, while the existing schema uses
  `utf8mb4_unicode_ci`. A late frag-context cache refresh then fails when it
  joins the differently collated `match_id` columns. Migration 013 normalizes
  existing KTP tables and the create scripts now pin the compatible collation.
  Migration 013 must run before this daemon.

## [0.3.7] - 2026-08-16

### Fixed
- **A frag context arriving just after `KTP_MATCH_END` now refreshes the
  affected headshot cache row.** Canonical frag rows were correct, but the
  already-aggregated per-half and total `ktp_match_stats` rows could remain
  one headshot behind. The refresh runs only with no active match context and
  only for the affected killer in matches ended within 30 seconds, keeping it
  off the live per-kill path.

## [0.3.6] - 2026-08-16

### Fixed
- **Frag context can no longer rewrite a previously enriched kill.** Every frag
  row is now claimed once via `frag_context_recorded`, in FIFO order, within a
  ten-second window. This closes the observed case where the stock UDP frag line
  was lost but its later `frag_context` marker survived and overwrote an older
  same-killer/victim/weapon row. Migration 012 must run before this daemon.

- **An empty quoted field no longer swallows the rest of the line.** `getProperties`
  matched a quoted value with `"(.+?)"`, which requires at least one character — so
  `(matchid "")` could not match the quoted branch at all, and the lazy match ran on to
  the *next* quote pair. `(matchid "") (map "dod_harrington") (half "2nd half")` parsed
  as `match_id = ") (map "dod_harrington`, a phantom id that spread across **13 tables
  and 721 rows** at the Philadelphia 2026 LAN before anyone noticed. `.+?` is now `.*?`.

  The upstream trigger is already fixed — KTPMatchHandler no longer starts a half with
  an empty match id — so this is the amplifier rather than the cause. It is worth
  closing anyway: it fails **silently**, it corrupts across every table an event
  touches, and any future emitter writing an empty field re-opens it.

  ⚠️ **Test this with an EMPTY quoted field.** A malformed-input suite passes while this
  case still breaks, which is precisely how it survived.

  Verified by extracting the regex from the edited file and parsing the original
  corrupting line: `matchid` now yields the empty string, with `map` and `half` intact.
  Normal values, values containing spaces, bare unquoted values and a trailing empty
  field all parse unchanged.

- **The UDP receive buffer now asks for what the box is configured to give.**
  `net.core.rmem_max` was raised to 25MB and provisioned, but the request here stayed
  at 1MB — so the socket got 1MB on a box configured for 25, and the raised ceiling
  looked like a fix while changing nothing. Measured on the live daemon: it logged
  `Socket receive buffer: 2048KB`, the kernel's doubled view of 1MB. `$want_rcvbuf` now
  matches the ceiling.

  ⚠️ **A ceiling is not a request.** `rmem_max` caps what a process may ask for; it
  never grants anything on its own. The warning block below the request already reports
  a shortfall, so a future mismatch says so at startup instead of being inferred from
  lost log lines.

### Known, not fixed here
- **A bare boolean key followed by ` (` still mis-parses.** `(flagindex) (map "dod_anzio")`
  yields key `flagindex)` with the remainder as its value, because `\S+` is greedy and
  `)` is not whitespace — so the `# boolean property` branch is unreachable whenever a
  space follows. Present before this change and after it. Fixing it means altering
  `\S+`, which changes how every other line parses, and no real log sample carrying a
  bare boolean was available to test that against.

## [0.3.5] - 2026-08-12

### Added
- **An action missing from `hlstats_Actions` now says so instead of vanishing.**
  The upstream handler tests `defined($g_games{...}{actions}{$action}) && ...{paction}`
  and, when that fails, simply does not record the event — no error, no counter, no log
  line. At the Philadelphia 2026 LAN the actions table was never seeded for `dod`, so
  **every `dod_control_point` and `dod_capture_area` of the weekend was parsed and
  discarded**, and nobody found out until the objective columns turned up empty days
  later. `ktpWarnUnresolvedAction()` now reports each distinct unresolved action once
  and tallies the rest, so a misconfiguration is loud on the first capture rather than
  silent for three days.
  The guard is deliberately additive — it sits *beside* the upstream test rather than
  restructuring it, so the base handler's control flow is untouched.
- **Startup assertion that the actions table is populated.** `ktpAssertActionsSeeded()`
  runs once per game at server discovery and reports the row count, or an error if it
  is zero. One line at startup against a weekend of lost objectives.
- **The UDP receive buffer now reports when the kernel did not grant what was asked.**
  The socket requests 1 MB; Linux silently clamps that to `net.core.rmem_max` and then
  reports back double whatever it granted. A request that was quietly cut is exactly
  the condition that drops log lines once several servers are busy, and nothing else
  in the daemon notices. Note the doubling when reading the number — a healthy 1 MB
  grant prints as 2048 KB.
- **Write-path health counters, surfaced every 5 minutes when non-zero** —
  `KTP_HEALTH sql_failed=N sql_retried=N unresolved_actions=N`. Silent when all three
  are zero, so it does not become noise to scroll past.

### Changed
- **`execNonQuery` retries once before giving up.** The common failure is a connection
  that died between the `ping()` and the write; a genuinely bad statement fails
  identically twice and is still reported, so the retry cannot turn a real error into
  a silent one. Retries that succeed are counted and logged too — a rising retry count
  is what a database connection dying under load looks like, and it otherwise looks
  like nothing at all.

### Fixed
- **`VERSION` said 0.3.3 while `CHANGELOG.md` and `README.md` both said 0.3.4.** The
  file was never bumped with the release; corrected here.

### Notes
- ⚠️ **None of this would have saved the LAN's 982 lost frags.** Those died in the UDP
  receive path before the daemon ever saw them — there is no copy to retry and no event
  to count. What is recoverable is *knowing*: the kernel's `RcvbufErrors` counter is the
  only signal, and on the production data server it currently reads **5,404**, so the
  fleet is dropping log lines today. Sampling that per half is tracked in
  KTPInfrastructure, not here — the daemon cannot see its own dropped packets.

---

## [0.3.4] - 2026-08-09

### Fixed
- **Accumulator flush was not time-gated, so it ran on nearly every housekeeping
  pass.** `flushEventTable()` two lines above its call site is gated on a 30-second
  interval; `flushAccumulators()` had no such gate at that site, so during a live
  match with a steady kill stream it drained and issued its `hlstats_Roles` /
  `hlstats_Weapons` / `hlstats_Maps_Counts` UPDATEs at roughly per-frag cadence —
  the exact MySQL round-trip pattern the batching rewrite exists to remove, on the
  one daemon serving the whole fleet. The in-source comment already claimed
  "flushed every 30s", so the gate was intended and simply never written. Now gated
  on its own `$g_accum_lastflush` timestamp with the same 30s interval.
  The shutdown (`flushAll`) and pre-aggregation call sites stay ungated — those
  must drain unconditionally.

### Changed
- **Half-string parsing de-duplicated.** The `/^1/`, `/^2/`, `/^OT(\d+)/` ladder was
  copy-pasted identically into `doEvent_KTPMatchStart` and `doEvent_KTPHalfEnd`, with
  nothing keeping the two in step if the numbering scheme ever changed. Both now call
  `parseHalfNumber()`. Behaviour is unchanged — verified by differential test over 16
  inputs (including `undef`, empty, `OT10`, lowercase `ot1` and non-matching junk):
  0 mismatches.

---

## [Unversioned] - 2026-03 to 2026-08

Work from between 0.3.3 and 0.3.4 that shipped without a version cut. This heading read
`[Unreleased]` until 2026-11-14, which gave the file two `[Unreleased]` headings.

### Added
- **Per-player flag-capture completions** (`sql/migrate_010_flag_captures.sql`,
  `scripts/hlstats.pl`) — new `ktp_flag_captures` table and
  `doEvent_KTPFlagCapture` handler (event type 609) record DoD 1.3's own
  `dod_capture_area` engine event, previously discarded silently (no
  `hlstats_Actions` row existed for it — the same failure mode the 0.3.5
  entry below describes for the Philly LAN) and only ever explored ad hoc
  from raw logs (KTPInfrastructure's `composite_v2.py`).
  - The real GoldSrc log line is `"Player<uid><steamid><Team>" triggered a
    "dod_capture_area" - "POINT_NAME"` — a bare dash-suffixed quoted string,
    **not** the parenthesized `(key "val")` shape `getProperties()` expects.
    That function's own DoD-specific `$dods_flag`/`flagindex` handling is
    for DoD:**Source**'s different log format and never matches these
    GoldSrc 1.3 lines — confirmed by checking our own captured Lane B log
    against it, not assumed. The point name is parsed directly out of the
    raw trailing text instead of routing through the generic properties
    parser.
  - Deliberately a direct `INSERT` (same shape as `ktp_position_samples`/
    `ktp_damage_events`), not a generic-dispatcher `hlstats_Actions` seed —
    seeding one would have meant fighting the parser for a shape it wasn't
    built for, for a table (`hlstats_Events_PlayerActions`) with no columns
    for the data that actually matters here (which flag, how many cappers).
  - One row per capping player, on purpose. DoD 1.3's own capture mechanic
    requires some points to have two players standing on them
    simultaneously to complete a cap, others need only one — the engine
    emits one line per capping player plus a redundant team-level line
    carrying no information the per-player rows don't already have (team is
    on every row). That team-level line is left unhandled rather than
    double-recorded. Multi-capper detection is a query-time
    `GROUP BY (flag_name, event_time) HAVING COUNT(*) > 1`, not a stored
    column — same "raw facts, classify at query time" convention
    `ktp_position_samples` already established.
  - Live-verified against the 2026-08-13 Lane B run's captured log before
    writing the migration: 5 real two-player captures observed (a
    `Team "..."` line followed by exactly 2 per-player lines, same
    timestamp, same flag), confirming the row shape and the multi-capper
    query pattern both hold against real DoD 1.3 engine output.

- **Periodic roster-position samples** (`sql/migrate_008_position_samples.sql`,
  `scripts/hlstats.pl`) — new `ktp_position_samples` table and
  `doEvent_KTPPosition` handler (event type 608) record every
  `position_sample` marker KTPAMXX's `ksc_position_broadcast_task` emits
  (every 30s per connected, alive player): player, team, `(x, y, z)`,
  `game_time`, and `match_id`/`half` from the same round-live gating
  `recordEvent()`/`doEvent_KTPDamage` use. Same dispatch shape as
  `break_context` — a single-action `"Player" triggered "position_sample"
  (props)` line, routed through the `$ev_verb eq "triggered"` branch — but
  a standalone direct `INSERT` like `doEvent_KTPDamage`, not an `UPDATE`
  onto an existing row, since there's no prior event to attach this to.
  Raw facts only, on purpose: no positional/"holding" judgment happens in
  this handler, that's entirely query-layer, reading this table plus
  `ktp_flag_positions`. Live-verified: 129 real samples in a short Lane B
  run, correct team/position/game_time, correct `match_id`/`half` gating
  (`NULL`/0 in warmup and halftime, tagged during live play).

- **Break context, flag positions, and last-flag-defense**
  (`sql/migrate_007_break_context.sql`, `scripts/hlstats.pl`).
  - `ktp_flag_positions` (new table) — static per-flag `(x, y)`, upserted from
    a `KTP_FLAG_POSITION` marker (event type 607, `doEvent_KTPFlagPosition`)
    on every map load. Keyed on `(server_id, map_name, flag_index)` so
    repeat loads (warmup, halftime reload) don't accumulate duplicates.
  - `hlstats_Events_PlayerActions` gains `contester_count`, `time_remaining`,
    `is_capout` — a follow-up `break_context` marker (event type 606) on
    every `cap_break`, same flush-then-UPDATE-most-recent-row technique
    `frag_context` uses on Frags, matched here by `(playerId, actionId)`
    with the `cap_break` action id read from the in-memory actions table
    rather than a DB round-trip.
  - `hlstats_Events_Frags` gains `is_last_flag_defense`; `frag_context`'s
    handler (901) extended to set it plus the row's *existing* (stock)
    `pos_x/y/z`/`pos_victim_x/y/z` columns from new `k_position`/`v_position`
    properties — no migration needed for those, verified against
    `base-schema.sql` before assuming a new column was required.
  - **Last-flag-defense keys off kill position relative to the defended
    flag, not the break queue** — per the operator's correction, a defender
    who kills a would-be ninja before they start capping is defending just
    as much, and the break queue structurally cannot see a kill that never
    touched a capture zone. Computed plugin-side (needs live flag-ownership
    state); `is_capout` and `is_last_flag_defense` share the same
    "does this team own exactly one flag" test, asked at two different
    event types.
  - `perl -c` verified inside the Lane B image.

- **Per-hit damage ledger** (`sql/migrate_006_damage_ledger.sql`,
  `scripts/hlstats.pl`) — new `ktp_damage_events` table and `doEvent_KTPDamage`
  handler (event type 605) record every `client_damage` hit KTPAMXX emits:
  attacker, victim, weapon, raw damage, a capped damage value, hitplace,
  `game_time`, and `match_id`/`half` from the same round-live gating
  `recordEvent()` uses. **Not** routed through the daemon's generic
  `recordEvent`/`hlstats_Events_*` batching — that machinery is config-driven
  around the stock event set, so this is a standalone table with a direct
  per-event `INSERT`, matching how `KTP_MATCH_*` is already handled.

  **`damage_capped` is the KTPR-facing column, not `damage`.** DoD's raw
  per-hit value is the nominal weapon value with multipliers applied
  (headshot, wallbang) and is not clamped to a player's actual 0-100 HP pool
  — a single hit can log 400+. `damage_capped` is `MIN(damage, 100)`,
  computed plugin-side, matching the convention CS2 uses for the same
  reason. Raw is kept for anyone who wants the uncapped weapon-power
  reading; nothing is discarded, but a rating or aggregate should sum the
  capped column, or one absurd wallbang could outweigh several clean kills.

- **Frag context recorded on every kill** (`sql/migrate_005_frag_context_columns.sql`,
  `scripts/hlstats.pl`) — headshot, killer/victim prone state, killer/victim
  scope state, and killer/victim clip/ammo now land on `hlstats_Events_Frags`
  for every kill, not just headshots. New `frag_context` handler (event type
  901) in `hlstats.pl`, same flush-then-UPDATE-most-recent-row technique the
  old `headshot_kill` handler (900) used — that handler is left in place as
  dead code, since KTPAMXX no longer emits the line it matches, but nothing
  needs it removed either. Eight new columns, all guarded/idempotent on both
  MySQL and MariaDB per `ktp_schema.sql`'s pattern; `headshot` itself is not
  new, it already existed from the marker this retires.
- **DoD cap breaks are now recorded** (`sql/migrate_004_cap_break_action.sql`) —
  seeds the `hlstats_Actions` row for the `cap_break` lines KTPAMXX's
  `ktp_stats_capture.inc` emits when a player kills an enemy off a point their
  team was capturing. No daemon code change; same single-player action path the
  existing DoD capture actions use. `reward_player` is 0 (see the assist entry).
  Records *that* a break happened, not *which* point — the `(flag "...")`
  property is dropped by `doEvent_PlayerAction` until the break-context phase
  teaches it to parse one.
- **DoD assists are now recorded** (`sql/migrate_003_assist_action.sql`) —
  `hlstats_Events_PlayerPlayerActions` has been empty since it was created,
  because nothing ever emitted a player-vs-player action for DoD and the engine
  logs no damage events for the daemon to derive assists from. KTPAMXX's
  `ktp_stats_capture.inc` now emits `triggered "assist" against` lines; this
  seeds the `hlstats_Actions` row that lets the existing dispatcher record them.
  **No daemon code change** — the line rides the same generic player-vs-player
  path KTP's own `headshot_kill` marker already uses.

  `reward_player` is 0 on purpose: assists must not move HLStatsX's `skill` ELO,
  or adding a stat would silently re-rate the whole ladder. `for_PlayerActions`
  is `'0'` on purpose too — the dispatcher calls both action handlers for one
  line, so enabling both flags would record the assist twice (once without the
  victim) and double-apply the reward.

### Fixed
- **`frag_context`/`break_context`/`headshot_kill` markers could silently
  corrupt a stale row when a frag or cap_break line was dropped.** Found by
  an independent production-rollout audit, not by this project's own Lane B
  testing (which never simulates dropped UDP lines). GoldSrc log delivery
  is fire-and-forget UDP; the marker+UPDATE technique used throughout the
  frag-context/break-context/damage-ledger phases matched on
  `serverId + killerId + victimId + weapon` (or `playerId + actionId` for
  breaks), `ORDER BY id DESC LIMIT 1`, with no time bound and no rowcount
  check. If the primary event line was lost but its follow-up marker
  survived, the UPDATE silently rewrote the *previous* matching row —
  potentially from an earlier match — with the new kill's context. Fixed by
  bounding every one of these UPDATEs to `eventTime >=
  FROM_UNIXTIME($ev_unixtime - 60)` (the event's own parsed-log-time clock
  basis, not SQL `NOW()` — the two diverge by design during offline replay,
  and by drift under any live processing backlog) and logging a
  `KTP_NO_ROW_MATCHED` line whenever the bound legitimately finds nothing to
  update. Validated with two Lane B replay controls: (a) frag + context
  together still updates correctly (verified column-by-column against the
  source log's own properties); (b) a synthetic dropped-frag-line replay,
  built specifically to have a genuinely older matching row available to
  corrupt, first reproduced the exact silent-corruption defect against the
  pre-fix code (old row's `headshot`/`k_clip`/`k_ammo`/position all
  overwritten from an unrelated, later marker), then confirmed the fix
  leaves that old row untouched and logs the warning instead. `execNonQuery`
  (`HLstats.plib`) now returns its own affected-row count so callers can
  check it directly — additive only, every existing caller already ignores
  the return value.

  **Third validation, from a real bot-driven Lane B match (2026-08-13), not
  just the two synthetic replay controls above.** A 16-bot, 156-kill match
  organically tripped `KTP_NO_ROW_MATCHED` 5 times on `frag_context` — not
  from a dropped frag line (the match's own `kills`/`frags` counts matched
  156/156 exactly) but from a genuine ordering race: the daemon's own log
  showed a `KTP_NO_ROW_MATCHED` timestamped *between* two successful
  `frag_context` UPDATEs from the same second, i.e. the buffered context
  marker (flushes on its own 5s cycle) reached the daemon before its primary
  kill line had been inserted into `Frags` yet — UDP does not guarantee send
  order, and Lane B's bots sustain a far higher kills/sec rate than real
  human play. The fix's bound correctly discarded each of the 5 rather than
  risking a wrong-row match; net effect was 5 kills (~3.2% of this
  artificially bot-dense run) missing their `frag_context` properties
  (headshot/prone/scope/clip/position), not corrupted data. Accepted as
  correct, documented behavior — discard-over-corrupt was always the goal,
  and the real-match rate is expected to be lower than this synthetic
  ceiling. Not pursuing a retry/requeue for the race; see
  `docs/handover/` in KTPInfrastructure for the full Lane B run writeup.
- **DoD suicides are now recorded** — `hlstats_Events_Suicides` had been empty
  fleet-wide, and `ktp_match_stats.suicides` therefore always 0, since the table
  was introduced. The cause was dispatch, not handling: the only branch in
  `hlstats.pl` that called `doEvent_Suicide` sat inside the regex that requires a
  bracketed `[x y z]` coordinate block, which is CS:GO's log format. DoD emits
  `"Player<uid><steamid><team>" committed suicide with "weapon"` with no
  coordinates, so it fell through to the generic `"player" verb "obj_a"` branch —
  which lists suicides in its own comment header but never actually checked for
  the verb. Added that check. `doEvent_Suicide`, the `Suicides` schema, the `half`
  and `match_id` tagging, and the `ktp_match_stats` aggregation were all already
  correct and needed no changes, so the fix is purely additive.

### Schema
- **`ktp_schema.sql` now RUNS on MySQL, and is idempotent in both directions**
  (2026-08-11). Eight statements used MariaDB-only `ADD COLUMN IF NOT EXISTS` /
  `CREATE INDEX IF NOT EXISTS`; MySQL rejects those with ERROR 1064 at any
  version, and because the file applies as one batch the first rejection
  aborted everything after it. Nothing failed in production only because the
  live database was built incrementally and nobody re-runs the file — the
  exposure was the next fresh provision or DR rebuild, which would have come up
  missing `match_id` on four event tables and all three `ktp_*` tables while
  the daemon ran against it happily, writing rows that silently lose their
  match attribution. Each change is now guarded by an `information_schema`
  lookup executed through a prepared statement: plain SQL, no privilege the
  migration did not already need, and no change to the operator runbook.
  Bare `ALTER` was not an option — it is ERROR 1060 on an already-applied
  database, which is the path production takes.
  Gated on a disposable MySQL 8.0.46: fresh install applies everything,
  a second run is a clean no-op, a production-shaped database is a no-op, and
  running with no database selected aborts at ERROR 1046 rather than silently
  guarding to "nothing to do". The control that makes those meaningful — the
  old file on the same fresh database — fails at 1064 and applies nothing.
  ⚠️ The file is declarative, so it is **not** a guaranteed no-op on the live
  database: `idx_match_id` is currently present only on `hlstats_Events_Frags`,
  never having been created on `_Teamkills`, `_Suicides` or `_PlayerActions`.
- **`ktp_schema.sql` now loads on MySQL 8.x** (2026-06-21) — `ktp_matches.server_id` was
  `INT` with a FOREIGN KEY to `hlstats_Servers(serverId)`, but `serverId` is `INT UNSIGNED`
  and the HLStatsX base tables are MyISAM (no FK support). Both the InnoDB-FK-to-MyISAM and
  the signedness mismatch fail with errno 1824, so the KTP match tables were never created.
  Dropped the FK (`server_id` stays an indexed column; integrity is enforced app-side) and
  made `server_id` `INT UNSIGNED`. Surfaced provisioning the July LAN box.

### Documentation
- README brought up to 0.3.3: round-state filtering was shipped without any doc
  change, so the README still described 0.3.2 semantics. Added event types 603/604,
  the two new untagged-inside-a-match contexts (freeze time, inter-half gap), and a
  note that those NULLs are deliberate — the previous "all events tagged" claim was
  a wrong-diagnosis trap for anyone investigating low match frag counts.
- Documented the `half` column on the event tables, split fresh-install vs. upgrade
  SQL paths, added the missing `hlstats.conf` DB-config step (`DBName` must be
  overridden to `hlstatsx` — the built-in default is `hlstats`), and corrected the
  MySQL prerequisite to 8.0+ to match `migrate_002` and the deployed servers.
- `CLAUDE.md`: relabeled `HLstats_EventHandlers.plib` as containing KTP delta (it was
  marked "NOT KTP", which would lose `ktpTrackMatchPlayer` on a fork-rebase), and
  appended the three 0.3.3 `KTP_DEBUG` trace points.
- `deploy.ps1`: corrected the staging path to `N:\Nein_\KTP Git Projects\KTP DoD Server\hlstatsx`
  (the old path does not exist, and `New-Item -Force` silently created a bogus tree
  one level too high and reported success), and corrected the header comment — the
  script stages locally, it never reaches the data server.

## [0.3.3] - 2026-03-24

Companion to KTPMatchHandler v0.10.101 round-state filtering.

### Added
- **`KTP_ROUND_FREEZE` handler (event type 603)** — sets `round_live = 0` on the match
  context, pausing `match_id` tagging.
- **`KTP_ROUND_LIVE` handler (event type 604)** — sets `round_live = 1`, resuming tagging.

### Changed
- **`recordEvent` gated on the `round_live` flag** — freeze-time kills get
  `match_id = NULL` and are excluded from match stats.
- **`doEvent_KTPMatchStart` initializes `round_live = 1`** by default.
- **`doEvent_KTPHalfEnd` clears the match context entirely** so inter-half kills
  aren't tagged.

---

## [0.3.2] - 2026-03-09

### Fixed
- **Headshots never recorded (all zeros)** — The `headshot_kill` handler was dead code. It was in an `elsif` branch at line 2832 that could never execute because the generic `triggered` regex at line 2753 matched first and routed all `triggered` events through `PlayerPlayerAction`. Moved the `headshot_kill` check inside the `triggered` block as the first condition, before generic action handling. Removed the unreachable `elsif` branch.

---

## [0.3.1] - 2026-03-04

### Added
- **Per-half stat breakdown** — Event tables (`Frags`, `Teamkills`, `Suicides`, `Statsme`) now record `half` column (1=1st half, 2=2nd half, 3+=OT rounds). `ktp_match_stats` aggregates per-half rows plus a `half=0` total row per player.
- **Damage aggregation** — `doEvent_KTPMatchEnd` now JOINs `hlstats_Events_Statsme` to aggregate total damage dealt per player per half. Previously the `damage` column existed but was never populated.
- **Score (objective) tracking** — Weaponstats parser accumulates `score` property from `stats_logging.sma` into `%g_ktpScoreAccum` in-memory hash, applied to `ktp_match_stats` at match end.
- **Statsme event queue flush** — `doEvent_KTPMatchEnd` now flushes the `Statsme` event queue before aggregation (was missing — only Frags, Teamkills, Suicides were flushed).
- **`%g_ktpScoreAccum` global** — Three-level hash `{match_id}{player_id}{half_num}` for accumulating objective scores across weaponstats events. Cleared per-match on match end and globally on daemon shutdown.

### Changed
- **`doEvent_KTPMatchEnd` rewritten** — Queries `ktp_matches` for all halves, aggregates stats per-half in a loop, then inserts a `half=0` total row by summing per-half data. Replaces the single flat aggregation query.
- **`doEvent_KTPMatchStart` stores `half_num`** — Integer half number now stored in `$g_ktpMatchContext{$s_addr}{half_num}` for use by event handlers.
- **Event handlers pass `half_num` to `recordEvent`** — `doEvent_Frag`, `doEvent_Suicide`, and `doEvent_Statsme` look up `half_num` from match context and pass it as the last argument to their `recordEvent` calls (Frags, Teamkills, Suicides, Statsme).

### Schema
- Added `half TINYINT NOT NULL DEFAULT 0` to `hlstats_Events_Frags`, `hlstats_Events_Teamkills`, `hlstats_Events_Suicides`, `hlstats_Events_Statsme`
- Added `half TINYINT NOT NULL DEFAULT 0` to `ktp_match_stats` (after `player_id`)
- Replaced `uk_match_player` unique key with `uk_match_player_half (match_id, player_id, half)`
- Updated `ktp_match_leaderboard` and `ktp_recent_matches` views to filter on `half=0` and include `damage`/`score`
- Existing data preserved: all prior rows default to `half=0` (full match total)
- **Migration:** `sql/migrate_002_half_damage_score.sql`

---

## [0.3.0] - 2026-03-03

### Performance
- **Drain-then-process UDP architecture** - Main loop now drains all available packets (up to 500) into a queue before processing any, preventing kernel buffer overflow during burst periods. Per-packet peer address captured via `sockaddr_in()` instead of stale `peerhost/peerport`.
- **Batched frag UPDATEs via in-memory accumulators** - Roles, Weapons, and Maps_Counts UPDATEs replaced with hash increments flushed every 30 seconds, reducing per-frag MySQL round-trips from 4 to 0.
- **Event queue size increased 10 to 100** - Reduces multi-row INSERT frequency, cutting MySQL round-trips further. 30-second timer flush remains as staleness bound.
- **IO::Select created once and reused** - Eliminated per-iteration `IO::Select->new()` allocation.
- **1MB socket receive buffer** - Explicit `SO_RCVBUF` request as backup to system-level sysctl defaults.
- **Chat command regex chain replaced with hash lookup** - 30+ individual regex matches for `hlx_auto` command validation replaced with O(1) hash lookup.
- **`get_fav_weapon()` query reduction** - Reduced from 4 sequential queries to 2 using correlated subqueries.
- **Host group patterns cached at startup** - `loadHostGroups()` loads patterns once from DB into `@g_hostgroups_cache`, refreshed on SIGHUP. Eliminates per-connect DB query.

### Fixed
- **Match stats flush before aggregation** - `doEvent_KTPMatchEnd` now flushes Frags, Teamkills, Suicides event queues and accumulators before running aggregation query. With queue size 100, up to 100 kills could be in-memory when match ends.
- **Action hash access ignored map-specific variant** - `doEvent_TeamAction` and `doEvent_WorldAction` checked for both `$action` and `$map."_$action"` in an OR condition, but always accessed the non-prefixed key. Now determines which key matched and uses it consistently.
- **`$cmd_str` sent as empty RCON command** - Three `dorcon()` calls were outside the `display_events` conditional, sending undefined RCON commands when display was off. Moved inside the guard.
- **`printEvent()` missing argument separator in proxy handler** - Three calls passed a single concatenated string instead of separate `(code, description)` arguments, producing malformed log output.
- **`$g_lan_noplayerinfo` hash/hashref mismatch** - Write used `->{}` (hashref) syntax while reads used `%{}` (hash) syntax, making LAN mode player tracking non-functional.
- **Pre-connect timeout used stale timestamp** - Used `$ev_unixtime` (from last parsed event) instead of `$ev_daemontime` (current clock) for pre-connect cleanup.
- **`$pointvalue` undefined in `calcL4DSkill()`** - Variable was used but never defined. Changed to `$modifier` (the weapon skill modifier). Also added `my` declaration to `$diffweight`.
- **Proxy regex greedy mismatch** - `(.+)` greedily consumed spaces in proxy key matching, potentially swallowing part of the address capture. Changed to `(.+?)`.
- **"STEANBANS" typo** - Fixed to "STEAMBANS" in disconnect handler log string.
- **"KD-Radio" typo** - Fixed to "KD-Ratio" in player stats chat output.
- **Duplicate URL parameter** - `/load` command URL had `mode=status&server_id=%s&mode=load` with redundant first `mode=`. Removed.
- **Commas instead of semicolons** - Three hash assignments in server config defaults used comma operator instead of semicolons.
- **`execNonQuery` silent error dropping** - Failed queries now logged via `printEvent("SQL_ERROR", ...)` instead of silently discarded.
- **Shell injection in `error()` mail handler** - Replaced `system("... | $mailpath ...")` with safe list-form `open` pipe.
- **`$SIG{ALRM}` handler leaked after DNS timeout** - Changed to `local $SIG{ALRM}` for automatic restoration after eval block.
- **`$d_debug` typo** - Fixed to `$g_debug` in drain cap logging.
- **`$g_gloabl_chat` typo** - Fixed to `$g_global_chat`.
- **`nextkillzvic` hash key typo** - Fixed to `nextkillvicz`.
- **`$killer` used instead of `$player`** - Fixed bot check in `doEvent_PlayerPlayerAction`.
- **Stale `$s_addr` in housekeeping map check** - Replaced single-server check with iteration over all servers.
- **Missing `KTP_HALF_END` handler** - Added elsif branch in AMXX wrapper handler for half-end events.

### Removed
- Dead geo parsing block in `hlx_set` handler (parsed variables but never used them)
- Commented-out idle detection code (superseded by active `$ev_daemontime` version)

---

## [0.2.7] - 2026-02-25

### Fixed
- **Headshot flush used wrong table key** - `flushEventTable("hlstats_Events_Frags")` was a no-op because event queue keys use short names (`"Frags"`). Headshot UPDATE ran before the frag was actually flushed to the database, silently losing headshot attribution. Changed to `flushEventTable("Frags")`.
- **Duplicate players in match stats** - `ktp_match_players` had no unique constraint on `(match_id, player_id)`, so `INSERT IGNORE` never prevented duplicates. Players appearing in both halves got two rows, causing double-counted stats in the aggregation query. Added `UNIQUE KEY uk_match_player` to schema and changed to `ON DUPLICATE KEY UPDATE` to update team/name on re-appearance.
- **Match start_time overwritten by duplicate UDP packets** - `doEvent_KTPMatchStart` used `ON DUPLICATE KEY UPDATE start_time = NOW()` which overwrote the original timestamp if a duplicate log line arrived. Changed to no-op (`id = id`) on duplicate.
- **Team kills and suicides not aggregated** - `doEvent_KTPMatchEnd` hardcoded `team_kills = 0` and `suicides = 0` instead of querying `hlstats_Events_Teamkills` and `hlstats_Events_Suicides` tables. Added LEFT JOINs for both tables.

### Schema
- Added `UNIQUE KEY uk_match_player (match_id, player_id)` to `ktp_match_players` table
- **Migration required:** `ALTER TABLE ktp_match_players ADD UNIQUE KEY uk_match_player (match_id, player_id);`

---

## [0.2.6] - 2026-02-19

### Added
- **Headshot kill tracking** - New `headshot_kill` triggered event handler parses log lines from stats_logging.sma's `client_death` forward. Flushes pending frags then UPDATEs the most recent matching frag row to `headshot=1`. Enables per-frag headshot data without double-counting kills.
- **Map tracking restoration on match start** - `doEvent_KTPMatchStart` now sets `$g_servers{$s_addr}->{map}` from the match event's map property. Ensures correct map attribution after daemon restarts where the "Started map" log event was missed.

### Fixed
- **MySQL encoding crash resilience** - `execCached()` in `HLstats.plib` now catches "Incorrect string value" MySQL errors (from non-UTF8 player names) and logs a warning instead of dying. All other query errors still fatal.

---

## [0.2.5] - 2026-02-05

### Added
- **KTP_HALF_END event handler** - Sets accurate `end_time` at actual gameplay end
  - Fires when scoreboard appears, BEFORE map change/warmup
  - Prevents warmup kills from being incorrectly attributed to the previous half
  - Works with KTPMatchHandler v0.10.69+

### Fixed
- **Half end_time accuracy** - Previously set when next half started (after warmup)
  - Now set at actual gameplay end via KTP_HALF_END event
  - Eliminates ~1-2 minutes of warmup kills being counted in H1 stats

---

## [0.2.4] - 2026-02-04

### Fixed
- First half `end_time` now recorded in `ktp_matches` table when second half starts
  - Previously only the final half had `end_time` set (via KTP_MATCH_END)
  - Now each half's `end_time` is set when the next half begins
  - **Note:** This was later improved in v0.2.5 to set end_time at actual gameplay end

---

## [0.2.3] - 2026-02-03

### Added
- Debug logging for match context cleanup in `doEvent_KTPMatchEnd`
  - Logs match_id being cleared when match ends for troubleshooting

---

## [0.2.2] - 2026-01-23

### Added
- Debug logging for KTP_MATCH event tracing (`KTP_DEBUG` messages in journal)
- Traces raw lines containing KTP_MATCH, parsed properties, and function entry

### Changed
- Removed dead code from `HLstats_EventHandlers.plib` (duplicate event handlers)
- Added clarifying comment explaining authoritative handlers are in `hlstats.pl`

### Fixed
- Half detection now supports all formats: "1st", "2nd", OT halves (regex-based matching)

## [0.2.1] - 2026-01-22

### Fixed
- Half number detection now uses regex (`/^2/`) instead of exact string match to handle different half format variations (e.g., "2nd", "2", "2nd_half")

## [0.2.0] - 2026-01-16

### Added
- Track participating players in `ktp_match_players` table on each frag event
- Aggregate player stats to `ktp_match_stats` table on match end
- Auto-populate `ktp_matches` table on match start
- Parse `KTP_MATCH_START`/`KTP_MATCH_END` events from plugin log lines

### Changed
- Use NULL instead of empty string for `match_id` when no match is active
- Enhanced match context tracking per server

## [0.1.0] - 2025-12-17

### Added
- Initial fork from HLStatsX:CE (NomisCZ/hlstatsx-community-edition)
- KTP match context tracking (`%g_ktpMatchContext` hash)
- KTP_MATCH_START event handler
- KTP_MATCH_END event handler
- match_id column support in event recording
- SQL schema for ktp_matches table

### Changed
- Modified event recording to include match_id when context is active

## [0.0.0] - 2025-12-17

### Base
- Original HLStatsX:CE files from https://github.com/NomisCZ/hlstatsx-community-edition
