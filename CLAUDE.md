# KTPHLStatsX - Claude Code Context

> **IPs here are placeholders** — this repo is public. Real addresses resolve in
> the private root context (`KTP Git Projects/CLAUDE.md` § IP Addresses),
> which is deliberately not in any git repository.
>
> **One deliberate exception:** `README.md`'s `logaddress_add <data-server>:27500`
> carries the real address, because it is the endpoint an operator has to type to
> ship logs. It stays an IP rather than a hostname — the directive is UDP and
> HLDS hostname resolution there is not guaranteed, so substituting a name risks
> silently breaking ingest. Note the listener accepts unauthenticated log lines,
> so publishing it is a small log-injection surface; revisit if that changes.

**REQUIRED: Before modifying or deploying this service, invoke the `service-dev` skill** (`.claude/skills/service-dev/SKILL.md`). It carries the fork-discipline boundary, the match-context staleness landmine, and the deploy/verify checklist; do not edit `hlstats.pl` without it loaded.

🔴 **A design that ships as a document is NOT done** — every proposal in a docs-only PR becomes a
tracked board item in the same act (operator ruling 2026-09-14). See `DESIGN_DOCS_ARE_NOT_DONE.md`.

## Launch-time setup: the commit-sweep guard

Once per clone, before the first commit (linked worktrees share the setting):

```bash
git config core.hooksPath .githooks
```

The main checkout is shared by concurrent sessions, so its index is shared too: a bare `git commit` takes
whatever anyone else has staged, and `git commit -a` takes every modified tracked file. `.githooks/pre-commit`
refuses both in the main checkout whenever anything is staged. Commit by path instead:
`git commit -m "..." -- <paths>` builds a private index from just those paths (a new file still needs
`git add <path>` first). Linked worktrees have their own index and skip the check, so isolated work pays nothing.
Finishing a conflicted merge, revert or cherry-pick legitimately commits the index:
`KTP_COMMIT_SWEEP=1 git commit ...`. A hook already in `.git/hooks/pre-commit` still runs; the guard chains to it.
Test: `sh .githooks/test-pre-commit.sh`.

## Overview
Modified HLStatsX:CE Perl daemon with KTP Match Handler integration. Separates warmup/practice stats from official match stats by tagging events with match IDs.

## Branches

🔑 **`main` is the branch. Open PRs against it and leave the base alone.** It is the
repo default, `origin/HEAD` resolves to it, and merged PRs are based on it.

⛔ **`preprod` is RETIRED** (branch deleted 2026-10-05; tip preserved as the tag
`archive/preprod-20261005` at `5851f65`). Older instructions to branch from or open PRs
against it are void — it can no longer be a base. Its CI references were removed in the
same change, and the Lane B component refs that used to ride KTPAMXX's `preprod` now ride `main`.

⚠️ **AND NEITHER OBVIOUS CHECK SETTLES IT — BOTH ANSWER WITHOUT AN ERROR.** *(Measured 2026-11-06.)*
**A plain `git fetch origin` EXITS 0 and leaves an already-present `refs/remotes/origin/preprod` in
place**, so `origin/preprod` goes on resolving and `git log origin/preprod` answers — which reads
exactly like a live branch. Only `git fetch --prune` drops it. ⛔ **The loud form is not the one
anyone runs:** `git fetch origin preprod` fails `fatal: couldn't find remote ref preprod` (exit 128).
➡️ **Ask the remote:** `git ls-remote --exit-code --heads origin preprod` exits **2** with no output,
against a `main` control that resolves and a nonsense-branch control that also exits 2.
⚠️ **The stale instruction also survives in a SECOND place — this file.** A checkout sitting on a
deleted feature branch hands you the pre-retirement § Branches verbatim, with nothing reporting it.
➡️ **Read this guidance from `origin/main`, never from the tree you are standing in.**

## Deployment
Deployed to `/opt/hlstatsx/` on the data server (<DATA_SERVER_IP>).

There is no compile step and no artifact — whatever Perl you copy is the build,
so the branch you have checked out *is* the deploy. Compare builds by normalised
diff or by md5 of the git blob, never by byte size: a working tree's line endings
follow that checkout's git config, while git stores the blob LF like the deployed
copy, so a change that only adds lines can leave a CRLF checkout measurably smaller.

### Verifying which build is live

⚠️ **The startup banner does NOT tell you.** `HLstatsX:CE <version> starting…`
reads `hlstats_Options.version` from the database — the **upstream** number
(`1.7.0`), not this fork's `VERSION` (0.3.x). It does not change when you deploy.
**Identify a build by the md5 of each of `hlstats.pl`, `HLstats.plib` and
`HLstats_EventHandlers.plib` in `/opt/hlstatsx/scripts/`**, never by the banner. The daemon
loads all three and each carries KTP code, so one matching md5 does not identify the build.

Take the path from the unit (`systemctl show hlstatsx -p ExecStart`), not from memory, and compare
each md5 with `git show origin/<branch>:scripts/<file> | md5sum`. Git stores the blob with LF, like
the deployed copy, so that comparison is exact. ⚠️ **`VERSION` and the changelog do not track
behaviour** — builds that behave differently have shipped under one `VERSION` — so the md5 is the
only identity.

**Verifying a restart:**
- `systemctl restart` exiting 0 is not a health check. If the session drops right after, reconnect
  and check again before calling it done.
- Judge by database writes — `Flushing player updates to database is complete` in the journal — not
  by frag or event counts. Off-peak the fleet can be empty, and an event-count check then reads as a
  failed deploy.
- A clean `journalctl -u hlstatsx -p err` only means something if the unfiltered journal for the same
  window has lines.
- `hlstats_Servers.players` is not a live player count.

⚠️ **Asking whether one HANDLER is in the deployed build by hashing the sub: an ABSENT sub hashes as
the digest of EMPTY INPUT, not as an error.** Extracting a named sub out of `git show <ref>:scripts/hlstats.pl`
and piping it to `md5sum` yields `d41d8cd98f00b204e9800998ecf8427e` when the sub is not there, which is a
perfectly good-looking hash and reads as *"present and different"*. ➡️ **Carry a positive control in the same
probe — a sibling handler you know exists at that commit — and recognise the empty digest.** That is how
`doEvent_KTPAimVis` was correctly read as absent from the deployed commit rather than as changed.

**Proving a new handler works:** compare first appearances, not counts.
`GROUP BY <key> HAVING MIN(event_time) >= <swap time>` finds values that never existed before the
deploy. Comparing a post-deploy window against a cumulative pre-deploy total fails on success, because
the window only sees what was played in it.

Two startup lines are worth reading after a restart, because both report a
condition nothing else surfaces:

```
UDP: Socket receive buffer: <N>KB
UDP: WARNING: asked for <N>KB ... but the kernel granted <M>KB
```

🔑 **A ceiling is not a request.** `net.core.rmem_max` caps what a process *may*
ask for and grants nothing on its own. Raising it to 25MB on 2026-08-12 changed
nothing measurable, because `$want_rcvbuf` stayed at 1MB and the socket kept
getting 2MB — the raised ceiling looked like a fix for two days. The request now
matches the ceiling (`51200KB` reported, no warning). If that warning line ever
appears, `rmem_max` is the lever; if it does not, the request is.

🔑 **Drops on this socket with a full-size buffer mean the reader stalled, not that the buffer is
small.** Read drops per socket from `/proc/net/udp`, not the system `RcvbufErrors` total, which
includes the HLTV ports. If port 27500 shows drops while the socket reports `rb` at about 52 MB (the
kernel doubles the granted 25 MB), raising `rmem_max` does nothing. The single-threaded daemon stopped
reading, and the usual cause is a long read on a MyISAM `hlstats_Events_*` table: it holds a table read
lock, the daemon's next write waits behind it, and no datagrams are read until it returns (see
§ *NEVER RUN A CORRELATED SUBQUERY* below). Find the lock in the slow log: the daemon's `UPDATE` shows a
`Lock_time` that ends in the same second as a long report or ad-hoc query. A full report regeneration
runs those queries back to back, so do not start one on a match evening.

⚠️ **A restart drops UDP for the whole fleet** — this one daemon tags every
instance's events. Check for a live match before restarting: an open
`ktp_matches` row with a NULL `end_time` that started in the last few hours, or
recent `hlstats_Events_Frags`. Rows left open by a lost end before the expiry
closed them never close on their own, so an unwindowed check reports them as live.
Players merely connected are fine; a match in progress is not.

## Service Management
```bash
sudo systemctl status hlstatsx
sudo systemctl restart hlstatsx
sudo journalctl -u hlstatsx -f
```

## Database

### 🔴 NEVER RUN A CORRELATED SUBQUERY OR A LONG SCAN AGAINST `hlstats_Events_*` IN PRODUCTION

**`hlstats_Events_Frags` and its siblings are MyISAM, so reads take TABLE-LEVEL locks.** A read that takes minutes blocks the daemon's own `UPDATE` for exactly that long, and **the daemon does not error — it queues.** Nothing alerts.

🔻 **Measured 2026-09-09, and it is why this section exists.** A read-only census written as ~36 correlated subqueries per match held a lock until the daemon's `UPDATE hlstats_Events_Frags` had been sitting in `Waiting for table level lock` for **614 s**. Blast radius, from the journal: a trough of **892** lines in the 17:50 bucket, a catch-up burst of **8,335** in 18:00, and **133 `KTP_NO_ROW_MATCHED`** (*“likely a dropped UDP frag line”*) against a **72–77** baseline in comparable live buckets.
⚠️ **THE LOSS DURING THE STALL IS UNKNOWABLE, AND THAT IS THE REAL LESSON.** `RcvbufErrors` was read *after* the fact (2,356, unchanged across seven minutes and 1.2 M datagrams, so nothing is ongoing) — **but with no prior snapshot the delta cannot be recovered.** ➡️ **Snapshot `RcvbufErrors` BEFORE any heavy read**, or a stall's cost is permanently unmeasurable.

✅ **The same census rewritten as index-driven grouped scans with literal `IN` lists ran in 20 s.** The query shape was the whole problem — not the volume, and not the fact that it was a read.

⛔ **A paramiko channel timeout does NOT stop the query.** The client gave up; the server thread kept running and kept the lock. **Recovery requires `KILL <id>` on the server** — confirm with `SHOW PROCESSLIST` that the daemon's next statement drops to a low `Time`, because disconnecting looks identical to fixing it from the client side.

➡️ **Before any ad-hoc read of these tables:** aggregate with `GROUP BY` over an indexed column, pass ids as a literal `IN` list rather than a correlated lookup, and check `information_schema.processlist` for `%lock%` waits afterward. **A read-only query is not a safe query here.**

### 🔑 Migrations land before the daemon, never after

Schema ahead of code is inert — a column nothing writes yet costs nothing. Code
ahead of schema loses data, and loses it quietly: the daemon builds its INSERTs
as strings, so a write to a table or column that does not exist fails inside
MySQL and the event is simply gone. A deployed daemon once carried write paths
for several `ktp_*` tables whose migrations had not been applied; only
`ktp_flag_captures` lost anything, because it was the only one whose triggering
events were firing. The rest were latent, not absent — which is the trap, since
nothing distinguishes them until the events start. That silence is why
`execNonQuery` returns DBI's affected-row count and the KTP write paths report
`KTP_NO_ROW_MATCHED`: a write that matched nothing is otherwise
indistinguishable from one that worked.

At startup the daemon reads `information_schema.COLUMNS` once and raises one
`KTP_SCHEMA_MISSING` alarm per column it writes that the database lacks (one per
missing table). It still starts, so read the journal after a restart. The list
lives in `ktpWrittenSchemaColumns`. `KTP_SCHEMA_UNCHECKED` means that read failed or saw none of the
tables, so nothing was compared; it is not a pass. `scripts/selftest-schema-columns.pl` fails
when a new INSERT or UPDATE names a column the list does not.

The ordering extends past this repo: seed `hlstats_Actions` and reload the daemon
*before* shipping the KTPAMXX plugin that emits those actions, never after.

The stats-capture schema follows the same rule. The daemon checks the schema each server announces,
capability by capability, so deploy the daemon that accepts a new `KSC_SCHEMA_CONTRACT` **before** any
server gets the plugin that announces it. Otherwise that server's newer streams stop while kills and
damage keep flowing, which looks partly healthy. A newer daemon keeps accepting older plugins, so the
daemon-first order is always safe.

⚠️ **`hlstats_Events_Frags` and `hlstats_Events_PlayerActions` are MyISAM**, so
`ADD COLUMN` is a full table rebuild under a write lock — never MySQL 8's instant
add — and Frags is the biggest table in the schema. The migration files here are
written one guarded `ALTER` per column for idempotency, which means running one
verbatim rebuilds the table once per column. **Combine every column and index
change for the same table into a single `ALTER` when you apply it**, and apply it
in an idle window — the same live-match check a restart calls for.

⚠️ **`information_schema.TABLES.UPDATE_TIME` cannot tell you a table is idle.** MySQL 8 caches it
for `information_schema_stats_expiry` seconds, which is 86400 on the data server (measured
2026-11-14), so it can show a table untouched for hours while it takes frags every minute. To see
whether a table is being written, read `MAX(id)` twice, 20 s apart. An unfiltered `COUNT(*)` on a
MyISAM table is free, because MyISAM stores the row count. A `COUNT(*)` over a time window has to
scan rows, and on the big event tables the 10 s `max_execution_time` guard kills it.

⚠️ **CI reads migration files from the branch's tree, never from the database.**
The corpus-regression gate runs the `sql/` file out of the checkout, so a
migration applied to production but merged only to a side branch keeps `main`'s CI
red. Applying it to the database again fixes nothing — merge the file.

### Reloading vs restarting

`SIGHUP` (`systemctl kill -s HUP hlstatsx`) flushes and re-reads the database
config, which clears `%g_games` and therefore reloads each game's
`hlstats_Actions` cache. **Seeding actions needs only a HUP.** It does *not*
re-read `hlstats.pl` — Perl compiles the script once at startup, so a code or
`$want_rcvbuf` change needs a real restart, and so does anything that has to
re-bind the socket.

Prefer the HUP whenever it is sufficient. A restart drops in-flight UDP: log
delivery is fire-and-forget with no queue and no retry. Lines that arrive while
the daemon is down are gone. After it comes back, the first line from each
server rebuilds that server's match context from its single open `ktp_matches`
row, but only if that row is on the server's current map and started less than
30 minutes ago (`$KTP_CONTEXT_MAX_IDLE`). A half older than that keeps a NULL
`match_id` for the rest of its receipt-time rows, as before. The rebuild logs
`Match context rebuilt from ktp_matches` or `Declined to rebuild match context:
<why>`. A rebuilt context is provisional: unless a line names the match within
11 minutes (`$KTP_REBUILT_CONTEXT_DEADLINE`, longer than two back-to-back tech
pauses), it expires like any other. An open row found after a restart that
followed the "no match live" rule is usually a half whose end was lost, so it
should not keep tagging warmup or pub play for half an hour.

A match context also ends on its own now. When 30 minutes pass with no line that
names the match (`(matchid "<id>")`, which a live half sends every few seconds),
the housekeeping pass drops it and raises a `KTP_CONTEXT_EXPIRED` alarm. That
means the server's `KTP_MATCH_END` or `KTP_HALF_END` never arrived. The expiry
also closes that half's open `ktp_matches` row at the last line that named the
match, with `end_status = 'expired'`, and writes the match's in-memory scores,
so an abandoned half stops reading as live. If a line names that match again,
the expiry was wrong: the daemon reopens the half, restores the context and
raises a second `KTP_CONTEXT_EXPIRED` saying so. Every 5
minutes the daemon also looks for matches from the last day with no
`ktp_match_stats` totals row and an hour of quiet, raises one
`KTP_MATCH_UNAGGREGATED` alarm per match, and counts them as
`unaggregated_matches=` on the `KTP_HEALTH` line. It reports a match whose end
was lost (`end_status` NULL or `expired`), or whose end arrived with players
rostered but no totals landed; an ended match with no enemy frag has nothing to
aggregate and is not reported. The first scan after a start sums up what was
already missing in one alarm instead of re-raising each match. It never
aggregates them, because with the end lost nobody knows which halves finished.
`KTP_HEALTH` is checked every 5 minutes and printed only when a counter changed.

