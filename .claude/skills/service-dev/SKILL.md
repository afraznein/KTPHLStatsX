---
name: service-dev
description: Use BEFORE modifying or deploying KTPHLStatsX — fork-discipline boundary (KTP delta only, never refactor upstream), the match-context staleness landmine, the accumulator flush-gate pattern, and the data-server deploy/verify checklist.
---

# KTPHLStatsX Development

Perl HLStatsX:CE fork running as a single daemon on the data server,
consuming UDP log lines from all ~24 fleet game-server instances and writing
to MySQL `hlstatsx`. It is the sole place that tags kills/deaths/objective
events with a `match_id`, separating warmup noise from official match stats.

## Hard safety rules
- **Never restart any game server without explicit operator permission in the
  current conversation** — this repo doesn't run on game servers, but fixes
  here are frequently paired with a KTPMatchHandler change, and that side
  compiles to `.amxx` staged as `.new` for the 03:00 ET nightly swap. Don't
  short-circuit that with a manual restart.
- **The `hlstatsx` daemon itself is a single process serving the whole
  fleet.** `sudo systemctl restart hlstatsx` drops every server's stat
  tagging until it reconnects — treat it with the same respect as a game
  server restart: don't run it without the operator's go-ahead in this
  conversation, even mid-edit.
- Run the `ktp-code-review` agent before staging any nontrivial change,
  especially anything touching `recordEvent`'s match-id gate or the
  accumulator/flush housekeeping loop — both are hot path for every event
  from every instance.
- Comments: short, why-not-what, no ticket/finding IDs (translate review
  findings into plain statements), never delete a tripwire fact while
  trimming prose.