A game server that restarts inside a half numbers its damage, shots and shot misses
from 1 again, and each stream's dedup key then discards every new row at or below
that stream's old high-water mark. The daemon cannot keep those rows, but it raises
`KTP_SEQUENCE_RESTART` once per stream, naming the stream, match and half, and
counts them as `damage_seq_restarts=`, `shot_seq_restarts=` and
`shot_miss_seq_restarts=` on `KTP_HEALTH`.

### Reading the data

`half`, `match_id` and the timestamps each return a plausible wrong answer rather
than an error — the semantics are in `README.md` § Database Schema, and a query
that has not accounted for them is the usual explanation for a match that looks
empty.

⚠️ **`$g_sql_error_count` is cumulative and resets only at daemon start.** Alert
on a delta against a stored prior reading; alerting on the raw value fires
forever once anything has ever failed. It is also incremented in `HLstats.plib`,
not `hlstats.pl`, so a sweep scoped to `*.pl` reports it as never incremented.

- **Database:** `hlstatsx`
- **User:** `hlstatsx`
- **Password:** never in this repo (it is PUBLIC). The value that used to sit here
  was rotated 2026-05-31 precisely because it had been published; the live one is
  in the private root context, `N:\Nein_\KTP Git Projects\CLAUDE.md` § MySQL.

### Common Queries
```bash
# Add a game server
mysql -u root -p -e "INSERT INTO hlstatsx.hlstats_Servers (address, port, name, game, publicaddress, rcon_password) VALUES ('IP', PORT, 'Name', 'dod', 'IP:PORT', 'RCON');"

# List servers
mysql -u root -p -e "SELECT serverId, name, game, address, port FROM hlstatsx.hlstats_Servers;"

# Unhide DOD game
mysql -u root -p -e "UPDATE hlstatsx.hlstats_Games SET hidden = '0' WHERE code = 'dod';"
```

## Game Server Config
Add to `dodserver.cfg`:
```cfg
log on
sv_logbans 1
sv_logecho 1
sv_logfile 1
logaddress_add <DATA_SERVER_IP>:27500
```

## How It Works
1. Game server sends logs to HLStatsX daemon (UDP 27500)
2. Daemon parses log events and stores in MySQL
3. `KTP_MATCH_START` / `KTP_MATCH_END` events tag stats with match_id
4. Warmup stats have `match_id = NULL`, competitive stats have match ID

## Debug Logging (v0.2.2+)
KTP_MATCH event tracing is enabled in the daemon. View with:
```bash
sudo journalctl -u hlstatsx -f | grep KTP_DEBUG
```

Debug points:
- `KTP_DEBUG RAW LINE RECEIVED` - All lines containing KTP_MATCH
- The `parsed` lines below print for both log shapes, plugin-prefixed and bare. Before 2026-12 only the bare shape printed them.
- `KTP_DEBUG KTP_MATCH_START parsed` - Parsed match start properties
- `KTP_DEBUG KTP_MATCH_END parsed` - Parsed match end properties
- `KTP_DEBUG doEvent_KTPMatchStart CALLED` - Function entry with args
- `KTP_DEBUG doEvent_KTPMatchStart: half_num=` - Parsed half number and server_id
- `KTP_DEBUG KTP_ROUND_FREEZE: match=` - Round went to freeze; receipt-time match_id tagging paused (0.3.3+). Flag-state and damage rows whose producer context validates keep their match regardless
- `KTP_DEBUG KTP_ROUND_LIVE: match=` - Round went live; match_id tagging resumed (0.3.3+)
- `KTP_DEBUG doEvent_KTPHalfEnd: Clearing match context for inter-half gap` (0.3.3+)

## File Locations
- **Daemon:** `/opt/hlstatsx/scripts/hlstats.pl` (authoritative KTP handlers)
- **Handlers:** `/opt/hlstatsx/scripts/HLstats_EventHandlers.plib` (base handlers **plus KTP delta**: `ktpTrackMatchPlayer` calls in `doEvent_Frag`, per-half lookups — do not overwrite from upstream)
- **Config:** `/opt/hlstatsx/scripts/hlstats.conf`

## SSH Access

For data server management, use Python/Paramiko:

**Server Credentials:**
| Server | Host | User | Password |
|--------|------|------|----------|
| Data Server | <DATA_SERVER_IP> | root | (SSH key auth) |

See `N:\Nein_\KTP Git Projects\CLAUDE.md` for paramiko SSH documentation.
See `N:\Nein_\KTP Git Projects\KTPAmxxCurl\scripts\check_hlstatsx.py` for a working example (local-only: `scripts/` is gitignored in that repo, so it is not in a clone).

## Related
- KTPMatchHandler generates `KTP_MATCH_START` / `KTP_MATCH_END` events
- DODX module calls `dodx_set_match_id()` to log match context

# Data traps — measured, keep them

*Relocated from session memory 2026-08-26 so they load with this repo rather than only in one
assistant's recall. Each was measured; the date it was measured is stated inline.*

## One `hlstatsx` database, TWO clocks — a `DATETIME`-to-`DATETIME` join across writers returns a THIN population, not an error

*(Hit and caught 2026-10-06 while building a cross-stream comparison.)*

🔴 **Writers of this database do not agree on what a `DATETIME` means, and a join that compares two of
them returns rows.** The Perl daemon stamps `NOW()`, which is the **session zone** — MySQL runs
`time_zone = SYSTEM` on an `America/New_York` box (see § *Three things that have to hold before a
restricted weapon's zero means the restriction works*, which carries the same fact for
`hlstats_Events_*.eventTime`). The KTPAntiCheat API stamps `DateTime.UtcNow`, so **`ktp_ac_sessions`
and the bundle manifest are UTC** in the same tables' neighbourhood.

⛔ **The dangerous part is the failure mode, not the offset.** A wrong-zone comparison does not error
and does not return zero — it returns a small, plausible FRACTION of the sessions and rows the right
one does. **A zero gets investigated; a thin result gets believed and reported.** That is the whole
reason this is written down.

⚠️ **And the offset is NOT a constant four hours.** It is the box's current UTC offset — four hours on
EDT, five on EST — so a window that spans a DST boundary is wrong by a different amount at each end,
and a figure that reproduced in summer can stop reproducing in winter.

➡️ **Compare epoch seconds only, never rendered times.** The daemon-side streams carry an
`event_epoch` for exactly this (`ktp_shot_events`, `hlstats_Events_Frags`); convert the other side
explicitly rather than letting two `DATETIME` literals meet. ✅ **The control that discriminates:
run the comparison both ways and keep the one that returns MORE** — a zone error can only shrink the
matched population, never grow it.

📌 The KTPAntiCheat repo already carries this on its own side (`sql/analysis/` headers, and
`KTPAntiCheat.Api/Endpoints/MatchEndpoints.cs` names a *"4h intra-row mismatch"*). It is repeated here
because someone querying from the stats side never opens that repo.

⚠️ **A game host whose clock runs AHEAD of the data server loses the last rows of each half.**
`ktpResolveProducerEventContext` looks up the interval holding an event's host-clock `event_epoch`
(whole seconds). `ktpBoundaryTimeSql` stamps a half's start and end from the producer epoch, but if
that epoch is ahead of the daemon's own clock it uses `NOW()` instead. A host one second fast
therefore gets an `end_time` one second earlier than its final events, which then match no interval
and drop with `found 0 event-time match intervals`. That leaves only a rate-limited `KTP_*_DROP`
journal line and raises no alarm. An open interval refuses ahead-skew loudly, but a closed one does
not. A host clock that runs BEHIND is safe, because its boundaries come from the same clock as its
events. The operator ruled on 2026-11-09 that this needs no alarm, so revisit it only if a missing
terminal row turns up. `KTPInfrastructure`'s `ktp-timezone-drift.py` will not catch it: its
tolerance is whole seconds over SSH.

## `ktp_shot_events.weapon_id` IS A PLUGIN ENUM, NOT A FOREIGN KEY INTO `hlstats_Weapons` — and the join SUCCEEDS

*(Hit and caught 2026-10-06 while answering whether a restricted weapon was being fired.)*

🔴 **`weapon_id` is the producer's `DODW_*` ordinal, taken verbatim from the `dod_client_weapon_fire`
forward.** Migration 027 says why there is no `FOREIGN KEY` — the HLStatsX base tables are MyISAM —
so nothing in the schema stops a reader treating it as `hlstats_Weapons.weaponId`.

⛔ **The two id spaces OVERLAP, so that join returns rows and answers about the wrong weapon.** It is a
reused-identifier false match, not an error. Concretely: the weapon that prompted this is **31** in the
plugin enum (`DODW_PIAT`, counting from `DODW_AMERKNIFE = 1` in `plugins/include/dodconst.inc` on
KTPAMXX `main`) and a three-digit id in `hlstats_Weapons` — whose LOW ids belong to a different game
entirely. **A plausible row set is far more dangerous than a failed join.**

➡️ **Map through the weapon CODE, never the numeric id** — `hlstats_Weapons` is keyed on `(game, code)`
and `dod` is the only game that matters here. ✅ **The control that proves a mapping:** validate it
against the OBSERVED distribution rather than against the schema — if the top few weapons read like a
competitive DoD match, the mapping is right; if a knife or a mortar tops the list, it is not.

⚠️ `hlstats_Weapons.kills` is not a usable cross-check for this (see the restricted-weapon section
below: the dictionary counter is daemon-maintained and promoted rows were inserted underneath it).

## `tgt_dead = 1` is a hit on a player who was ALREADY dead, not a kill — count it apart from live hits

dodx stamps `tgt_dead` from the target's `deadflag` at trace time (KTPAMXX `modules/dod/dodx/moduleconfig.cpp`),
so a `1` row is a bullet landing on a dying or dead body: no damage follows, and it is a large share of all
rows that carry a target. Any hit, accuracy or registration figure built on `tgt_dead IS NOT NULL` or
`tgt_player_id IS NOT NULL` alone is inflated; use migration 036's clean-hit filter (`tgt_dead = 0`,
`tgt_team <> shooter_team`, `(trace_flags & 15) = 0`) and keep dead-target rows in their own column, as
`ktp_hitreg_quality.dead_target_hits` does. `tgt_dead IS NOT NULL` is still the right *presence* key for the
target group. *(Audited 2026-11-18: the hitreg monitor, the Lane B assertions and the root-queue rewind check
already filter; migration 031's verify comment does not.)*

## `ktp_flag_captures` holds TWO populations — and no reader filters on `provenance`
*(2026-10-04, after `scripts/backfill-flag-captures-inferred.py` wrote 225,019 rows.)*
`provenance = 'recorded'` rows are the daemon's (from 2026-08-15 16:25:31). `'inferred'` rows were
rebuilt from `hlstats_Events_PlayerActions` for 2026-01-16 → 2026-08-15: **half and team are derived
after the fact, `flag_name` is always NULL, and `event_time` is the log clock** (recorded rows use the
daemon's `NOW()`). A sweep of every reader on `main` (KTPInfrastructure analytics SQL, report and
export scripts, MMR, keep-the-prac) found **none that filters `provenance`**:
- the analytics coverage check (`player_*_fact.sql` `producer_coverage`) now sees captures for S9
  matches, so an S9 report built later shows capture credits **from inferred rows as if measured**;
- anything that groups or values captures by `flag_name` (`capture_event_fact.sql`,
  `objective_timeline_fact.sql`, the `points_for_cap` join in `ktp-stats-export.py` /
  `scoreboard_reconcile.py`, which falls back to 1 point) gets **nothing usable** from an inferred row.

➡️ Before building S9 reports, or any reader that treats half/team/flag as measured, filter
`provenance = 'recorded'` or handle `flag_name IS NULL` explicitly. Rollback of the backfill alone is
`DELETE FROM ktp_flag_captures WHERE provenance = 'inferred'` — no recorded row carries that value.

## The daemon's journal is mostly its OWN stdout — grep it for systemd transitions with `-t systemd`

`journalctl -u hlstatsx | grep -c 'Started|Stopping'` once returned 2,936 hits and read as "lots of restarts". Nearly all
were the daemon's own output (`E019: Started map "dod_harrington"`): it counted map changes. Unit transitions
come from systemd, so filter on it: `journalctl -u hlstatsx -t systemd`. *(measured 2026-09-21)*

## An md5 guard proves a row is UNCHANGED, never that it is UNIQUE — assert the count before the write

Measured 2026-09-18 on a staged operator apply. The guard hashed the row it meant to edit, confirmed the
hash, and then ran an `UPDATE` whose `WHERE` was not unique. **It matched twenty-four rows.** The write
would have rewritten twenty-four identities and returned a row count that looked entirely plausible, because
a plausible row count is the only thing an md5 guard leaves you to judge by.

⚠️ **The two properties are unrelated and the guard only ever tests the first.** An md5 answers *has this
content moved since I read it*. It says nothing about *how many rows this predicate reaches*, and an apply
that passes its hash check feels pre-checked precisely when it is not.

➡️ **Before any guarded `UPDATE` or `DELETE`, run `SELECT count(*)` against the predicate the write will
use — the same predicate, not a narrower one — and require exactly one.** Put it in the same transaction as
the write, so a concurrent insert cannot open a gap between the assertion and the statement.

⛔ **Do not describe an apply as safe to run verbatim on the strength of a hash.** That sentence is what
makes the foot-gun look inspected, and it is the reason this one reached a staged file. Say what the guard
proves and what it does not.

🔑 The same shape reaches any hash-guarded edit, not just SQL: a file whose md5 matches is the file you
read, but it is not evidence that only one copy of it exists.

## The `--timestamp` daemon flag was RULED DROPPED, not deferred — and the magnitude nobody had measured is ONE SECOND

Measured 2026-09-09 over **74,655 rows** (2026-08-24 → 09-09). `hlstats_Events_Frags` already carries **both clocks on the same row** — `eventTime` (daemon receipt) and `event_epoch` (the game server’s own clock) — so their difference *is* the quantity the flag would remove. It is about one second.

⛔ **Why DROP rather than defer again:** the frag-context join the flag would improve was **already fixed** by the 2026-09-06 ±1 s widening. Against ~50 ms of residual benefit, the flag makes `eventTime` **host-supplied** — a drifted game host would write its own clock error straight into the data.

⚠️ **And it changes `eventTime` RETROACTIVELY for EVERY event type, not just frags** — a silent change to the meaning of a column every stats consumer already reads, including the S9 reconstruction and any KTPR window.

✅ **Two audits ran first and both were clean.** Timezone uniformity: all 24 instances across 5 hosts, plus the daemon and MySQL, are `America/New_York`, EDT −0400, NTP active. 🔑 **The load-bearing probe was NOT `timedatectl`** — it was each instance’s *last log-line stamp*, which is what actually reaches the data. Consumers: 28 enumerated; the daemon’s internal split is clean (`$ev_daemontime` housekeeping never moves, `$ev_unixtime` data columns do).

⚠️ **The timezone dependency does NOT die with this ruling** — it carries its own operator item.

## "hlstatsx ran six migrations behind its own daemon and silently dropped every flag capture fleet-wide; schema ahead of code is harmless, code ahead of schema is data loss"

**2026-08-15: hlstatsx had been deployed six migrations ahead of its schema and was losing every DoD flag
capture, fleet-wide, for ~19 hours.** `hlstats.pl:4407` ran `INSERT INTO ktp_flag_captures` against a table
that did not exist. 301 of 302 SQL errors were that one shape. The daemon is a UDP listener with no replay,
so those captures are unrecoverable — and flag captures are a distinct number from frags that crowns a
different club in several matches.

Production sat at migrations 002/003/004 while the running daemon expected 005–011.

**Why the asymmetry matters:** the AC API refuses to start on a pending migration (`SchemaSelfCheck`), so
code-ahead-of-schema fails *loudly* there. hlstatsx has no such gate — it just logs and drops. **Extra
tables are invisible to a running binary; missing tables are silent data loss.** Apply schema first,
always.

**How to apply:**
- Before trusting any hlstatsx feature, check applied-vs-expected migrations — the repo is `KTPHLStatsX`,
  and it builds from **`main`** (see § Branches — `preprod` is retired; it is 0 ahead of `main`).
- ⛔ **`CREATE TABLE IF NOT EXISTS` makes a "fix by re-running the migration" a silent no-op** over a
  hand-made table with the wrong schema. Drop or `ALTER` to converge, then verify columns *and* indexes
  against the migration file.
- The base tables are **MyISAM**, so `ADD COLUMN` is a full table rebuild under a write lock, never MySQL
  8's instant add. `hlstats_Events_Frags` is ~1.29M rows / ~209MB. Batch all columns into **one** ALTER
  (the migrations issue them separately — nine rebuilds instead of one) and run it against an idle fleet.
- **The next `ALTER` of `hlstats_Events_Frags` also adds `frag_rebuilt TINYINT(1) NOT NULL DEFAULT 0`** (ruled, not built), set by `ktpRecoverLostFrag`.
- `eventTime` is **not indexed**; `match_id` and `id` are. Window by `id` or a date-bounded query times out.
- `EMPTY` is reserved in MySQL 8 — `AS empty` fails with a 1064 that looks like a broken predicate.

Related: `cumulative-counter-under-windowed-headline`, `hlstatsx-udp-rcvbuf-too-small`,
`abandoned-pending-empty-matchid-hlstats-corruption`

## "hlstats_Events_PlayerActions has no `half` column; WHERE pa.half=N errors to stderr and returns empty, reading as \"this match has no captures\""

`hlstats_Events_PlayerActions` has **no `half` column**. A query with `WHERE pa.half = 1` fails with
MySQL **1054 `Unknown column`** on **stderr** and returns an empty set — which reads exactly like
*"this match recorded no captures"*.

⚠️ **Half attribution is not exclusive to `hlstats_Events_Frags`** — measured against the live schema
2026-08-27. `hlstats_Events_PlayerActions` carries **`producer_half`** (`tinyint unsigned`, nullable),
written only for rows ingested since the schema-22 producer telemetry landed; older rows are NULL. So
it is a real column but not yet a usable half key — re-derive its coverage
(`SELECT producer_half, COUNT(*) FROM hlstats_Events_PlayerActions GROUP BY producer_half`) before
relying on it, and join to `hlstats_Events_Frags` on `match_id` for anything historical.

**Why:** same shape as `wrong-game-event-name-reads-as-no-emission` and the `hlstats_Events_Deaths`
trap (that table does not exist at all; frags ARE the death record). A nonexistent column and a
genuinely empty result are indistinguishable at the call site unless stderr is read.

**How to apply:** carry a positive control on every hlstatsx query — reproduce a known-good figure
before believing a new one. Known-good: `hlstats_Servers` returns a matching row for a real serverId
while a bogus serverId returns 0 rows — its total row count is NOT a stable control (it is instances
plus non-instance rows that accrete over time; see § Two `hlstats_Servers` rows are not instances, and
re-derive rather than quoting a number from this file). Also known-good: match `1773018654-ATL4` has
234 frags in h1 / 250 in h2. Never suppress stderr on a mysql call.

Related: hlstatsx stores timestamps in **America/New_York**, not UTC (`timedatectl` on the data
server reports EDT; MySQL `time_zone = SYSTEM`) — so anything loaded must carry ET, and an apparent
skew is your own session's `time_zone`, per `ac-timestamps-are-et-not-utc`.

## Dropped log packets produce rows that look like a real finding — hlstatsx role/map data before 2026-08-14 is forensically unusable

Investigating how a restricted German MG was fired, the smoking gun looked perfect: five `mg42` frags
whose `killerRole` read **`#class_allied_sniper`** — an *Allied* class credited with an *Axis* weapon.
That reads as a class-limit bypass.

**It was packet loss.** On that server that day `hlstats_Events_ChangeRole` has **0** rows while
`hlstats_Events_Frags` logged **1,134**, and **653 of those 1,134** carry a corrupted `map` field.
Cause is `hlstatsx-udp-rcvbuf-too-small` — postmortem in `KTP Git Projects/ENGINE_BUG_POSTMORTEMS.md`
at the private project root, **not in this repo**, so a clone will not have it. A 1 MB UDP receive buffer
that silently dropped log lines under any daemon stall. **Fixed 2026-08-14.**

🔑 **So any forensic conclusion drawn from `killerRole` / `ChangeRole` before 2026-08-14 is unsafe** —
the stale value simply persists on the row, and a *wrong* value is indistinguishable from a *missing*
one. The corruption is partial, so most rows look fine.

**Why this generalises:** a dropped write does not leave a gap you can see. It leaves whatever was
there before, which reads as data. That is worse than a null, because a null prompts a question and a
stale value answers one — wrongly.

**How to apply:** before treating an anomalous row as a finding, check whether the *pipeline* was
healthy in that window. Cheap tests: does a sibling table have rows for the same server/day? Is a
field that should always be well-formed (a map name, an enum) well-formed across that window? Compare
against a day you know was healthy.

⚠️ Two independent signals agreed here and both were symptoms, not evidence — the role mismatch and
the absent `Statsme` row for the same burst. **Corroboration between two outputs of the same broken
pipe is not corroboration.** Related: `a-killed-probe-reads-as-a-clean-zero`,
`durable-record-outranks-banner-and-log`.


## A death-rate query that skips `hlstats_Events_Teamkills` returns a uniformly-low number that reads as a baseline difference, not a bug

*(Moved 2026-08-30 from the KTP board's `TODO.md`, which was a second, drifting copy of schema
knowledge that belongs here instead.)*

**A player's true death count is `hlstats_Events_Frags` (killed by an opponent) UNION
`hlstats_Events_Teamkills` (killed by a teammate), both keyed on `victimId`.** Querying deaths from
`hlstats_Events_Frags` alone omits every teamkill death. Verified against production 2026-08-30:
`hlstats_Events_Teamkills` is roughly **2%** the size of `hlstats_Events_Frags`, so the omission
skews every derived death rate (and therefore K/D) low by roughly that same margin, **uniformly
across players** — because every player takes teamkill deaths at roughly the same background rate.

**Why it is dangerous:** a uniform skew does not fail a sanity check. It looks like a plausible
baseline difference between two datasets rather than a missing UNION, so it survives review that
only checks for outliers.

**How to apply:** any query computing deaths, K/D, or a per-player death rate must union both
tables on `victimId`. A K/D or death-rate figure computed against `hlstats_Events_Frags` alone is
wrong, not approximately right.

Related: `ktp_match_stats.half = 0` is the correct match-total row on that table (see the callout in
`README.md` § Database Schema) — the two traps were found on the same afternoon rebuilding an
external leaderboard tool, but they are independent: one is a wrong filter, this one is a missing
UNION.

## DoD log event names — a wrong-game grep reads as "the engine emits nothing"

*(Relocated 2026-08-29 from the operator's memory set — this repo is where the trap fires.)*

A finding claimed **"objective events are not logged fleet-wide"** and stood for weeks. It was false.
Production `hlstatsx` held **543,163** `Events_PlayerActions` and **1,645,086** `Events_TeamBonuses`
rows; in one week `dod_capture_area` (28,311) and `dod_control_point` (21,844) fired on 9 distinct
`serverId`s.

**The probe grepped the wrong game's event names.** `Captured` and `Round_Win` are Counter-Strike/TFC
strings. DoD writes:

```
"Player<66><STEAM_0:1:24850><Allies>" triggered a "dod_control_point" - "the cliffs"
Team "Allies" triggered a "dod_capture_area" - "the alley"
```

Note the **`a`** — so even a generic `triggered "[^"]+"` census misses it.

**Why it matters:** the finding would have sent someone to make DoD emit events it had been emitting
all along. A grep for a string the engine never writes returns 0 and looks exactly like an engine that
produces nothing.

**How to apply:** when a census says a game engine emits nothing, confirm the *exact literal* against a
raw log file before believing it. Also: `mp_logdetail` being unset is TRUE but governs
**weapon-damage** detail, not objectives — two true facts sitting next to each other were read as a
causal chain.

## Stat columns lie about absence two different ways — `NOT NULL DEFAULT 0` vs a reserved sentinel

*(Moved 2026-08-30 from the KTP board's `TODO.md`. The full derivation — the nullability table and the
Class 1/2/3 rollout rationale — already lives in `docs/STAT_SET_RATIONALE.md`; this entry is a pointer,
not a restatement.)*

`hlstats_Events_Frags.k_prone`, `k_scope` and `is_last_flag_defense` are `NOT NULL DEFAULT 0`, so a row
nothing ever measured reads identically to a row that was checked and came back false — a query for
"kills while prone" against untouched data returns a clean zero and looks like a result.
`k_clip`/`k_ammo` dodge that trap with a reserved `-1` sentinel (a real empty magazine reads `clip=0`
through the same native, so `-1` unambiguously means "could not read"), and `pos_x`/`pos_victim_x` are
nullable. Both of those are honest: absence reads as absence, never as a measured zero. Do not group the
sentinel/nullable columns with the `DEFAULT 0` ones — only the latter are ambiguous.

Related: the teamkills-union trap above and `ktp_match_stats.half = 0` in `README.md` are the same
"a default reads as a real measurement" shape, on different tables.

## `ktp_move_census.census_flags` is a RETROSPECTIVE label over a CLOSED era — 0 is era-scoped, not a verdict, and bit 1 makes a per-series total a FLOOR

*(Migration 053, applied 2026-11-05; verified two-sided on production 2026-11-06.)*

The exact inverse of the `DEFAULT 0` trap above, which is what makes it easy to read the
wrong way round. Here 0 is honest about the rows it covers and says nothing whatever about the rows
it does not: the producer never writes this column, and 053 set it once over
`event_time < 2026-10-14 03:00:00`. So `census_flags = 0` means *outside the labelled era*, not
*evaluated and clean*, and a defect introduced after that cutoff would never show up here.

Two bits, and each changes what an aggregate means. **Bit 1** marks a producer-era series whose
terminal partial window was never emitted, so a per-series total over those rows is a **floor, not a
total** — sum them, call it a total, and it understates with nothing in the data to say so. **Bit 2**
marks the series' first window by `(game_time, id)`, which includes pre-live warm-up movement and is
therefore not comparable with the windows after it. A first-window row reads 3, every other pre-fix
row reads 1, and every post-fix row reads 0.

The pre-fix figures are written here because they cannot rot: the era is closed. All 205,443 pre-fix
rows carry bit 1, and 5,203 of them carry bit 2 — one per `(match_id, half, player_id)` group,
re-derived from the group key rather than read off the flag it is checking.

Related: the `DEFAULT 0` entry above is the same "a default reads as a measurement" shape pulling
the opposite way, and the column's own `COMMENT` carries the short form inside the database.

## `ktp_move_census` holds UNTRACKED windows too — a tracked figure must filter on `match_id`

Once the daemon admits the producer's untracked sentinel, rows with `match_id NULL`, `half 0` and
`producer_sequence NULL` are warm-up, pub and between-half play. They are labelled, never folded in,
but only a reader that filters keeps them apart: a query bounded by time or player alone silently mixes
the two populations. Use `match_id IS NOT NULL` or join `ktp_matches` for any tracked figure.

⚠️ **An empty untracked population before the admission shipped is not quiet play** — the daemon refused
every such marker until then, so an absent row over that span is the gate. And untracked rows have no
dedup guard (the UNIQUE key's NULLs never collide), which is fine only because nothing resends them.

## Before 2026-11-20, untracked damage, frag, assist and break rows STOP after a server's first match — an absent one there is the gate, not quiet play

**This describes data produced before the 2026-11-20 fleet wave (`stats_logging` before 1.39.1).** From that
wave on, the gate reopens at a clean match end, so the rows resume; see the last paragraph.

In KTPAMXX `plugins/dod/ktp_stats_capture.inc`, `g_kscAllowUntrackedEvents` starts `true` when the plugin loads
and goes `false` at context close (`ksc_close_producer_context`) and at confirmation
(`ksc_activate_producer_context`). Before 1.39.1 it went `true` again only at a match-start candidate
(`ksc_on_match_start`). Extension mode never reloads the plugin on a map change, so in that data, after a
server's first match its untracked damage, frag-context, assist and break rows stay off until the nightly
restart. `ktp_move_census` does not consult the flag, so census rows continue.
*(A board pass over 2026-11-05..17 found no untracked damage rows after each server's first match, against
thousands before it.)* For data before 2026-11-20, scope any untracked-play figure to before the first match of
the server-day, or read it as a floor.

**Since 1.39.1 the gate also reopens in `ksc_on_match_end`**, when `ktp_match_end` reports a clean end: the
forward names the map currently being played (`ksc_match_end_is_clean`) and no producer context is held once
that match's own has closed. Untracked rows then resume without a restart. It still stays closed after a half
end (`ktp_half_end` does not reach the reopen), after an abandoned match (that forward fires from the next map
with the old map's name, so it is not clean) and after `.forcereset` or `.cancel` (neither fires the forward),
each until the next match start. So in current data an absent untracked row after one of those is still the gate. An untracked-play figure that spans
2026-11-20 mixes the two behaviours; split it at that date.

## Order a `ktp_move_census` window by `(game_time, id)` — `producer_sequence` is NULLABLE here and mis-orders SILENTLY

`producer_sequence` is the obvious ordering key for a producer-emitted window and it is the wrong one
on this table: the column is nullable, so an `ORDER BY` on it groups the NULL rows at one end and
returns a confidently wrong window instead of an error. Nothing in the result says the rows came back
in an order other than the one asked for.

`(game_time, id)` is the ordering the rest of this table's tooling already assumes — the
`census_flags` entry above identifies a series' first window by exactly that pair, so an analysis
ordered on `producer_sequence` can disagree with the flags stored beside it. Use the pair. If a query
genuinely needs `producer_sequence`, say what a NULL means for that question before relying on the
sort.

⚠️ **The failure passes the obvious sanity check**: a mis-ordered window still returns the right ROW
COUNT, so checking the size proves nothing. Compare the first and last row's `game_time` against the
window's own bounds instead, which is a test the wrong order fails.

## `ktp_matches` is ONE ROW PER HALF — a "match count" off it is DOUBLE

**A half can hold rows from before its `start_time`.** When a half is abandoned and replayed on another
map under the same match id, the row takes the replay's map and start, and the abandoned attempt's rows
stay under that match and half. Keep `event_epoch >= UNIX_TIMESTAMP(start_time)` to read the replay alone.
A replay on the same map keeps the first `start_time`, so nothing separates those two.

*(2026-09-14.)* There is no one-row-per-match table here. `ktp_matches` carries a row per half, so
`count(*)` answers *how many halves*, and every naive match count is 2x.

Measured 2026-09-14 for `start_time >= '2026-09-13'`: `match_type = 0` gives **18 rows / 9 distinct
`match_id`**; all types give **52 rows / 27 matches**. Both row counts are correct — they are simply
not matches.

**The expensive half is the join, not the count.** `LEFT JOIN ktp_matches ON match_id` fans every
interval row out across both halves, so **every `SUM()` through that join is doubled** while the query
stays green and plausible. This produced a per-match table at exactly 2x before it was caught, and a
match count that was handed to three agents as a pinned window.

```sql
-- matches, not halves
SELECT count(DISTINCT match_id) FROM ktp_matches WHERE ...;
-- and when joining, collapse first
JOIN (SELECT DISTINCT match_id, ... FROM ktp_matches WHERE ...) m USING (match_id)
```

Control that catches it: assert `count(*) = 2 * count(DISTINCT match_id)` over the window before
trusting any aggregate. An odd row count is itself a finding — it means a half is missing.

⚠️ Related and easy to conflate: `match_type = 4` (`.ktpOT`) has **zero** rows to date, so a cohort
described as ".ktp and .ktpOT" is entirely `.ktp`. See `Filtering ktp_matches.match_type` below.

## A match's halves can sit on DIFFERENT servers -- `server_id` is per half, not per match

A pickup moved between halves keeps its match id: half 1 carries server A's `server_id`, half 2 server
B's, and `end_status` can differ between them (`relocated` on A's row). Never key a match on
`(match_id, server_id)` or assume one server per match.

`doEvent_KTPMatchEnd` reads this server's halves first. When it has none, it aggregates the match's
halves from every server; only a match with no half rows anywhere falls back to `half = 0`. That
fallback used to fire for a bare `KTP_MATCH_END` on the second server and overwrite the total.
The two `UPDATE ktp_matches` statements after it stay filtered to this server on purpose.
Covered by `scripts/selftest-relocated-match.pl`.

A rebuilt kill is left untagged when its half has already ended, because the totals are written. Ask that of
the half's own `ktp_matches.end_status` on that server (`ktpHalfHasEnded`), never of the match: a match moved
between servers has ended, and has a `half = 0` total, on the first server while the second still plays it.

## `ktp_match_reports` is NOT one row per match — "rows below the current schema" counts HISTORY, not backlog

*(2026-10-24, re-derived 2026-11-07.)* The table keeps roughly one row per match per schema
generation, so a row at an old `schema_version` is a report that was current when it was written, not
a report waiting to be written. ⛔ **A check of the form "every row reads N" can therefore never
become true**, and a drain projection off the count of older rows is measuring nothing. One was
built: *"~15 hours at 80/hour"* over 1,176 older rows, where the correct answer was zero hours
because nothing was draining.

**Re-derive, never quote — these figures move every time the generator bumps:**

```sql
SET SESSION max_execution_time=10000;
-- the grain
SELECT COUNT(*) rows_, COUNT(DISTINCT match_id) matches,
       MIN(schema_version) sv_min, MAX(schema_version) sv_max,
       MIN(revision) rev_min, MAX(revision) rev_max
FROM ktp_match_reports;
-- the question worth asking: each match's NEWEST report
SELECT newest_sv, COUNT(*) matches FROM
  (SELECT match_id, MAX(schema_version) newest_sv
   FROM ktp_match_reports GROUP BY match_id) t
GROUP BY newest_sv ORDER BY newest_sv;
```

Measured 2026-11-07: **2,269 rows over 447 matches**, `schema_version` 9…37, `revision` only ever 1
or 2. Of 2,259 `(match_id, schema_version)` pairs, **2,249 carry exactly one row** — so "one per
match per generation" holds, with ten exceptions, which are the ten `revision = 2` rows. Per match,
**437 are at 37 and 10 are at 23**. The same figures on 2026-10-24 were 1,497 / 331 and a current
schema of 34; nothing about the shape changed, only every number in it.

**And the rows that stay below the current schema are mostly OUT OF SCOPE, not behind.**
`report_scope.DISCOVERED_MATCH_TYPES` in `KTPInfrastructure` is `(0, 4) + (2,)` — official, `.ktpOT`
and 12-man — so **scrims (`match_type = 1`) are never discovered and can never advance**. Nine of
those ten matches are scrims. The tenth is a 12-man, a type that is in scope and present at 37 on 348
other matches, so it is a real one-row backlog rather than a scope exclusion — which is exactly the
distinction a bare row count destroys.

**The condition that IS checkable**, and the one a deploy row should carry:

```sql
SET SESSION max_execution_time=10000;
SELECT COUNT(*) AS in_scope_matches_below_current_schema FROM
  (SELECT match_id, MAX(schema_version) sv FROM ktp_match_reports GROUP BY match_id) t
  JOIN (SELECT match_id, MIN(match_type) mtype FROM ktp_matches GROUP BY match_id) m
       USING (match_id)
WHERE t.sv < <match_analytics.SCHEMA_VERSION>
  AND m.mtype IN (0, 2, 4);   -- report_scope.DISCOVERED_MATCH_TYPES
```

⚠️ **That join fans out unless `ktp_matches` is collapsed first** — it is one row per HALF, per the
trap above, and joining reports to it raw turned 1,497 into 2,967 pairs and inflated every bucket.
**The control is to assert the joined total equals the report match count**; it is what caught the
fan-out, and it read 447 = 447 on the query above.

⚠️ **`MIN(match_type)` is the dedupe, and it is a choice, not a fact:** a match whose halves were
typed differently reads as the lower type. That is the same fail-safe direction
`ktp-stats-export.py` takes deliberately, but it means a corrected mistype shows as the mistake.

⚠️ **A healthy unit looks wedged under the same misreading:** `ktp-reports.service` fires every 15
minutes, exits 0 in ~14 s and writes nothing when there is nothing to write, so a watcher on the row
count sees a stall every quarter hour.

## Filtering `ktp_matches.match_type` — allowlist what you want, never denylist what you don't

*(2026-09-05.)* `match_type` is nullable and a large share of `ktp_matches` is NULL — the pre-backfill
population, described in `README.md`. **Those NULLs are a real, expected value, not missing data.**

⛔ **`WHERE match_type NOT IN (2)` silently drops every one of them.** SQL three-valued logic makes
`NULL NOT IN (…)` evaluate to NULL rather than TRUE, so the row fails the predicate. Nothing errors,
nothing warns; the result set is just quietly smaller, and it reads exactly like a correct filter.

**The rule, for anyone querying this table:**

- **Allowlist:** `WHERE match_type IN (0, 1)` — say which types you want.
- ⛔ **Never denylist:** `WHERE match_type NOT IN (2)` — a denylist is an allowlist that also drops NULL.
- If NULLs belong alongside an exclusion, spell it out: `WHERE (match_type NOT IN (2) OR match_type IS NULL)`.

The footgun lives in the *consumer's* query, not in this repo's code, so no change here can prevent it —
which is why it is written down rather than fixed.

**Re-derive the current population** instead of trusting a number in prose:

```sql
SELECT match_type, COUNT(*) AS rows_, COUNT(DISTINCT match_id) AS matches
FROM ktp_matches GROUP BY match_type ORDER BY match_type;
```

⚠️ `match_type = 0` is *official*, a distinct value from NULL, and `0` is falsy in most host languages —
do not let an application-side truthiness check collapse the two.

## `ktp_match_players` only lists players who scored an enemy frag

*(2026-11-10.)* The roster has one writer, `ktpTrackMatchPlayer`, and its only caller is the
recorded enemy-frag branch of `doEvent_Frag`. Damage, deaths, teamkills, suicides and team joins
never add anyone. So a player who joins late and never frags is absent from the roster even though
`ktp_damage_events` holds his hits, and `damage_reconciliation` fails that match's report.
Ruled 2026-11-10: accepted, not fixed. The failing check already keeps such a report from
publishing, and rostering from damage would add 0-kill rows to published box scores. The whole
ledger held 12 such (match, player) pairs in 7 matches. ⛔ Do not read a missing roster row as a
player who was not there.

## `steam_id` is stored in TWO textual forms — a join between them silently returns zero

*(2026-11-03.)* `ktp_match_players.steam_id` holds only the `Y:Z` portion of a SteamID2 —
`0:12345678`, 8-10 characters. `ktp_ac_sessions.steam_id` holds the full textual form —
`STEAM_0:0:12345678`, 14-19 characters. **Both are right for their own table; neither is malformed.**

⛔ **`ON a.steam_id = b.steam_id` across the two matches NOTHING, and nothing warns.** You get an
empty set that reads exactly like two populations with no overlap. In the case that prompted this
note, it read as *"no player in any match ran the anticheat"* — against a true figure near 79%.

⚠️ **The collations differ as well, which hides the first problem behind a second.**
`ktp_ac_sessions` is `utf8mb4_0900_ai_ci`; `ktp_match_players` and `ktp_matches` are
`utf8mb4_unicode_ci`, so a bare `=` raises `ERROR 1267` first. **Fix only the collation and you are
handed the silent zero** — which looks like progress, because the error went away.

**The rule, for anyone joining these tables:**

- Rebuild the full form on the roster side: `CONCAT('STEAM_0:', p.steam_id)`.
- Fold the universe digit on the AC side, so `STEAM_1:` and `STEAM_5:` meet `STEAM_0:`.
- Coerce the **roster** side, not the AC side: `(expr COLLATE utf8mb4_0900_ai_ci)`. ⛔ Never
  `CAST(… AS BINARY)` on `match_id` — that and coercing the AC side both cost the index the lookup
  needs, turning a fast `EXISTS` into a full scan that reads as a hung query.
- ⛔ **Assert non-vacuity before trusting any ratio.** Count the agreeing pairs and require > 0, with
  a nonsense-id control required to return 0. A zero pair count is an *identifier-format* finding,
  never a measurement.

✅ `match_id` needs none of this beyond the collation: the namespaces agree, and essentially every
AC session carrying a `match_id` resolves in both `ktp_matches` and `ktp_match_players`. **Re-derive
that rather than trusting it** — a drop there would be a real finding.

```sql
-- non-vacuity first; if pairs = 0 the join is wrong, not the population
SELECT COUNT(*) AS pairs
FROM ktp_match_players p
JOIN ktp_ac_sessions s
  ON s.match_id = (p.match_id COLLATE utf8mb4_0900_ai_ci)
 AND REPLACE(REPLACE(UPPER(s.steam_id),'STEAM_1:','STEAM_0:'),'STEAM_5:','STEAM_0:')
     = (CONCAT('STEAM_0:', UPPER(p.steam_id)) COLLATE utf8mb4_0900_ai_ci);
```

The footgun lives in the *consumer's* query, not in this repo's code, so no change here can prevent
it — which is why it is written down rather than fixed.

## A `CONVERT(… USING utf8mb4)` literal is not a plain literal, and `_bin` tables need a COLLATE too

*(Measured read-only on production 2026-11-14, found while pairing `BINARY` match-id tests with
index-usable twins in `afraznein/KTPInfrastructure`#885.)* The `match_id` columns do not share a
collation: `ktp_matches` and `ktp_match_players` are `utf8mb4_unicode_ci`, `ktp_ac_sessions` is
`utf8mb4_0900_ai_ci`, and `ktp_match_reports`, `ktp_team_score_ingest_manifests` and the
`team_score_telemetry` stage tables are `utf8mb4_bin`. Two traps follow.

**1. `CONVERT(0x… USING utf8mb4)` raises `ERROR 1267` against `ktp_matches.match_id`.** Scripts hex-encode
ids that way to dodge quoting. The result takes the connection's default, `utf8mb4_0900_ai_ci`, and its
coercibility is IMPLICIT (2), the same as a column's, so neither side yields. A quoted `'…'` literal or an
introducer (`_utf8mb4 0x…`) is COERCIBLE (4), gives way to the column, and works bare. That makes the
failure look like it depends on the value.

**2. A plain twin of a `BINARY` equality against a `_bin` column compares in `_bin`.** `BINARY a = BINARY b`
can never use an index on a `_ci` column, so the fix is a plain `a = b` in front of it. But when the other
side is `utf8mb4_bin`, the plain twin is resolved in `_bin` too, and `ktp_matches`' `uk_match_id_half`
gets no `ref` lookup: `EXPLAIN` shows it scanned in full instead (or *Range checked for each record*). It returns
the right rows, only slowly, so nothing flags it.

**The rule:** whenever `ktp_matches` is the side whose index you need, put
`COLLATE utf8mb4_unicode_ci` on the twin, and keep the `BINARY` test after it for exact matching:

```sql
WHERE m.match_id = r.match_id COLLATE utf8mb4_unicode_ci
  AND BINARY m.match_id = BINARY r.match_id
```

⚠️ The reverse case stays bare. When a `_bin` table such as `ktp_match_reports` is the inner side, its own
index wants `_bin`, and a COLLATE there costs it. Read `EXPLAIN` for the table you care about and look
for `ref` on its key.

## "stats for X matches" is ambiguous between CAPTURE and DISPLAY — name which one, every time

Operator ruling, 2026-09-10, stated precisely because the loose wording had already been
misread once in this repo's direction: **capture stats for ALL match types; display only
`.ktp` matches on the website.** Two scopes, not one.

⛔ **The COLLECTION side must never acquire a match-type filter.** The plugin, this daemon
and the `hlstatsx` tables capture every type. At the time of the ruling that was 213 pending
12man and scrim matches which stay captured and are simply not published.

✅ **The DISPLAY boundary is `pending_match_ids()` in `scripts/report_service.py`**, which feeds
`ktp_match_reports` and the website. `match_type IN (0, 4)` is exactly “`.ktp` only”: **0**
competitive and **4** KTP OT. ⚠️ **Type 4 has never appeared in the data and belongs in the set
anyway** — an S10 overtime is precisely the match a `(0)`-only filter would silently drop.

🔑 **The durable lesson, because the wording will recur: CAPTURE and DISPLAY are different
systems with different owners.** A sentence like “stats are for `.ktp` matches only” does not say
which one it constrains, and reading a capture instruction as a display one (or the reverse)
produces a filter in the wrong layer that looks correct from either end.

Related: `Filtering ktp_matches.match_type`, and see `ktp-matches-match-type-is-the-plugin-enum`.

## Spine rows support per-half rates, never per-half splits — there is no `half` column to split on

*(Moved 2026-08-30 from the KTP board's `TODO.md`.)* Verified against `information_schema` 2026-08-30:
`hlstats_Events_PlayerPlayerActions` (assists) and `hlstats_Events_PlayerActions` (cap-breaks,
objectives — see the entry above on its missing `half`) both carry `match_id` but no `half` column.
`ktp_assist_events` has the `half` column a per-half split would actually need, and holds rows only
from 2026-08-31 (the plugin writes it now).

**So a match-sum ÷ number-of-halves RATE is safe to compute from these tables; a per-half SPLIT is not
achievable from them at all.** A consumer that accepts a `by="half"` parameter against spine data must
**raise**, not silently return the per-match total relabeled as one half — a relabeled total reads
exactly like a real per-half number and is not one.

**How to apply:** before building a per-half breakdown on top of `PlayerPlayerActions` or
`PlayerActions`, check whether the split is actually stored anywhere (`ktp_assist_events`,
`PlayerActions.producer_half`) rather than assuming `WHERE half = N` will work.

## Assists: S9 cannot be reconstructed, and post-08-21 data has a validation recipe, not a rebuild

*(Operator ruling 2026-10-05: the assists cross-check card is closed as won't-build.)*

- **S9 assists are not recoverable.** `ktp_damage_events` has no rows before the 2026-08-21 cutover, and
  Statsme damage is a per-(player, weapon) total with no victim and no timestamp, so there is nothing to
  attribute an assist from. HLTV demos carry no damage messages either. Native plugin `assist` events start
  2026-08-21; `ktp_assist_events` rows start 2026-08-31.
- **If a real doubt about post-08-21 assists ever arises**, credit every teammate of the killer (not the killer)
  with `SUM(damage_capped) >= 40` on the victim within `(t-5s, t]` of the kill and inside that victim's life
  (`ktp_damage_events`: `attacker_id, victim_id, damage_capped, event_epoch, half`), then compare with the
  plugin's assist rows. This is a heuristic, not ground truth: a disagreement is a lead, not proof the plugin
  is wrong. Use it to validate, never to rebuild.

## `ktpDamageExpr`'s `COALESCE(dmg.damage, 0)` is the fix, not the bug

*(Moved 2026-08-30 from the KTP board's `TODO.md`.)* `scripts/hlstats.pl`'s `ktpDamageExpr` is one line:

```perl
sub ktpDamageExpr
{
	my ($ledger_has_rows) = @_;
	return $ledger_has_rows ? 'COALESCE(dmg.damage, 0)' : 'NULL';
}
```

It returns `NULL` — not `0` — when the per-hit damage ledger has no rows for the match, so "damage not
captured for this era" and "captured, and it measured zero" stay distinguishable downstream. ⛔ A
string grep for `COALESCE(dmg.damage, 0)` cannot tell this fix from the bug it replaced — read the
whole sub, including the branch that returns `NULL`.

**The probe for whether this is working is `SUM(damage IS NULL)`, never `SUM(damage > 0)`.** The `> 0`
form cannot distinguish "the expression correctly returned NULL for an uncaptured match" from "the
expression is broken and returning 0 for everything" — both read as zero rows with `damage > 0`. Count
the `NULL`s instead.

⛔ **The 2026-08-21 → 08-24 window stays zeroed permanently.** The damage ledger was never written for those days, so there is no damage to recover. After the fix those rows read `NULL` (absence) rather than `0` (a measured zero), which is the whole point of the change. Do not backfill them from StatsMe: it was dropped as canonical match damage on purpose because it is timing-sensitive, and bringing it back would mix two definitions of one field.

## The Perl footgun behind the `k_prone`/`k_clip` false-zero risk — already fixed, still worth knowing

*(Moved 2026-08-30 from the KTP board's `TODO.md`.)* `hlstats.pl` has `use strict` but no
`use warnings`, and its `//` (defined-or) defaulting reads an **empty string** the same as a present
value. `getProperties` used to store `""` for an empty quoted property, which numifies to `0` on the
next `//`-defaulted read — `k_prone ""` read as "standing", `k_clip ""` as "empty magazine" instead of
the `-1` read-failed sentinel.

**This is already fixed, and the fix documents itself.** `getProperties`'s parsing loop drops an empty
quoted value instead of storing it (the `if ($2 eq "")` branch), with an inline comment naming this
exact failure mode. Nothing to change here; keep the comment if this code ever moves. The general shape
— defined-or plus no `use warnings` — is still live everywhere else in the file, so a *new*
frag-context-style field added without the same "empty means absent" handling would reintroduce this
class of bug.

## The headshot marker's `ORDER BY id ASC` is FIFO and must stay — the producer's own header says the opposite, and is wrong

*(Moved 2026-08-30 from the KTP board's `TODO.md`.)* `hlstats.pl`'s `headshot_kill` branch and its
`frag_context` branch both claim the **oldest** unclaimed frag (`ORDER BY id ASC LIMIT 1`), not the
newest. That is deliberate: the emitting plugin buffers the marker and flushes it from a repeating task
— `client_death` runs inside `SV_RunCmd` postthink, where synchronous log I/O would stall the frame —
while the engine's own kill log line is not buffered. The marker therefore arrives systematically
**late**, so "newest unclaimed frag" is routinely a *later*, unrelated kill; the oldest unclaimed one is
the better match. `scripts/selftest-frag-context.pl` pins this with the reason in the assertion name
(`'headshot_kill stays FIFO -- its emitter buffers the marker, so the newest unclaimed frag is
routinely a later kill'`) so a future reader does not "fix" it back to `DESC`.

⚠️ **KTPAMXX's own header comment is wrong about this.** `plugins/dod/ktp_stats_capture.inc`'s header
describes the shared headshot_kill/frag_context technique as "the daemon flushes and UPDATEs the
just-inserted Frags row … `ORDER BY id DESC LIMIT 1`" — the daemon does no such thing for either
marker; both use `ASC`. Confirmed against `KTPAMXX` `origin/main` 2026-08-30. Do not use that comment
as a spec when changing either side; fix the comment instead if you're in there.

## Migration 019 self-disables on purpose — never remove the guard to "make it run"

*(Moved 2026-08-30 from the KTP board's `TODO.md`.)* `sql/migrate_019_clear_uncertified_frag_context.sql`
clears `frag_context_recorded` on rows whose context columns are all still at their defaults, on the
inference that a flag set with no real context is a false claim. That inference stopped being sound
once migration 020 (`frag_context_certified`) shipped: from daemon 0.3.12 the daemon can legitimately
write "flag set, every context column at default" for a **certified** kill (standing killer, standing
victim, neither scoped, all four ammo reads failed, no last-flag defense, position unreadable) — those
are real measurements, not absence. Re-running 019 after 020 is applied would withdraw those live
claims.

The file guards itself: it checks `information_schema.COLUMNS` for `frag_context_certified` and
degrades to `DO 0` (no-op) once that column exists, rather than re-running its old predicate. **Do not
remove that guard** — the migration's own header explains the full reasoning; this entry exists so the
guard is not "cleaned up" by someone who has not read it first.

## Any headshot rate over the whole table is silently wrong — scope `headshot_observed = 1`

*(Moved 2026-08-30 from the KTP board's `TODO.md`.)* `hlstats_Events_Frags` carries a
`headshot_observed` column (`sql/migrate_023_headshot_observed_provenance.sql` on `main` — see the
migration-numbering note below) recording whether the frag stream actually carried headshot
information for that row, as opposed to `headshot` simply defaulting to `0` for "never checked".
Re-verified live against production 2026-08-30 (figures move slightly as the table grows; the shape
does not):

| | |
|---|---|
| total `hlstats_Events_Frags` rows | 1,439,027 |
| `headshot_observed = 0` | 730,645 (~51%) |
| headshot rate, scoped to `headshot_observed = 1` | ~14.9% |
| headshot rate, unscoped (whole table) | ~8.3% |

**Every headshot rate, leaderboard, or per-player split must scope `headshot_observed = 1`** — over
half the table has no observation at all, and folding those rows in as "not a headshot" understates the
true rate by roughly 44%.

**The cheapest regression tripwire:** an hourly `SUM(headshot = 1)` (better yet, scoped to
`headshot_observed = 1`) is the cheapest "capture emitter not loaded" check — it drops to a clean 0
while raw frag counts look completely normal, because a missing emitter does not stop kills from
happening, only from being annotated.

**Addendum, relocated from session memory 2026-08-31 — the coverage window, which the figures above
do not carry.** The column landed 2026-08-30 (`MYSQL_54`), and `headshot_observed = 1` **starts
2026-04-24, mid-S9** (re-measured live 2026-08-31: `MIN(eventTime) WHERE headshot_observed = 1` =
`2026-04-24 14:55:33`). So **S9 is partial by construction and S1–S8 have none at all** — see the
no-player-stats-before-2026 trap below. The original measurement was **730,645 of 1,426,309 rows carry
0**, and **8.25% unscoped vs 14.90% scoped**; the same probe on 2026-08-31 returns **730,645 of
1,441,148**, **8.30% unscoped vs 14.87% scoped**. The zero count is frozen — the column is written
going forward and no backfill exists — so the ratio drifts only because the denominator grows.

🔑 **The flag is a provenance flag, not a fact about the kill**: it says whether the row was written
while the headshot pipeline was actually recording. It exists precisely because the absence was
unrecoverable after the fact — there is no way to tell a missed headshot from a real body shot in the
old rows. **Render absent as absent rather than zero.** Repair guidance for S9 is in
`S9-HEADSHOT-GRAINS.md` (render-nullable → backfill → null, never blanket).

⛔ **The blanket "575 zeros → NULL" fix must NOT be run** (ruled 2026-08-23). All four grains of the S9 headshot zeros reproduce, each with its own predicate, so a blanket update would null rows that are correct. The derivation and per-row plan live in the operator's `S9-HEADSHOT-GRAINS.md`, outside this repo; read it rather than re-deriving.

## `corpus-regression` / Lane B tests parsing of committed fixtures, not emission — and its gate checks fewer fields than it reports

*(Moved 2026-08-30 from the KTP board's `TODO.md`; the board's supporting figures — `'headshot': 0,
'damage': 0` — do **not** reproduce against the current fixtures and are corrected below. Verify the
mechanism, not an old quote.)*

The `corpus` lane of `KTPInfrastructure`'s `lane-b-stats-e2e.yml` (called from this repo's
`corpus-regression.yml`) replays three committed, gzipped, real match logs through `hlstats.pl` in a
disposable database — no game server, no bots, and (`build_stats_lane_artifacts.py --no-plugin`) the
**capture plugin is never built or run** for this lane. Green means "the daemon parses this fixed input
the same way it always has," not "the current plugin/daemon pair actually emits and captures these
markers."

⚠️ **And the comparison it runs is narrower than what it reports.** `scripts/replay_corpus.py`'s
`_COMPARED` tuple only diffs `emitted.{kills,assist,cap_break,suicide}` and
`rows.{frags,players,suicides,assist.ppa,cap_break.pa}` against
`tests/e2e_stats/corpus/expected.json`. The current baseline's `emitted.headshot` (47/48/45 across the
three fixtures) is computed and printed but **never compared** — a daemon regression that zeroed out
headshot marking entirely would not fail this gate. There is no `damage` field anywhere in the report,
so the per-hit damage ledger has no coverage here at all.

**How to apply:** treat a green `corpus-regression / Lane B` as evidence only for the fields actually
listed in `_COMPARED`. To make it mean more, widen `_COMPARED` (and the baseline) rather than trusting a
field just because the report happens to print it.

## The `ktp_*` per-match telemetry tables — four ways an honest query returns a confident wrong number

*(Moved 2026-09-25 from the KTP board, which had them only in a local spec file under `board-inbox/`.
Measured 2026-09-15 while scoping per-match position normalisation; re-derive every figure before
quoting one.)* These four bit the same investigation, and each of them survives review because the
query is valid SQL over real rows.

**1. `ktp_match_stats` carries a `half = 0` FULL-MATCH ROLLUP, so an unfiltered `SUM()` is exactly 2x.**
`half` takes `{0, 1, 2}` and `h0 == h1 + h2` on every player-match checked. This is the same defect
shape as `ktp_matches` being one row per half (above), but it fails the other way round: there the
extra rows are halves, here the extra row is the whole match sitting beside its own parts. Filter
`half <> 0` for per-half work, or read `half = 0` alone for a match total — never both.

**2. Warmup is `match_id IS NULL`, and the rule is exact: `match_id IS NULL` if and only if `half = 0`.**
Zero off-diagonal cells since-09-13, all-time, and on captures (whose NULL share is several times the
damage table's). **Filter on `half <> 0`, never on `match_id IS NOT NULL`** — filtering on `match_id`
throws away the full-match rollups you may want and still leaves you reasoning about the wrong axis.
With the `half` filter, residual NULLs are zero.

**3. A FIFTH SteamID shape lives in `ktp_match_players.steam_id` — it carries BOTH `0:` and `1:`
prefixes, in comparable volume.** A join written against `'0:%'` silently loses about half the rows and
returns a plausible, smaller answer. The correct transform is to strip `STEAM_0:` from
`player_steam.steam_id_legacy` and match the remainder.

**4. The three telemetry tables START ON DIFFERENT DAYS, and nothing says so.** `ktp_damage_events`
begins 2026-08-21, `ktp_life_events` begins 2026-08-31, and `ktp_match_stats` spans all history — so
the large majority of `ktp_match_stats` match-halves predate any damage telemetry at all.
⛔ **Any cross-table join must state its era and DROP a missing row, never default it to `0`.**
Defaulting a missing cross-table row to zero turned ten days of absent telemetry into a measured zero
and moved a published effect size by more than fivefold; a second, unrestricted population averaged in
tens of thousands of structural zeros. Both were caught only by re-deriving the same quantity through
an independent source table, which is the control worth keeping: **compute it twice, from two tables,
or do not publish it.**

⚠️ Verified NOT a fan-out in that investigation — `ktp_match_players` holds one row per
`(match_id, player_id)` — so if your counts do not reconcile here, suspect one of the four above
before you suspect a join.

## Adding a Lane-B migration: register it in KTPInfrastructure, and that PR merges first

A new `sql/migrate_0NN_*.sql` here needs one registration in `KTPInfrastructure`
`tests/e2e_stats/artifacts.py`. Add it to `DEFAULT_SCHEMA_FILES` in apply order, or to
`NOT_APPLIED_MIGRATIONS` with the reason it is not applied. If the tail pin
`test_default_schema_sequence_includes_retention_through_shot_events` in
`tests/e2e_stats/test_artifacts.py` covers that position, update it too. The workflow schema blocks
no longer name migrations: both read the generated `schema-migrations.txt`, so `DEFAULT_SCHEMA_FILES`
is the only list.

⛔ **An unregistered migration is no longer invisible. It makes Lane B fail on every PR.**
`plan_schema_files` raises `BuildError` (*"daemon ref carries … which Lane B has no apply
position for"*) for any `sql/migrate_*` in the daemon commit that neither list names.
`corpus-regression.yml` checks the harness out from infra `main` (`infrastructure_ref: main`), so
**the KTPInfrastructure registration PR has to MERGE before this repo's migration PR can go green**.
Opening both at once leaves this one red until the other merges.

## `migrate_020` is not the headshot migration — and migration numbers are not stable across branches either

*(Moved 2026-08-30 from the KTP board's `TODO.md`, and re-verified the same day because the fact moved
under it.)* `afraznein/KTPHLStatsX`#57's *branch* was named `feat/migrate-020-headshot-observed`, but
the file it actually landed is `sql/migrate_023_headshot_observed_provenance.sql`. `migrate_020` is,
and has always been, `migrate_020_frag_context_certified.sql`. A reference to "migrate_020 headshot"
points at a branch name that was never accurate, not at a file.

⚠️ **Discovered while verifying this, 2026-08-30: `migrate_023` was not even a stable name
across this repo's own branches.** #57 based on and merged directly into `main` — not `preprod`, the
usual integration branch (see § Branches) — landing `migrate_023_headshot_observed_provenance.sql`
there. `preprod` already had its own, unrelated `migrate_023_team_membership_intervals.sql` (#58) at
the same time, so `main`'s `migrate_023` and `preprod`'s `migrate_023` were two different migrations
and `preprod` could not be promoted without landing two `023`s on `main`.

✅ **Resolved on `preprod` 2026-08-31 by renumbering the `preprod` side, because `main`'s `023` is the
one that cannot move** — `hlstats_Events_Frags.headshot_observed` is applied to the production
database, and renumbering an applied migration desyncs the file from the schema it already produced.
`migrate_023_team_membership_intervals` became **`024`** and `migrate_024_position_state_map_revision`
became **`025`**, in that order because `position_state` names team-membership as a prerequisite in
its own header and ordinals here *are* apply order. 🔑 **Renumbering was safe only because both were
already applied under their old names and nothing records applied-ness by filename:** there is no
migration ledger for hlstatsx — `support_schema_migrations` belongs to the support app — so
applied-ness is probed by schema effect, and a rename carries no database state. Both are idempotent
guards, so a re-apply under the new name is a no-op either way.

⛔ **The general rule survives the fix even though the branches no longer disagree** — measured
2026-09-24, `main` and `preprod` both carry `023_headshot_observed_provenance`,
`024_team_membership_intervals` and `025_position_state_map_revision`. Identify a migration here by
its descriptive filename suffix, never by number alone: the ordinals were renumbered once already.

## Frag-context join-window fix (#76) outcome, measured on real match traffic — and the health query to reuse

`afraznein/KTPHLStatsX`#76 widened the frag-context producer join from an exact-second match to
`[epoch-1, epoch+2)`, nearest-epoch-first. It merged 2026-09-06 15:51 UTC as `2c1ae96` — that is
11:51 ET, and a merge is not a deploy — and reached the live daemon 2026-09-07 15:49:45 ET (the
on-box backup taken immediately before the next daemon change carries that mtime). The question
sitting on the board afterward was whether the fix actually moved the number once real matches ran
against it, not just the corpus. Here is the query and the answer.

```sql
SELECT COUNT(*) AS frags, SUM(frag_context_recorded = 1) AS tagged
FROM hlstats_Events_Frags
WHERE eventTime >= '<window start>' AND eventTime < '<window end>';
-- tagged rate = tagged / frags
```

Measured 2026-09-12 ET, both ends of the same 7-day window straddling the deploy:

| Window | Frags | Tagged | Rate |
|---|---|---|---|
| 7d before deploy (08-31 15:49:45 → 09-07 15:49:45) | 63,462 | 43,747 | **68.93%** |
| Since deploy (>= 09-07 15:49:45, ~5.3 days) | 48,180 | 44,583 | **92.53%** |
| Trailing 7d from measurement time | 65,303 | 56,765 | 86.93% |
| Trailing 7d, `match_id` non-empty (real matches only) | 59,417 | 55,045 | 92.64% |
| Control: `weapon = 'zzz_no_such_weapon'` | 0 | NULL | — |

Per-`serverId` since deploy ranges **90.41%–98.22%** across all 11 servers that logged frags in the
window. The `KTPSCRIM` instances (real match/scrim traffic, not pubs) land in that same range on
their own: serverId 16 (`KTPSCRIM - New York 1`) is 21,908/24,142 = 90.75%, serverId 22 (`KTPSCRIM -
Chicago 2`) is 661/673 = 98.22%. Every server moved together right at the deploy timestamp, which is
what refutes "some servers aren't updated yet" as an explanation for the residual — the plugin
binary is the same build on every host, so a uniform per-server lift at one timestamp is what a code
fix looks like, not what stale binaries on a subset of hosts would produce.

`KTP_NO_ROW_MATCHED` (frag-context rejects) in the daemon journal, trailing 7 days: **209** lines
against **804,613** total journal lines for the unit (`journalctl -u hlstatsx --since '-7d' | grep -c
KTP_NO_ROW_MATCHED`), down from a pre-deploy banked figure of 4,971 in a comparable 7-day window
against 813,508 total lines.

⚠️ **Three traps this measurement ran into, worth keeping:**
- **A tagged-rate baseline recorded without its query cannot be compared to anything.** A prior
  banked figure of "64.9% tagged" had no SQL attached and does not reproduce: three defensible
  definitions of "tagged" gave 72.8% / 68.7% / 90.6% on one spot-check of the same data, with no
  record of which definition produced the banked number. The 68.93% pre-deploy figure above only
  means something because the exact query is printed next to it — paste the query, not just the
  percentage.
- **Compare equal windows.** A 7-day pre-deploy rate against a 30-day rate (or vice versa) moves
  because the window changed, not because anything about the join logic did. Every row in the table
  above is a 7-day (or explicitly-labeled trailing) window for that reason.
- **Verify a daemon's output by effect, never `systemctl is-active`.** A daemon can be wedged and
  writing nothing while `is-active` still reports `active`. Confirm instead that
  `hlstats_Events_Frags.eventTime` is advancing (a `MAX(eventTime)` within the last few minutes) and
  that the journal is still emitting per-server `MYSQL: Flushing player updates` lines.

## Three systems store SteamIDs in three shapes, and `hlstats_PlayerUniqueIds.uniqueId` carries no `STEAM_` prefix at all

*(Relocated from session memory 2026-08-31. Measured in production 2026-08-30; every figure below
re-verified live 2026-08-31, positive control a real `hlstats_Servers.serverId` returning its row
(a bogus serverId returns 0) — its total row count keeps growing as non-instance rows accrete (§ Two
`hlstats_Servers` rows are not instances) and is NOT a control, negative control a bogus
table/column name, which errors rather than returning a clean zero.)*

Three systems, three shapes, **no two of which join directly**:

- **`ktp_ac_players.steam_id`** (KTPAntiCheat) — `STEAM_0:1:x`, and **not uniformly universe 0**:
  195 accounts at universe 0, **1 at universe 1** (`STEAM_1:0:765193414`). So a `STEAM_0:`
  prefix match silently drops real players.
- **`ktp_lan.lan_players.steam_id`** (a different system) — also `STEAM_0:1:x`. (62 rows, 62 at
  universe 0, measured 2026-08-31.)
- **`hlstats_PlayerUniqueIds.uniqueId`** (HLStatsX upstream — **this repo's table**) — bare **`Y:Z`**,
  with **no `STEAM_` prefix at all**: 0 of 316 rows carry one.

⚠️ The third is the dangerous one. A join or `LIKE 'STEAM_%'` filter against it returns a clean
**zero**, which reads as "no such player" rather than "wrong format" — the same shape as a killed
probe reading as a clean zero. Convert explicitly; never assume a prefix.

The conversion arithmetic itself is `steam64 = 76561197960265728 + Z*2 + Y`.

⚠️ **This fact has three owners, and only one of them is this repo.** It was deliberately kept out of
any single repo for that reason: filing it here makes the KTPAntiCheat and LAN halves wrong the moment
those pipelines change shape. It is recorded here because HLStatsX is the side that surprises people —
**re-derive the other two shapes at their own source before relying on them.**

📌 **Locations, measured 2026-08-31 (not in the original note):** `ktp_ac_players` lives in the
**`hlstatsx`** database, not a separate `ktp` one — there is no `ktp` schema on the data server.
`lan_players` is in **`ktp_lan`**.

**Why:** the formats predate any shared convention and each system's upstream chose its own.
**How to apply:** normalize both sides to one canonical form before joining, and carry a positive
control proving the join can match at all — a zero row count here is indistinguishable between "no
overlap" and "format mismatch".

## The `hud_*` tables include warmup and HLStatsX does not — 33,637 vs 31,389 kills on the same matches, and HLStatsX is the one to trust

*(Relocated from session memory 2026-08-31; measured 2026-08-30.)*

⛔ **First, ownership: the `hud_*` tables are NOT in this repo's schema.** They exist only in the
**`hlstatsx_lan`** database (`hud_damage`, `hud_events`, `hud_flag_events`, `hud_kill_assists`,
`hud_kills`, `hud_player_stats`, `hud_prone`, `hud_spawns` — verified 2026-08-31, against a positive
control that finds them in `hlstatsx_lan` and a negative one that finds nothing in `hlstatsx`). They
are written by the broadcast HUD via the `lan-web` / `hlstatsx_lan` pipeline, **not by `hlstats.pl`**.
Do not go looking for them here, and do not add them. The comparison is recorded here because it is
the trap that bites HLStatsX work.

KTP has **two stat sources over the same matches, and they disagree on purpose**:

- **`hlstats_Events_*` / `ktp_match_stats`** (this repo) — match-time only.
- **`hud_*`** (written by the broadcast HUD on a timer, in `hlstatsx_lan`) — **includes warmup**.

Measured: **33,637 HUD kills vs 31,389 in the match record — 2,248 of warmup.**
🔑 **HLStatsX is the one to trust** for anything that is a *match* statistic.

⚠️ The trap is that neither number looks wrong. A HUD-sourced leaderboard is internally consistent,
plausible, and about **7% high** — it reads as a slightly different methodology rather than as counting
kills that happened before the match started. Any figure quoted without naming its source is
unreviewable.

**How to apply:** name the source next to every stat figure, and never join or compare the two without
deciding which is authoritative first. Sibling traps in the same tables: `hud_prone` rows are snapshots,
so `COUNT(*)` counts spawns, and `tick` is server map uptime that resets mid-half; plus the SteamID
format trap above.

📌 **The writer has no locatable git repo** under either GitHub org, which is why this note had no repo
of its own to live beside. Recorded 2026-08-30 while its only prior home, a reference section in
`TODO.md`, was being relocated off the board.

## DoD half-2 `team_score` is cumulative ONLY on current servers; on the legacy pool it is per-half and the match total is h1+h2 across the side swap

*(Relocated from session memory 2026-08-31. ⛔ Reads `hud_events` in **`hlstatsx_lan`**, which is not
this repo's schema — see the ownership note in the trap above. Kept here because the derived score is
what any HLStatsX match figure has to reconcile against.)*

Deriving a per-club match score from `hud_events` `event='team_score'` (payload `allies_score` /
`axis_score` / `half` / `tick`). Verified 2026-08-14: **88 of 88** scored rows across the whole
100-match index reproduce the index `score` column exactly. (`hud_events` still carries
`match_id`/`half`/`tick`/`event`/`payload` and 137,028 `team_score` rows, re-checked 2026-08-31.)

🔴 **SCOPE, added 2026-08-27 — this holds ONLY where `KTPMatchHandler` is running, i.e. the CURRENT
fleet. On the LEGACY servers it is FALSE**, and getting it backwards understates a match by exactly its
first half. The plugin is what makes half 2 carry half 1 forward; the legacy pool never had that
infrastructure, so each half's `TeamScore` stands alone (operator, 2026-08-27).

🔴 **READ THE PEAK TeamScore, NEVER THE LAST ONE — a demo that keeps recording past the whistle closes
at `0/0`, because the scoreboard RESETS.** Measured 2026-08-27 on S9 fx#555 h1: the demo runs 3,871s,
peaks at 53/55 at t=947, and is back to 0/0 by t=1343. Read by its closing value the fixture looks
broken and irreconcilable; read by its peak it is exact (55+103 = 158, 53+23 = 76, the published score).
⚠️ **A truncated demo and an over-long one are BOTH invisible to a closing-value check, in opposite
directions** — one closes too high (caught the end, missed the start), the other too low (caught the
end, then kept going). Take the maximum per team across the whole stream.

⛔ **And a matching closing value does NOT prove a complete half.** A recording that reaches the end
closes correctly however late it started: S9 fx#550's `raccoons2` reproduced its published score exactly
while covering only the last ~42% of the half. The test is whether the demo captures the **go-live
transition** — climb-from-zero for a per-half scoreboard, jump-to-carry for a cumulative one, and
neither for a recording that began mid-climb.

➡️ **On the legacy pool the match total is `h1 + h2` PER TEAM, following the side swap** — not h2 alone.
Measured on S9 fx#561 (ICYHOT v OVER, dod_anjou_a5), from two INDEPENDENT HLTV recordings that agreed to
the point: h1 = 73/67, h2 = 127/181, and icyHOT played team2 then team1 while over played team1 then
team2 (confirmed from the demos' `PTeam` rows, 6/6 clean in h2). So icyHOT = 67+127 = **194** and
over = 73+181 = **254**, reproducing the published `legacy_match` pair exactly.

🔑 **`legacy_match.score_unit = 'points'` IS this in-game TeamScore** — not kills, not flags, and not any
linear combination of them. Checked against the 82 S9 fixtures that carry player stats: fx#557 publishes
889-127 on kills of 317-220, because DoD weights captures heavily and a capping team can lose the kill
count outright.

⚠️ **A demo-derived reconstruction that reconciles to the published score is the acceptance test.** One
that does not must be flagged, never loaded — it will look like plausible stats and be wrong.

**Half 2 is cumulative** (current fleet). It opens at half 1's final with the sides swapped and keeps
counting, so half 2's last reading **is** each club's two-half total — the number on the scoreboard at
the whistle. So:

- `total` = half 2's last reading, read straight off
- the per-half half-2 figure = `total - h1` (derived, not read)
- summing the halves reproduces `total` by construction, so it is a *check*, not the definition

⚠️ **The match index CSV's `score` column is therefore the match TOTAL, not half 2 only.** They are the
same number, which makes it easy to conclude the wrong thing from one example.

**Two traps that silently transpose a half:**

1. **`tick` resets mid-half and rows keep the same `half`.** `MAX(id)` per half returns a post-reset
   **0-0**. Segment where tick jumps backwards and take the last row of the FIRST segment. Same seam as
   the `hud_prone` tick reset — this is `hud_events`, so the reset is not specific to `hud_prone`.
2. **Some matches carry a post-halftime row still labelled `half 1`** holding half 1's final with
   **allies/axis swapped** — same sum, opposite split. Any "max score in the half" heuristic picks it and
   transposes the half without erroring. First-segment avoids it; `half_end` corroborates.

**Club attribution:** side from `hud_player_stats.team`, club from `ktp_match_players.team`, joined **in
Python on the canonicalised SteamID** — joining in SQL hits the 1267 collation error. Take the vote from
**half 1**, whose roster is full and unanimous; half 2 thins to a single player in places and to nobody
in one, so use it only as a gate on the swap.
🔻 **The collation claim needs restating, re-measured 2026-08-31.** The original note read
"`hud_*`/`hlstats_*` are `utf8mb4_unicode_ci`, `ktp_*` are `utf8mb4_0900_ai_ci`". The first half holds
exactly — all 54 `hlstats_*` and all 8 `hud_*` tables are `utf8mb4_unicode_ci`. **The second half does
not: `ktp_*` is MIXED.** In `hlstatsx`, 49 `ktp_*` tables are `utf8mb4_0900_ai_ci` and 32 are
`utf8mb4_unicode_ci`; in `hlstatsx_lan`, 32 are `0900_ai_ci` and 2 are `unicode_ci`. `ktp_match_players`
is `0900_ai_ci` in `hlstatsx_lan` (the copy this join uses) but `unicode_ci` in `hlstatsx`. ➡️ So
whether a given SQL join hits 1267 **depends on which `ktp_*` table and which database** — do not
predict it from the prefix. Joining in Python sidesteps the question entirely, which is why it is still
the recommendation.

**Gate both figures on the plugin's own `half_end` and `ktp_match_end` events, which carry the same two
numbers.** `ktp_match_end` is expressed in *half-1* side terms while half 2's stream is in half-2 terms,
so it genuinely tests the swap rather than restating it.

🔑 **Flags captured is NOT the score and leads a different club in four matches** (e.g. flags dicE 77-76
while the score is icyHOT 535-387). Both are real numbers; only the score may crown a winner.

⚠️ **`legacy_match` and `series_maps` are NOT in MySQL — measured 2026-08-31.** A schema-wide
`information_schema.tables` lookup returns **0** for both names across every database on the data server,
against a positive control that returns 3 for `hlstats_Servers` + `hud_events`. They live in the league
site's own store, not here, so a `mysql` probe for them is a false zero, not evidence they were dropped.

## There are NO player-level stats before 2026 — every hlstatsx event table starts 2026-01-09, five weeks before S9

*(Relocated from session memory 2026-08-31; measured 2026-08-18, re-verified live 2026-08-31.)*

**Answers the recurring worry "the early seasons' stats must be rough" — they are not rough, they do not
exist.** Every hlstatsx event table starts **2026-01-09** and none holds a pre-2026 row.

- `Events_Frags` 2026-01-09 → now · `Events_PlayerActions` 2026-01-09 · `Events_Teamkills` 2026-01-09 ·
  `Events_Connects` 2026-01-16 · `hlstats_Players.createdate` min **2026-01-09**
- Seasons: **S1 2022-03-27 → S8 2025-12-14**; **S9 2026-02-15 → 2026-05-03**

Re-measured 2026-08-31, all five still exact to the day: Frags `2026-01-09 18:49:57`, PlayerActions
`2026-01-09 18:50:19`, Teamkills `2026-01-09 18:58:08`, Connects `2026-01-16 16:42:07`,
`hlstats_Players.createdate` min `1767971340` (a unix epoch column, = 2026-01-09).

➡️ **hlstatsx covers S9 onward only.** S1–S8 have zero player-level data and **no repair work can produce
any** — do not scope one.

✅ **S1–S8 DO have team-level results, and they are good:** `ktp.legacy_match`, 646 rows / 641 scored, no
missing dates, no missing maps outside the 34 `series_maps` rows **where a map is correctly absent because
a Bo3 series has no single map**. Unscored per season: 1/0/0/1/0/0/0/0/3.
⚠️ **Do not read S8/S9's `series_maps` + blank map as a gap** — it is the Bo3 format arriving, and the one
place the record legitimately changes shape mid-history.
⚠️ **Unmeasured here: `legacy_match` and `series_maps` are not MySQL tables** (0 hits schema-wide,
2026-08-31, positive control returns 3). Those two row counts could not be re-verified from the data
server and are carried forward as recorded on 2026-08-18.

✅ **The S9 scores that exist are VERIFIED against an independent source** — the scorebot embed vs the
published workbook, joined on date + team-pair + **map**, points unit only: **14 comparable, 14 agree, 0
disagree**. Two traps when redoing this: filter on `score_unit` (83 of 97 rows are `points`, the rest are
Bo3 map-wins), and key the join on **map** — two maps in one day is normal, and without it you fabricate a
flipped winner. A wrong `GROUP BY` key fakes a refutation here; see also the `team_score` derivation trap
above.

📌 S9's loss is front-loaded: first three match dates 8/30 missing (27%), rest of season 3/67 (4%), last
four weeks zero. Related: `s9-stats-repair-shape` (in `ENGINE_BUG_POSTMORTEMS.md` at the KTP project root).

## An empty `ktp_grenade_entity_events` window is a MATCH gate, not a broken producer

`ktpValidateGrenadeEntityPayload` lists `matchid` among its hard-required fields — missing or empty
and the event is dropped before any insert is attempted. So that table **cannot** hold a row without
a match, and an empty result outside match hours is the design rather than a dead emitter.

🔑 **The discriminating control is the sibling family, because it proves "no match" is representable
at all:** `ktp_damage_events.match_id` is `DEFAULT NULL` and its `half` carries
`COMMENT '0=no match context'` — that family does record no-match hits. One gated family beside one
ungated family is what separates a gate from a failure; the grenade table alone cannot tell you which
you are looking at.

## Frag-path stats stop below the server's `MinPlayers` — an empty stat window is not a broken emitter

Handlers throughout `HLstats_EventHandlers.plib` open with
`num_trackable_players < minplayers` and return early, so on a quiet server the frag path records
nothing and reports nothing anywhere.

⚠️ **The threshold is per-server config, not a constant** — `MinPlayers` from the server's config,
which `hlstats.pl` defaults to 6 only when a server has no row of its own. **Read that server's value
before drawing any conclusion from a quiet window**; a remembered number is the wrong test.

## One game can be TWO `match_id`s, each labelled half 1 — and roster identity alone cannot pair them

**2026-09-10: 169 `match_id`s between 2026-01-01 and 2026-06-01 carry a single half row against 1,095
carrying two. Only 13 of those 169 are split games — 26 ids.** ⛔ **Do not read the orphan count as a
split count.** When teams change server at halftime the producer opens a new `match_id` and labels the
second half **1** again, so both pieces look like a match that never finished.

🔑 **The pairing test is FOUR filters, and roster identity is only one of them.** Applied to the same
window, on their own: proximity nominates several partners for one orphan, and roster identity is not
discriminating either.

- **Same map.** 99 pairs of back-to-back *complete* two-half games within 6h score Jaccard ≥ 0.80 on
  roster — the same twelve people play again — and **only 1 of the 99 shares a map**. Two games change
  map; two halves of one game cannot. Independent corroboration: all 15 multi-game S9 fixtures in
  `ktp.legacy_match_game` are Bo2/Bo3 and **every one changes map between games.**
- **Both pieces are played halves.** A half row on the 1,095 complete matches is 18–23 min in 1,989 of
  2,064 rows. Anything under ~10 min or under ~50 frags is an aborted start, not a half — and aborts
  cluster around real ones, which is where the multiple-candidate problem comes from.
- **Gap ≤ 15 min.** Measured halftime on the same 1,095: ≤ 8 min in 1,007 of 1,019.
- **Roster Jaccard ≥ 0.80.** On the candidate set that survives the three filters above, the scores are
  ten at 1.000, three at 0.846 and one at 0.000 — **a chasm, so any threshold from 0.01 to 0.84 gives
  the same 13 pairs.** Do not tune it.

⚠️ **A killer-only roster misses a player who never fragged; the maximal roster can DEFEAT a true
pair.** Union killers and victims. Adding `ChangeRole`/`ChangeTeam` catches 158 further player-match
pairs the frag union misses, but it also admits a late-joining spectator who picked a class — on
`1771556745-NY5` + `1771558339-KTP4` that drags a genuine pair from Jaccard **1.000 down to 0.750**.
➡️ **Score both roster views and take the better; never only the wide one.**

⚠️ **`end_time` is NULL on 58 of the 169**, so a duration computed as `end_time - start_time` renders a
fully-played half as **0 minutes**. And `max(eventTime)` is not a safe substitute: **14 orphans carry
frags under the same id up to 289 hours later** (stale `_ktp_mid` localinfo). Bound the window to the
first contiguous frag block — a gap ≥ 30 min ends it.

⚠️ **A shared `1.3-NNNN` legacy stem is NOT evidence of a pairing.** `1.3-5273-ATL3` and
`1.3-5273-NY1` share a stem across different maps 60 days apart at Jaccard 0.000. Of 10 stems carried
on more than one id, one is a real pair.

🔻 **The producer behaviour is NOT fixed.** Three more split pairs after the S9 window — 2026-07-15
(DEN2→CHI1), 2026-08-10 (NY1→ATL1), 2026-08-13 (NY1→DEN1) — each 12/12 identical frag rosters, ~20 min
halves, 2–5 min gaps. **Any future season repair inherits this.**
## Two `hlstats_Servers` rows are not instances, and neither is safe to tidy away

*(Relocated from the project `TODO.md` 2026-09-10, where they were the only copy.)*

⛔ **serverId 25 is `KTPSCRIM - Chicago 5` :27019 — an instance DELETED 2026-07-13 — and it is NOT
safe to delete.** It still owns **2,153** `hlstats_Events_Frags` rows, newest **2026-03-17** (control:
serverId 21 holds 56,203). **It is inert, not orphaned: removing the row orphans real history.** Leave
it, and do not let the table's row count read as drift against the instance count — `hlstats_Servers`
holds every live instance plus the non-instance rows this section describes (this one and serverId 99
below), so a row count over it is not an instance census.

⛔ **serverId 99 · `0.0.0.0` · `0` · `'LEGACY - S9 reconstructed from demos'`** holds the S9 demo
reconstruction: **7,878** frags / **3,915** PlayerActions / **11,435** TeamBonuses across 13 matches.

🔑 **Why a row at `0.0.0.0:0` can never receive live traffic — read in the code, not asserted:**
`hlstats.pl` builds an `address:port → serverId` map for routing inbound log packets, so that address
yields a key **no real packet source can match**. Adding the row opens no socket and makes no
connection.

⚠️ **Its rollback `DELETE FROM hlstats_Servers WHERE serverId = 99;` is safe ONLY while the row owns no
event rows.** It now owns many, so deleting it orphans real history — exactly the serverId 25 trap
above. **That is why the row was created *before* promotion, not after.**

⚠️ Adding 99 moved the table's row count by one (it does not track the instance count — see above),
which is why a positive control that quoted a fixed `hlstats_Servers` row count earlier in this file
was already stale by the time it was written. Never quote a fixed number as a control here; check by
`serverId` instead.

## Capture authorization is PER-STREAM, and a sequence gap is charged to the stream that lost the line

⛔ **The wording that circulates in the operator runbook — *"lost and gaps 0 or close to it = OK"* — is
wrong twice over, and the runbook is in no repo we hold, so nothing we can grep will ever show it
corrected.** Carried here because this was the only prose home it had.

🔑 **The correct statement:** any non-zero `dropped` / `daemon_rejected` / `correlation_failure_count`
fails **that one stream**; the match still publishes every other stream that reconciles. **There is no
"close to it"** — there is no loss tolerance, by design.

🔑 **From schema 24, `sequence_gap_count` and `duplicate_or_reordered_count` are PER-STREAM, like every
other counter in the row.** The producer numbers each stream from its own sequence (`g_kscTypeSequence`
in `ktp_stats_capture.inc`), and `ktpObserveCaptureMarker` keeps a per-type `{first, last, gaps,
duplicate_or_reordered}` slot that `doEvent_KTPCaptureHealth` writes into that type's row. So one half's
rows carry DIFFERENT gap values (measured read-only on the live table: schema-24 halves with any gap carry
several distinct values; a schema-23 half carries one). ➡️ **A lost line shows up as BOTH a gap and an
`emitted − daemon_received` shortfall on the same row.** Only a gap that row's own shortfall cannot
explain is new evidence, and it fails that stream alone. A shortfall with a SMALLER gap is tail loss (a
line lost after the last one received opens no hole), so compare with a clipped residual, never equality.
⚠️ **Schema 22/23 rows are the exception, and they are still in the table:** those producers shared one
sequence across all streams, so the daemon wrote one half-wide value into every row and a gap read
non-zero even on a stream that emitted nothing. For those halves only the residual left after every
stream's shortfall is a match-level failure. ⛔ **Do not read a schema-24 half with that half-wide rule**
— a sibling's shortfall absorbs another stream's unexplained gap, so the gap goes unseen.
⚠️ A few schema-23 halves from mid-September, written after the per-type daemon shipped but before the
per-type producer did, carry differing values too: per-type slots counting a SHARED sequence, so each
"gap" counts the other streams' lines in between. That is not a loss signal at all.

⚠️ **The unit of authorization is one stream across every observed half, never per-half** — consumers
query a stream for the whole match, so a per-half verdict publishes a partial aggregate with nothing
marking it partial.

## Three things that have to hold before a restricted weapon's zero means the restriction works

*(Measured 2026-09-25 on the live database, read-only. Relocated from the project `TODO.md`, which
was the only copy.)*

⚠️ **`eventTime` is server-local, not UTC.** MySQL runs `time_zone = SYSTEM` on an
`America/New_York` box, and the newest `hlstats_Events_Frags` row carries `eventTime` equal to
`FROM_UNIXTIME(event_epoch)` to the second — the two clocks agree because both are local. A
UTC-framed window is therefore off by the current offset, and it drops the end of the evening, which
is when matches are played.

⚠️ **Demo promotion writes frags BACKWARDS in time, so a moved `MAX(eventTime)` is not a new leak.**
serverId 99's S9 reconstruction (see the section above) inserts rows dated to when the demo was
played, not when it was promoted, so a restricted weapon can gain history behind a sweep that already
ran. `bazooka` acquired early-season rows after an archive had recorded none. Check `serverId` and
`match_id` before reading a maximum that moved as live play.

⛔ **Some restricted codes have never scored here at all, so a zero on them is not a measurement.**
`30cal`, `fg42` and `bren` sit in `hlstats_Weapons` with no kills all-time, and `fg42s` is not a `dod`
code in that table at all — against a `bar` control that is one of the largest counters in it. A zero
on those cannot tell enforcement apart from a code the data has never carried, so pair every
restricted-weapon query with a control that must return rows.

⚠️ **And `hlstats_Weapons.kills` is not a safe control by itself** — it reads zero for `bazooka` while
serverId 99 owns real `hlstats_Events_Frags` rows for it. The dictionary counter is maintained by the
daemon; promoted rows were inserted underneath it. Count the event table, not the dictionary.

## Pre-2026-09-15 07:00 UTC accuracy is a LOWER BOUND, not a measurement

*(Relocated from the project `TODO.md`, which was the only copy, so the fact would not be lost when
that item was archived.)*

A buggy weapon-fire flush walk both duplicated and DROPPED shots before it was repaired on
2026-09-15. The repair removes duplicate copies only — the shots the walk never sent were never
written anywhere, and are unrecoverable. Shots are an accuracy denominator, so pre-boundary rows
undercount shots per player, unevenly, which inflates the accuracy computed from them.

➡️ Any accuracy work must either start after 2026-09-15 07:00 UTC, or treat earlier rows as a lower
bound rather than a measurement — comparing a pre-boundary accuracy figure against a post-boundary
one silently compares two different quantities.

## HUD-observer `match_end` rosters are TRUNCATED before ~2026-09-30 — 745 of 785 matches, and no build fixes them retroactively

⛔ **This is not `KTP_MATCH_END`.** That is KTPMatchHandler's log event and is documented above. This is
the `reason` field on a `player_stats_summary` event in the HUD observer's own corpus
(`/opt/hud-observer/matches/<matchid>/events.jsonl` on the data server). **A grep for `match_end` finds
the KTPMatchHandler one and reads as though this is already covered.** Two different things, one name.

**The defect:** up to KTPHudObserver 2.9.1 the `match_end` roster was truncated — it carried fewer
players than the match actually had. `half_end` was intact throughout. Fixed by the upstream author in
**2.9.3** (`md5 3d2e705e`), which he deployed himself; verified **24/24** with zero instances on 2.9.1.

📊 **Measured 2026-10-03, and the canary window is a clean A/B because only NY1 had the fix:**

| window | matches with `match_end` | whole | truncated | whole |
|---|---|---|---|---|
| pre-canary, all on 2.9.1 | 785 | 40 | 745 | **5%** |
| canary window, **NY1** on 2.9.3 | 21 | 21 | 0 | **100%** |
| canary window, **not NY1** (control, still 2.9.1) | 52 | 1 | 51 | **2%** |
| after the fleet deploy (≥ 2026-09-30) | 43 | 40 | 3 | **93%** |

🔑 **Same calendar days, same play, 100% against 2% — the fix is isolated, not inferred.**

➡️ **WHAT THIS MEANS FOR A QUERY: anything computed from a HUD-observer `match_end` roster before
~2026-09-30 is reading a partial board, and that is permanent.** Use `half_end` for that era — it is
intact, and the plugin's own `half_end` is already the gate this file recommends elsewhere for the
score figures.

⚠️ **The 3 post-deploy residuals are probably NOT truncation.** The completeness test is
`match_end >= max(half_end)`, and a player who disconnects between the last half and match end
legitimately lowers the count; 13→12 twice fits that exactly. One case (`1790728388-NY5`, 12→9) does
not fit as neatly — re-read it before concluding either way, and do not re-open the truncation finding
on the strength of these three.

⚠️ **PROBE TRAP, kept because it returns a reassuring zero.** The corpus is
`matches/<matchid>/events.jsonl`; **`matches/*.json` matches nothing** — those 1,200-odd entries are
directories. A first run of this measurement returned 0 whole / 0 truncated across every bucket, which
reads as *"no truncation found"*. It was caught only because **the positive control returned 0 too**.
➡️ Carry controls: corpus size > 0, distinct event names in one file > 1, and a fake event name = 0.

⚠️ **And `match_end` is a `reason`, not an event name.** `grep '"event":"match_end"'` returns 0 of
every file and reads as *"we never receive it"*. Grep the string you actually want, never the
remembered spelling.

## Kill, shot, accuracy and grenade-throw counts are not like-for-like across 2026-10-02/03 and 2026-10-05

Three KTPMatchHandler/stats_logging changes altered WHICH events count, not how they register, so a per-match or
per-player comparison that spans them compares two different quantities.

| Change | Effect on counts | Live from (03:00 ET restart) |
|---|---|---|
| `afraznein/KTPMatchHandler`#47 (0.10.176) | go-live moves to the real round start (`RoundState=1`); kills and shots in the post-restart countdown stop counting | NY 27015: 2026-10-02 (canary). Other 23 instances: 2026-10-03 |
| `afraznein/KTPMatchHandler`#48 (0.10.176) | the freeze-time stats pause works for the first time (`register_message` was inert in extension mode, now `register_event`); freeze-time events stop counting | same as #47 |
| `afraznein/KTPMatchHandler`#49 (0.10.177) + `afraznein/KTPAMXX`#153 (`stats_logging` 1.26.3) | `.restarthalf` go-live follows the same rule; a respawn's grenade-count reset stops counting as a throw | all 24: 2026-10-05 |

➡️ **Tell a match's regime by its start time against these dates**, per instance: before its 03:00 ET swap it is the old
regime, after it the new one. NY 27015 is one day ahead of the rest for #47/#48. A match straddling a swap ran one build
throughout, since plugins only change at the nightly restart.

➡️ **Compare within a regime, or label the boundary.** Expect lower kill and shot totals after the changes, and fewer grenade
throws after 2026-10-05; that is the rule changing, not play. This is a different boundary from the 2026-09-15 accuracy
lower bound above, and the two stack for anything older.

## Several `hlstats_PlayerNames` rows for one SteamID is a RENAME history, not evidence of a shared account

⚠️ Weigh the rows by `numuses` and `connection_time` before concluding several people use it: one dominant name plus a few 1–2-session names is one person renaming, while several comparable-weight names is the pattern worth asking about. `hlstats_Players.lastName` is only the most recent name, so it says nothing about who else used the account. Reading a bare name count as "a shared account" nearly drove an admin-flag removal off a single user's own account.

## `KTP_*_CLOCK_DROP` journal lines are RATE-LIMITED and the token is INTERPOLATED — the count is not a refused-row count, and the source grep is a false zero

*(Both halves measured 2026-10-09 while sizing the flag-state clock refusals.)*

🔴 **`ktpWarnProducerClock` prints the first occurrence and then one line per thousand** —
`return if ($count != 1 && ($count % 1000) != 0)`, keyed on server plus marker plus reason. ✅ **So the
ZERO direction of a journal count is sound** (the first occurrence always prints), ⛔ **but a non-zero
count understates the population by up to a thousandfold and must never be read as a size.** The
counter lives in process memory and every daemon restart resets it, so the same thousand refusals
split across a restart print twice and still are not a count.

⚠️ **And the event token never appears in the source.** It is built as `"KTP_".uc($marker)."_CLOCK_DROP"`,
so grepping `scripts/hlstats.pl` for `KTP_FLAG_STATE_CLOCK_DROP` returns **zero** while the journal
carries it at run time — the literal only exists in `CHANGELOG.md`. ➡️ **Grep the format string, not
the rendered token**, or an emitter you are reading reads as absent.

🔑 **The capture-health counter is not a fallback for the missing size, either.**
`ktpRejectCaptureMarker` returns early unless `$g_ktpCaptureSequences` already holds the
`(server, matchid, half)` key, so for a matchid whose manifest was never observed the
`rejected{<marker>}` counter cannot increment and the rate-limited journal line is the only record
that anything was refused.

## A verify leg keyed on `grep -c '<marker> dropped'` cannot mean what it says — three reasons, and the fix is `rejection_reasons`

*(Derived from `origin/main` 2026-10-30, after a deploy leg written as “`grep -c 'Move census dropped'`
stays 0” read **1**, and the 1 turned out to be a different failure from the one the leg was written
for — the right number with the wrong cause.)*

🔴 **The phrase is a CATCH-ALL.** `Move census dropped` is returned from **13** sites in
`scripts/hlstats.pl` under **10** distinct message shapes, spanning three unrelated stages: manifest
capability (`manifest does not carry the move capability`, `no accepted manifest carrying the move
capability`), clock and match context (`$clock_error`, e.g. the event-time interval count built in
`ktpResolveValidatedProducerEventContext`), and field validation (`invalid buckets`,
`invalid bucket_width`, `missing $field`, `$field has N buckets, expected M`, `non-numeric $field`,
`$field is <len>`, `invalid game_time`). ⛔ **So a count over the phrase cannot distinguish a schema
regression from a correlation-window miss**, and a leg that reads 1 gets dismissed as the known case
while the real one goes unread. ➡️ **Key on the REASON** — the bucket-count shape is
`buckets, expected`. The same holds for every `<marker> dropped:` family here, not just move.

🔴 **AND THE JOURNAL COPY IS GATED ON `DebugLevel`, WHICH IS THE PART THAT MAKES A ZERO WORTHLESS.**
`$ev_status` reaches the log through `printEvent` (`HLstats.plib`), which prints **only when
`$g_debug > 0`** in UDP mode — and `$g_debug` is the `DebugLevel` config directive. ⚠️ **So a
quietened daemon answers 0 to any such grep, forever, with nothing anywhere saying the question was
not asked.** This file's own `printAlarm` comment states the general case — *“every detector routed
through it goes silent the day someone quietens the daemon”* — and `KTP_CAPTURE_STREAM_SILENT` uses
`printAlarm` for exactly that reason. **The `dropped` reasons do not.**
⛔ **And `force_output` does not rescue them.** `scripts/selftest-alarm-audibility.pl` — the
`Alarms stay audible at DebugLevel 0` leg of `corpus-regression` — states the mechanism: the gate's
second clause needs `$g_stdin == 1`, the daemon reads UDP so `$g_stdin` is always 0, and
*“live config happens to carry DebugLevel 1, so the detectors work today by coincidence.”*
🔑 **A journal grep for a `dropped` reason therefore rests on a coincidence, not on a contract**,
which is reason enough not to build a deploy leg on one.

✅ **THE DURABLE HOME IS `ktp_capture_health.rejection_reasons`, and it is `DebugLevel`-independent.**
`ktpRejectCaptureMarker` → `ktpNoteRejectReason` → `ktpFormatRejectReasons` writes
`reason=count;reason=count` per `(match, half, event_type)`, which is also what the hourly
`capture-half-reasonless` alert leg reads. ➡️ **Write the leg against that column** — match the
reason, not the phrase — and keep the phrase count beside it as a **denominator**, never as a second
expectation: a non-zero catch-all with a zero bucket count is the honest reading *“something else
dropped”*, and it is invisible if only one number is reported.

⚠️ **Three bounds on that column, so a zero there is not unconditional either.**
`ktpRejectCaptureMarker` **returns early unless the `(server, matchid, half)` manifest was already
observed**, so a rejection on an unmanifested context reaches neither the column nor the counter —
the same blind spot the `KTP_*_CLOCK_DROP` section above records. Distinct reasons per marker are
capped by `$KTP_REJECT_REASON_MAX_DISTINCT` and the overflow folds into `other`. And
`ktpFormatRejectReasons` stops at a byte budget, dropping the least frequent reasons first — so a
rare reason can be squeezed out by a flood of a common one. ⛔ **None of these is a reason to go back
to the journal grep**; they are what a leg has to say about itself.

⚠️ **And whichever side you read, `grep -c` RETURNING 0 EXITS 1.** That is not hypothetical here: it
is what stopped a daemon swap halfway on 2026-10-24, after the file was installed and before the
restart. ⛔ **Never put one in a `&&` chain or under `set -e`**, and ⛔ never write
`grep -c X f || echo 0` — that appends a **second** line. `$(grep -c X f || true)` is the form that
captures the zero.

## `ktp_objective_attempt_events` is the table (not `ktp_objective_attempts`), and `progress IS NULL` is not uniquely the no-capture-area guard

*(Pinned 2026-10-10 from the CP-index-abort work; migration 022 created the table, migration 032 added `progress`.)*

⛔ **There is no `ktp_objective_attempts` table.** A query against that name fails with MySQL 1054 on
**stderr** and returns an empty set, which reads exactly like *"no attempts were recorded"* — the same
shape as the `hlstats_Events_PlayerActions.half` trap above. **Never suppress stderr on that call.**

⚠️ **`progress` is a nullable `TINYINT UNSIGNED` and NULL has at least two causes.** The producer's
`-1` sentinel is stored as NULL by `ktpNonNegOrNull`, and the producer emits `-1` both from its
no-capture-area guard **and** from the ordinary `timetocap <= 0.0` branch, while migration 032's own
column comment adds a third cause: a producer predating wave 1. ➡️ **So the EXISTENCE of the row is
the discriminator and a NULL `progress` is corroboration, never the other way round** — a
`stop_reason = 'context_reset'` row that exists at all is what proves a boundary abort was converted
into a stored row rather than erasing it.

🔑 **The sentinel is NOT uniform across the capture streams, so do not carry `-1` between them.**
`break_context`'s `time_remaining` is validated as `^\d+(?:\.\d+)?$`, so a negative there is refused:
it stores NULL **and** emits `KTP_BAD_PROPERTY`, which is a different observable from a NULL that
arrived quietly through `ktpNonNegOrNull`.

## A `frag_context` no-row can be a WEAPON DISAGREEMENT rather than a dropped line — and the alias map cannot fix it

*(Measured 2026-10-07 across three Lane B runs, pairing every non-sentinel marker to the engine kill line for the same killer and victim.)*

🔑 **The DODX Damage hook reads the attacker's CURRENTLY HELD weapon, so the marker can name a
different weapon from the one the stock kill line records** — observed producer `mp44` and `mp40`
against engine `kar`, and producer `bar` against `garandbutt`. The weapon clause in the frag-context
`UPDATE` filters on the producer's name, so the join finds nothing and the row is reported as having no
match.

⛔ **This is not two names for one weapon, so `%fc_stock_weapon_alias` is the wrong direction.** That
map carries documented one-way aliases (`garandbutt` → `garand` and so on) and there is no alias
relation between `mp44` and `kar`; the broad weapon fallback that would reach it is refused in that
map's own comment because it can steal an unrelated frag after a loss. ⚠️ **The unresolved-slot case
has an escape and this one does not** — the handler already drops the weapon clause for the `mortar`
value the hook yields when it has no weapon, while a resolved-but-WRONG weapon looks valid.

➡️ **Tell the two apart rather than assuming transport loss:**
`KTPInfrastructure`'s `tests/e2e_stats/log_invariants.py` `frag_context_weapon_disagreements()` pairs a
marker only to a kill within ten seconds BEFORE it (the producer buffers, so the kill always leads) and
reports more than one candidate as ambiguous instead of guessing. ⚠️ **A naive pairing fails the
negative control:** a staged diagnostic kill's `amerknife` markers have no engine kill line anywhere
near them by design.

🔻 **UPDATED 2026-10-23 — a producer fix shipped and this trap SURVIVED it, which is
the half a reader is most likely to get wrong.** `KTPAMXX`#176 changed the death branch in
`modules/dod/dodx/usermsg.cpp` to take the weapon the ENGINE resolved from its own logname instead
of the attacker's currently held one, and it is fielded (dodx 2.7.33.6004, swapped 2026-10-22).
⛔ **It does not remove this case.** The fix only reaches a death the Damage hook reports
SECOND; when that hook reports FIRST it suppresses `DeathMsg`, there is no record for it to
consume, and the held weapon still goes out. ⚠️ **So keep reading a `frag_context` no-row
as a possible weapon disagreement even on a post-#176 build** — the opposite conclusion sends
you back to hunting transport loss, which is what this section exists to prevent.

📏 **Measured on two scheduled `Lane B Stats E2E` runs on `main` that built the SAME
`KTPAMXX` commit** — `dd102750f66fbdcc5b73cca980aa516013bbab08`, which is #176's own merge,
read from each run's `bundle-provenance.md` rather than inferred from a date. Run `39767223136`
(10-22) was green with no disagreement row and 3 of 3 expected no-row diagnostics; run
`39942244416` (10-23) was red with one row — producer `scopedkar` against engine `k43`,
`candidate_kills` 1 — and 4 observed against 3 expected, cascading into `frag_context_claimed`,
`frag_producer_clocks`, `capture_health` and `v5_match_report`.

➡️ **Judge the weapon half by the counter, never by a green run.** Assert
`frag_context_weapon_disagreements` is empty over a run with a non-zero paired-kill denominator.
Of the twelve scheduled runs from 10-12 to 10-23, five were red (10-14, 10-15, 10-17, 10-20,
10-23) and only 10-20 and 10-23 have been read for a disagreement row — so one green run is a
coin the un-fixed build also wins, and the other three reds are unattributed rather than known to
be this. ⚠️ **And read the weapon pair off that field, not by grepping the capture log
for weapon names:** `thompson` and `garand` occur 122 times in the red run's log as ordinary
frags, so a scan finds a plausible pair that is not the disagreement.

## A newly added action code resolves WITHOUT a daemon restart — measured, because the opposite was assumed and it cost a deploy ask

Adding a row to `hlstats_Actions` does **not** require restarting `hlstatsx.service` before the
daemon will resolve that code. The belief that it does produced a deploy ask for a restart that
was never needed.

**Measured 2026-10-24 on the `voice_*` codes**, which were the ones under discussion: 122
`voice_%` rows existed in `hlstats_Events_PlayerActions` from 2026-10-18 onward, spanning
2026-10-22 16:00:05 to 2026-10-24 13:02:45 — and **84 of them precede** the then-latest
`hlstatsx.service` restart (`ActiveEnterTimestamp` 2026-10-23 08:17:21 EDT). Lines were
resolving before any restart, so *"every `voice_*` line is dropped as `Unresolved action` until
one quiet-window restart"* cannot be true.

⚠️ **Escape the underscore.** `_` is a `LIKE` wildcard, so `LIKE 'voice_%'` also matches
`voiceX…`. Every figure above was taken with it escaped; an unescaped probe inflates the count
and is the easiest way to get a wrong answer here.

**Controls, which are what make 122 a measurement:** 27 `voice_` codes defined in
`hlstats_Actions` against a nonsense action pattern at 0, and 749 actions total — so the probe
could distinguish a real population from an empty one.

⛔ **What this does not say:** nothing here establishes that a restart is never relevant to any
daemon-side cache. The claim is scoped to action-code resolution, which is what the deploy ask
was about. If a future code appears not to resolve, re-derive against the restart timestamp the
same way — compare event rows *before* the restart against rows after — rather than assuming
a restart is the remedy.

## A lost kill line cannot be re-sent — the `frag_context` marker rebuilds the kill

The engine's `killed` line has no sequence number, so a lost one opens no gap and a re-send cannot repair it.
The kill's `frag_context` marker is sequenced: when it finds no frag row, the daemon holds it briefly and then
rebuilds the kill from it (`ktpRecoverLostFrag`, logged as `KTP_FRAG_RECOVERED`), or logs why it refused.

- A rebuilt row's `eventTime` is the producer's `event_epoch`, not the receipt time, and nothing in the
  table marks it as rebuilt. Only the journal line does.
- `KTP_FRAG_RECOVERY_CONFLICT` means the late kill line then named a different killer. The rebuilt kill is
  kept and the line is not stored; the journal names both killers.

## A hand-signal press with a NULL `match_id` is stored, and the migration-048 verify query cannot see it

`signal_*` presses (migration 048) are written to `hlstats_Events_PlayerActions` even when the
daemon could not tag them with a match. The verify query in `sql/migrate_048_hand_signal_actions.sql`
filters `pa.match_id IS NOT NULL`, so those presses are missing from its result, and a 0 there can mean
"pressed, but untagged". Count `match_id IS NULL` separately before reading it. The nightly
voice-taunt report in `KTPInfrastructure` (`scripts/voice_taunts.py`) does count them, by attaching an
untagged press to the half running on its server at that time. Its comment puts them at about 9% of
in-half presses. Presses outside every half are not in that report either.

## A `tgt_shift` figure pooled across the estimator A/B is a mixture — split it on `rw_flags` bit 5

`ktp_shot_events.tgt_shift` (migration 050) is how far the shooter's rewind moved the victim. While the
`sv_unlag_estimator` A/B runs, some instances rewind with the estimator on and some with it off, so any
`tgt_shift` statistic over a window that spans both arms blends two treatments. Split by arm per shot with
`rw_flags & 32` (bit 5, estimator on; NULL `rw_flags` means no rewind record), never by an instance list,
because the arms move between periods. The external "Result 6" analysis in the coordination repo
(`research/netcode-player-settings/`: a shift of 0.11 units per ms of shooter ping, and 28% of hits from
shooters over 130 ms shifting at least a body width) pools both arms. Its query selects `server_id` and
`rw_flags` but its analysis script reads neither, so split it by arm before citing either figure.

## Two shot columns that read wrong across a deploy: `frame_gap` and `rw_flags` bit 7

- `ktp_shot_events.frame_gap` (migration 058) is how late the server frame that ran the shot was, in
  microseconds. NULL means no rewind record, or a producer or engine that does not send it, never "on time".
- `rw_flags & 128` is set while `sv_unlag_percmd` is on. A 0 there also means a dodx that masked the bit, so
  it proves "off" only for halves played on a dodx that passes it. Split a pooled figure on it, as on bit 5.

## `weaponstats` score is a cross-check, not a source

The per-player score that `weaponstats` lines carry (accumulated into `ktp_match_stats.score` at match end)
used to miss objective points scored while holding a weapon the player had not fired, because dodx
returned no weapon row without shots. `afraznein/KTPAMXX`#188 fixed that, fielded at the 2026-11-09
nightly. Matches before then are short on roughly one player-half in twelve, and a small over-count
remains in both periods with no known cause. Ruled: `scoreboard_reconcile.py` and `ktp-stats-export.py`
keep deriving objective points themselves and do not read the stored `score`. Use it only to cross-check
against the last `KTP_SCORE_EVENT` total.