## Fork discipline — read this before touching anything
This is HLStatsX:CE with a KTP delta grafted on, not a from-scratch daemon.
- `scripts/hlstats.pl` — **the KTP-authoritative file.** All KTP-specific
  logic (`doEvent_KTPMatchStart`, `doEvent_KTPHalfEnd`, `doEvent_KTPMatchEnd`,
  `recordEvent`'s match-id tagging gate, the accumulator flush block) lives
  here.
- `scripts/HLstats_EventHandlers.plib` and `scripts/HLstats.plib` — **upstream
  handlers carrying a grafted KTP delta.** The delta is small and load-bearing:
  per-half tagging, `ktpTrackMatchPlayer`, the accumulator increments, the
  unresolved-action report, and `execNonQuery`'s affected-row return. Deploying
  an upstream copy over either file removes those without erroring. Touch them
  only for KTP-specific parsing that genuinely belongs there; don't refactor or
  "clean up" surrounding upstream logic while you're in there.
- Stay inside the KTP delta. If a fix looks like it wants to restructure
  general HLStatsX behavior, it's almost certainly out of scope — scope the
  fix to the KTP-specific code path instead.
- `scripts/ConfigReaderSimple.pm`, `TRcon.pm`, `BASTARDrcon.pm`,
  `HLstats_Server.pm`, `HLstats_Player.pm`, `HLstats_Game.pm`,
  `HLstats_GameConstants.plib` — **vendored upstream, unmodified** (#68).
  `hlstats.pl` loads them by path and a bare checkout dies without them;
  they exist so this repo's own CI can run the daemon standalone. Confirmed
  byte-identical (md5) to `NomisCZ/hlstatsx-community-edition@0b5af096`.
  Never edit them — replace with a fresh copy from that ref or
  `/opt/hlstatsx/scripts/`, never a patch, or the fork stops being
  rebasable. `deploy.ps1` never stages them; Lane B doesn't read them
  either — `KTPInfrastructure/scripts/assemble_daemon_tree.sh` composes its
  own copies independently.

## Known landmines (don't reintroduce these)

**Match context lifetime: keep every way in and out of it bounded.**
`$g_ktpMatchContext{$s_addr}` is the sole source of `match_id`/`half_num`
tagging for every event `recordEvent` processes. It is set by
`doEvent_KTPMatchStart` and by `ktpRebuildMatchContext`, and cleared by
`doEvent_KTPMatchEnd`/`doEvent_KTPHalfEnd` and by
`ktpExpireIdleMatchContexts`. The expiry is the backstop for a lost end line:
every line carrying `(matchid "<id>")` refreshes `last_seen_at`
(`ktpTouchMatchContext`), and the 30 s housekeeping pass drops a context idle
for `$KTP_CONTEXT_MAX_IDLE` with a `KTP_CONTEXT_EXPIRED` alarm. Two rules:
- Any new code that creates a context must stamp `last_seen_at`. A context
  without one is stamped on the next pass rather than expired, so a missing
  stamp only delays expiry by 30 s, but do not rely on that.
- The rebuild after a restart trusts an open `ktp_matches` row only when it is
  the server's single open row, on the current map, and younger than the same
  ceiling. Loosening any of the three would rebuild a match whose end was lost.
  A rebuilt context stays `rebuilt_unconfirmed` until a line names its match,
  and expires at `$KTP_REBUILT_CONTEXT_DEADLINE` while it is.
- Expiry closes the half's open `ktp_matches` row (`end_status = 'expired'`)
  and writes the match's scores, so the restart precheck, the rebuild and the
  unaggregated scan stop reading an abandoned half as live. A closed half also
  refuses every later producer line for it, so a wrong expiry would cost the
  rest of a live half: `ktpReviveExpiredContext` reopens it on the first
  non-boundary line that names the match again. Keep that path if you touch
  the deadline or the ceiling.
The OT exits that used to skip `KTP_MATCH_END` are fixed upstream: every
KTPMatchHandler teardown now goes through `ktp_match_teardown_notify`, which
logs it unconditionally. What remains is a dropped datagram or a game server
that dies mid-match.

**The three match-boundary lines have one dispatcher.** Both the
plugin-prefixed and the bare branch call `ktpDispatchMatchBoundary`. They used
to carry separate copies that had already drifted (only one printed the debug
lines). Add a field or a boundary there, not in a branch.

**`flushAccumulators()` in the housekeeping loop is time-gated — keep it that
way.** It shares the 30-second interval `flushEventTable()` uses two lines
above (`$g_accum_lastflush`). Ungated, it runs on nearly every outer-loop pass
during a live match, which is the per-frag MySQL round-trip pattern the
accumulators exist to batch away, on the one daemon serving the whole fleet.
The direct calls from shutdown, `.KILL` and pre-aggregation are deliberately
ungated — don't "fix" those.

**Half-number parsing is shared — keep it that way.** `parseHalfNumber()` is
the single parser for the half string, called from both
`doEvent_KTPMatchStart` and `doEvent_KTPHalfEnd`. It used to be copy-pasted
into each, with nothing keeping the copies in step. Change the numbering in
one place or not at all.

**A producer context error must be a hard `return`, never a warn-and-continue.**
These handlers derive a stored `DATETIME` from `event_epoch` and each keeps a
`// 0` default in the INSERT: `doEvent_KTPPosition`, `doEvent_KTPShot`,
`doEvent_KTPMove`, `doEvent_KTPAimVis`, `doEvent_KTPFlagState`. Each resolves
through `ktpResolveValidatedProducerEventContext` and each must `return` on a
non-empty error. `doEvent_KTPFlagState` once warned and fell through to the
receipt-time `$g_ktpMatchContext` branch instead, storing the row at
`FROM_UNIXTIME(0)` under whatever match the daemon held and returning a status
reading `Flag state logged` — so dispatch scored it a success while the journal
carried a warning about that same row. Don't reintroduce a fall-through there.

`ktpWarnProducerClock` is named for the clock but fires on *every* context
error, a missing `ktp_matches` interval included, so read
`KTP_<MARKER>_CLOCK_DROP` as "context unprovable", not "bad clock".

Two things are worth knowing before you test one of these. None of the others
can reach a receipt-time fallback: position, shot and move have one that the
dispatch gate makes unreachable — `ktpCaptureManifestAuthorizes` routes through
`ktpCaptureContextKey`, so the handler cannot be entered without a valid matchid
and half — and aim_vis has no such branch at all, it hard-returns. So a context
test against any of them proves nothing about a fall-through. `flag_state` has
no dispatch gate: its event type is absent from that sub's permitted pattern,
and from the per-event capability bits, even though `flag_state` is a *required*
manifest capability on every supported schema. And a context failure during
`KTP_ROUND_FREEZE` is refused by the receipt-time gate for its own unrelated
reason, which is why the freeze-time cases in `scripts/selftest-round-state.pl`
stayed green over the defect — test these inside a live round.

Counting the `// 0` sites needs an alternation. The expression has three
spellings and a grep for the plain one finds neither of the others:

```
grep -cE '(\$event_epoch|->\{event_epoch\}|event_epoch"\})\s*//\s*0' scripts/hlstats.pl
```

**An unresolved action is discarded, and upstream discards it silently.** The
generic trigger dispatcher probes both action shapes, so a definition that is
deliberately PlayerAction-disabled (`assist`) must still be allowed to reject
that leg without being reported. A genuinely absent definition must stay loud:
that silence cost the Philly 2026 LAN every objective capture of the weekend,
because `hlstats_Actions` had never been seeded and nothing said so. Keep both
`ktpWarnUnresolvedAction` and the `ktpAssertActionsSeeded` startup check.

**`getProperties` carries two independent regex fixes and one harness that only
covers one of them.** The value branch must be `.*?` so `(matchid "")` matches
at all — with `.+?` the lazy match runs on to the next quote pair and returns
the rest of the line as the value, minting a phantom match id that propagates
into every table keyed on it, with nothing erroring. The key branch must be
`[^\s()]+` so a bare boolean key does not swallow the following property's
paren. `scripts/selftest-getproperties.pl` varies the *key* pattern only, so it
proves the second fix and would stay green if the first were reverted — assert
the value branch by hand when you touch that line.

## Upstream event dependencies
This daemon parses log lines it doesn't control the format of:
- `KTP_MATCH_START` / `KTP_HALF_END` / `KTP_MATCH_END` — emitted by
  KTPMatchHandler via `log_message()`. Field order/names changing there
  breaks parsing here silently (regex just won't match — no error).
- Weaponstats / score properties — emitted by DODX (`dodx_set_match_id()`)
  and KTPScoreTracker. Check those repos' CHANGELOGs before assuming a log
  format is stable.
- When you need a KTPMatchHandler-side fix to close a gap found here (like
  the OT match-end asymmetry above), that's a cross-repo change: coordinate
  both sides, don't just patch around it unilaterally in Perl.

## Deploy workflow
Branch from and merge to `main`. `preprod` was retired 2026-10-05; its tip is the tag
`archive/preprod-20261005`.

⚠️ **A fetch cannot settle that:** a plain `git fetch` exits 0 and leaves an already-present
`origin/preprod` resolving, and a stale checkout still carries the pre-retirement instruction. Ask
the remote — `git ls-remote --exit-code --heads origin preprod` exits 2 — and read the branch
guidance from `origin/main`. Detail: § Branches in `CLAUDE.md`.

There's no compile step — this is interpreted Perl. Path is:
1. Bump `VERSION`, add a `CHANGELOG.md` section, update the version line in
   `README.md`.
2. `deploy.ps1` copies `scripts/*.pl`, `*.plib`, `sql/*.sql`, and docs into
   the local staging tree `N:\Nein_\KTP DoD Server\hlstatsx` — this is a
   local staging copy, **not** a push to the data server.
3. Install each changed file on the data server (`<DATA_SERVER_IP>`) with
   `ktp-install`. Never SFTP straight over `/opt/hlstatsx/scripts/`: that leaves
   no deploy-manifest row, and `ktp-install --report` then calls the file
   `DRIFT`. Take the commit and md5 in a checkout, push those bytes to a staging
   path on the box (the SSH pattern is in the root `CLAUDE.md`, which resolves the
   placeholder), then run `ktp-install` there as root:
   ```bash
   git rev-parse origin/main                                # full sha, in a checkout
   git show origin/main:scripts/HLstats.plib | md5sum       # the blob's md5

   md5sum /opt/hlstatsx/scripts/HLstats.plib                # on the box: installed now
   ktp-install --file /root/stage/HLstats.plib --source-repo KTPHLStatsX \
               --commit <full 40-hex sha> --src scripts/HLstats.plib \
               --blob-md5 <the blob's md5> --dest /opt/hlstatsx/scripts/HLstats.plib \
               --expect-md5 <md5 installed now, or - for a new file>
   ```
   It refuses if the staged bytes are not the commit's or the installed file is
   not the one you last saw, and it backs up the outgoing copy. It restarts
   nothing. Install only after step 4 when the change needs a migration.
4. Apply any new `sql/*.sql` migration against the `hlstatsx` database
   *before* the daemon that writes to it. Schema ahead of code is inert; code
   ahead of schema loses data silently, because a write to a column or table
   that does not exist fails inside MySQL and the event is simply gone.
   The same ordering applies across repos: seed `hlstats_Actions` and reload
   here *before* shipping the KTPAMXX plugin that emits those actions.
   ⚠️ `hlstats_Events_Frags` and `hlstats_Events_PlayerActions` are MyISAM, so
   each `ADD COLUMN` is a full rebuild under a write lock. The migrations are
   written one guarded `ALTER` per column for idempotency — combine them per
   table when you apply them, in an idle window.
5. Reload or restart — **only with explicit operator permission in the current
   conversation.** `systemctl kill -s HUP hlstatsx` re-reads the database config
   and the per-game actions cache without dropping ingest, and is enough for a
   seeding or config change. A code change needs `systemctl restart`, which
   drops in-flight UDP: delivery is fire-and-forget, so a restart mid-half
   leaves the rest of that half untagged.
6. Verify: `sudo journalctl -u hlstatsx -f | grep KTP_DEBUG` during a live or
   test match to confirm events are being tagged with the expected
   `match_id`/`half_num`, and check for `SQL_ERROR` lines.
