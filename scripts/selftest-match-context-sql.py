#!/usr/bin/env python3
"""The match-context SQL runs on MySQL, not just in a Perl stub.

    python3 scripts/selftest-match-context-sql.py

selftest-match-context-lifetime.pl and selftest-write-path-recovery.pl stub
doQuery and execNonQuery, so they check what the Perl does with rows and never
whether MySQL accepts the statements. A broken scan returns -1 and reports
nothing, which reads as "no unaggregated matches".

The statements are produced by the shipped subs themselves: a small Perl driver
lifts them from hlstats.pl, runs them against stubs that record the SQL, and
prints it. The shape checks always run. Set KTP_SELFTEST_MYSQL_IMAGE (for
example mysql:8.0) to also run every statement in a throwaway Docker container
against the ktp_* tables from sql/ktp_schema.sql plus migration 056, with one
positive row and a control for each. Fixture ids are invented.
"""
from __future__ import annotations

import os
import re
import subprocess
import time
import unittest
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
SERVER_ID = 42
EXPIRED_AT = 1_800_000_000

PERL_DRIVER = r"""
use strict;
use warnings;
my $DIR = $ARGV[0];
sub slurp { my ($p) = @_; open(my $fh, '<', $p) or die "cannot read $p: $!"; local $/; my $t = <$fh>; $t =~ s/\r//g; return $t; }
my %SRC = ('hlstats.pl' => slurp("$DIR/hlstats.pl"), 'HLstats.plib' => slurp("$DIR/HLstats.plib"));
sub body_of {
    my ($file, $name) = @_;
    my ($body) = ($SRC{$file} =~ /\nsub \Q$name\E\s*\{(.*?)\n\}/s);
    die "could not extract sub $name from $file\n" if (!defined($body));
    return "sub $name {$body\n}\n";
}
sub constant_of {
    my ($name) = @_;
    my ($v) = ($SRC{'hlstats.pl'} =~ /^our \$\Q$name\E\s*=\s*(\d+)\s*;/m);
    die "no constant $name\n" if (!defined($v));
    return $v;
}
our (%g_servers, %g_ktpMatchContext, %g_ktpScoreAccum, %g_ktpContextRebuildDone,
     %g_ktpUnaggregatedReported, %g_ktpExpiredContext, $g_ktpUnaggregatedSeeded, $g_ktp_unaggregated_count,
     $s_addr, $KTP_CONTEXT_MAX_IDLE, $KTP_UNAGGREGATED_LOOKBACK, $KTP_UNAGGREGATED_SETTLE,
     $KTP_REPLAY_REOPEN_MAX_AGE, $KTP_REPLAY_MOVED_START, %g_ktpLastBoundaryAt, $ledger, @emitted, @rows);
$KTP_REPLAY_MOVED_START = constant_of('KTP_REPLAY_MOVED_START');
$KTP_REPLAY_REOPEN_MAX_AGE = constant_of('KTP_REPLAY_REOPEN_MAX_AGE');
$KTP_CONTEXT_MAX_IDLE = constant_of('KTP_CONTEXT_MAX_IDLE');
$KTP_UNAGGREGATED_LOOKBACK = constant_of('KTP_UNAGGREGATED_LOOKBACK');
$KTP_UNAGGREGATED_SETTLE = constant_of('KTP_UNAGGREGATED_SETTLE');
$g_ktpUnaggregatedSeeded = 1;
$g_ktp_unaggregated_count = 0;
$s_addr = 'A';
%g_servers = (A => { id => __SERVER_ID__, map => 'dod_anzio' });
{
    package Rows;
    sub new { my ($c, $r) = @_; return bless({ r => [@$r] }, $c); }
    sub fetchrow_hashref { return shift(@{$_[0]->{r}}); }
    sub fetchrow_array { return $main::ledger ? (1) : (); }
    sub finish { return 1; }
}
sub quoteSQL { my ($v) = @_; $v =~ s/\\/\\\\/g; $v =~ s/'/\\'/g; return $v; }
sub printEvent { return 1; }
sub printAlarm { return 1; }
sub ktpRetryPendingFragMarkers { return 0; }
sub flushEventTable { return 1; }
sub flushAccumulators { return 1; }
my $tag = '';
sub doQuery { push(@emitted, [$tag, $_[0]]); return Rows->new([@rows]); }
sub execNonQuery { push(@emitted, [$tag, $_[0]]); return 1; }
{
    no strict 'vars';
    my $code = body_of('HLstats.plib', 'ktpValidMapName');
    $code .= body_of('hlstats.pl', $_) for qw(ktpRebuildMatchContext ktpReportUnaggregatedMatches
        ktpHalfHasEnded ktpReopenReplayedHalfInterval ktpHalfEndStatus ktpCloseExpiredInterval ktpReviveExpiredContext
        ktpMatchEndStatus ktpDamageExpr doEvent_KTPMatchEnd ktpRefreshLateHeadshots ktpBoundaryEndSql ktpPersistMatchScores);
    eval "$code\n1;" or die "lifted source did not compile: $@";
}
$tag = 'rebuild'; @rows = ();
ktpRebuildMatchContext(1);
$tag = 'scan'; @rows = ();
ktpReportUnaggregatedMatches();
$tag = 'close'; @rows = ();
ktpCloseExpiredInterval('A', 'fx-exp', 1, __EXPIRED_AT__);
$tag = 'revive';
%g_ktpExpiredContext = (A => { match_id => 'fx-exp', half_num => 1 });
ktpReviveExpiredContext(1);
$tag = 'ended'; @rows = ();
ktpHalfHasEnded('fx-moved', __SERVER_ID__, 2);
$tag = 'reopen'; @rows = ({ map_name => 'dod_anzio', start_epoch => 100, end_epoch => 200, now_epoch => 300 });
ktpReopenReplayedHalfInterval('fx-moved', 'dod_anzio', 2, __SERVER_ID__);
$tag = 'remap'; @rows = ({ map_name => 'dod_anzio', start_epoch => 100, end_epoch => 200, now_epoch => 300, end_status => 'forcereset' });
ktpReopenReplayedHalfInterval('fx-remap', 'dod_halle', 1, __SERVER_ID__, 'FROM_UNIXTIME(__EXPIRED_AT__)');
$tag = 'persist'; @rows = ({ player_id => 101 });
%g_ktpScoreAccum = ('fx-done' => { 101 => { 1 => 7 } });
ktpPersistMatchScores('fx-done', 1);
$tag = 'persist_again';
%g_ktpScoreAccum = ('fx-done' => { 101 => { 1 => 5 } });
ktpPersistMatchScores('fx-done', 1);
$tag = 'late';
ktpRefreshLateHeadshots(__SERVER_ID__, 101);
%g_ktpScoreAccum = ();
$ledger = 1;
$tag = 'end_moved'; @rows = ({ half => 1, replay_start => '2027-01-10 01:20:00' });
doEvent_KTPMatchEnd('fx-remap', 'dod_halle');
$tag = 'end_plain'; @rows = ({ half => 1, replay_start => undef });
doEvent_KTPMatchEnd('fx-remap', 'dod_halle');
for my $e (@emitted) { print "-- KTP_STMT $e->[0]\n$e->[1];\n"; }
""".replace("__SERVER_ID__", str(SERVER_ID)).replace("__EXPIRED_AT__", str(EXPIRED_AT))


def lifted_statements():
    r = subprocess.run(["perl", "-", str(HERE)], input=PERL_DRIVER, capture_output=True, text=True)
    if r.returncode != 0:
        raise AssertionError("perl driver failed: " + r.stderr)
    out = {}
    for tag, sql in re.findall(r"^-- KTP_STMT (\w+)\n(.*?);\n(?=-- KTP_STMT |\Z)", r.stdout, re.S | re.M):
        out.setdefault(tag, []).append(sql.strip())
    return out


STMTS = lifted_statements()


class LiftedShape(unittest.TestCase):
    def test_every_path_emitted_its_statements(self):
        self.assertEqual(len(STMTS.get("rebuild", [])), 1)
        self.assertEqual(len(STMTS.get("scan", [])), 1)
        self.assertEqual(len(STMTS.get("close", [])), 2)
        self.assertEqual(len(STMTS.get("revive", [])), 1)
        self.assertEqual(len(STMTS.get("ended", [])), 1)
        self.assertEqual(len(STMTS.get("reopen", [])), 3, "interval read, then its end and its status")
        self.assertEqual(len(STMTS.get("remap", [])), 5, "interval read, end status read, the two writes, then the old score")
        self.assertEqual(len(STMTS.get("persist", [])), 2, "membership read, then the score write")
        self.assertEqual(len(STMTS.get("persist_again", [])), 2)

    def test_no_perl_left_in_any_statement(self):
        for tag, stmts in STMTS.items():
            for sql in stmts:
                self.assertNotRegex(sql, r"\$[A-Za-z_{]|\"\.", f"{tag}: unsubstituted Perl in {sql}")
                self.assertNotIn(";", sql, f"{tag}: one statement each, terminated by the caller")

    def test_the_bounds_are_the_shipped_constants(self):
        self.assertRegex(STMTS["rebuild"][0], r"INTERVAL \d+ SECOND")
        self.assertRegex(STMTS["scan"][0], r"INTERVAL \d+ SECOND\s+AND s\.id IS NULL")

    def test_control_a_missing_sub_fails_the_driver(self):
        bad = PERL_DRIVER.replace("ktpBoundaryEndSql ktpPersistMatchScores",
                                  "ktpBoundaryEndSql ktpNoSuchSubAnywhere")
        self.assertNotEqual(bad, PERL_DRIVER, "the control must actually change the driver")
        r = subprocess.run(["perl", "-", str(HERE)], input=bad, capture_output=True, text=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("could not extract sub ktpNoSuchSubAnywhere", r.stderr)


# ---------------------------------------------------------------- database tests

IMAGE = os.environ.get("KTP_SELFTEST_MYSQL_IMAGE")


def schema_tables():
    text = (ROOT / "sql" / "ktp_schema.sql").read_text(encoding="utf-8")
    out = []
    for name in ("ktp_matches", "ktp_match_players", "ktp_match_stats"):
        m = re.search(r"^CREATE TABLE IF NOT EXISTS " + name + r" \(.*?^\)[^;]*;", text, re.S | re.M)
        if not m:
            raise AssertionError(f"no CREATE TABLE for {name} in sql/ktp_schema.sql")
        out.append(m.group(0))
    return "\n".join(out)


DROP_SQL = "DROP TABLE IF EXISTS ktp_matches, ktp_match_players, ktp_match_stats;"


def roster(match_id, player_id):
    return (f"INSERT INTO ktp_match_players (match_id, player_id, steam_id, player_name, team, joined_at) "
            f"VALUES ('{match_id}', {player_id}, 'STEAM_FIXTURE_{player_id}', 'fixture', 1, NOW());")


def half(match_id, n, server, start, end="NULL", status="NULL", map_name="dod_anzio"):
    return (f"INSERT INTO ktp_matches (match_id, server_id, map_name, half, match_type, start_time, end_time, end_status) "
            f"VALUES ('{match_id}', {server}, '{map_name}', {n}, 0, {start}, {end}, {status});")


@unittest.skipUnless(IMAGE, "set KTP_SELFTEST_MYSQL_IMAGE to run the database tests")
class Database(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.name = f"ktp-selftest-ctxsql-{uuid.uuid4().hex[:8]}"
        subprocess.run(["docker", "run", "-d", "--rm", "--name", cls.name, "-e", "MYSQL_ROOT_PASSWORD=selftest",
                        "-e", "MYSQL_DATABASE=hlstatsx", IMAGE], check=True, capture_output=True)
        cls.mysql = ["docker", "exec", "-i", cls.name, "mysql", "-h127.0.0.1", "-uroot", "-pselftest"]
        deadline = time.time() + 120
        while time.time() < deadline:
            r = subprocess.run(cls.mysql + ["hlstatsx", "-e", "SELECT 1"], capture_output=True, text=True)
            if r.returncode == 0:
                break
            time.sleep(2)
        else:
            raise RuntimeError("mysql container never became ready")

    @classmethod
    def tearDownClass(cls):
        subprocess.run(["docker", "stop", cls.name], capture_output=True)

    def sql(self, text):
        r = subprocess.run(self.mysql + ["--batch", "--skip-column-names", "hlstatsx"],
                           input=text, capture_output=True, text=True)
        if r.returncode != 0:
            raise AssertionError(r.stderr)
        return r.stdout.strip()

    def setUp(self):
        self.sql(DROP_SQL)
        self.sql(schema_tables())
        self.sql((ROOT / "sql" / "migrate_056_match_end_status.sql").read_text(encoding="utf-8"))
        self.addCleanup(self.sql, DROP_SQL)

    def test_rebuild_reads_only_this_servers_recent_open_half(self):
        self.sql("\n".join([
            half("fx-open", 2, SERVER_ID, "NOW() - INTERVAL 10 MINUTE"),
            half("fx-stale", 1, SERVER_ID, "NOW() - INTERVAL 2 HOUR"),
            half("fx-closed", 1, SERVER_ID, "NOW() - INTERVAL 5 MINUTE", end="NOW()"),
            half("fx-elsewhere", 1, SERVER_ID + 1, "NOW() - INTERVAL 5 MINUTE"),
        ]))
        got = self.sql(STMTS["rebuild"][0] + ";")
        self.assertEqual(got.splitlines(), ["fx-open\t2\tdod_anzio\t0"])

    def test_scan_finds_the_settled_match_with_no_totals_and_counts_its_roster(self):
        self.sql("\n".join([
            half("fx-lost", 1, SERVER_ID, "NOW() - INTERVAL 3 HOUR", end="NOW() - INTERVAL 150 MINUTE"),
            half("fx-lost", 2, SERVER_ID, "NOW() - INTERVAL 140 MINUTE"),
            roster("fx-lost", 101), roster("fx-lost", 102),
            half("fx-cancel", 1, SERVER_ID, "NOW() - INTERVAL 3 HOUR", end="NOW() - INTERVAL 170 MINUTE",
                 status="'cancelled'"),
            half("fx-agg", 1, SERVER_ID, "NOW() - INTERVAL 3 HOUR", end="NOW() - INTERVAL 150 MINUTE",
                 status="'completed'"),
            roster("fx-agg", 101),
            "INSERT INTO ktp_match_stats (match_id, player_id, half, kills) VALUES ('fx-agg', 101, 0, 3);",
            half("fx-recent", 1, SERVER_ID, "NOW() - INTERVAL 10 MINUTE"),
            half("fx-ancient", 1, SERVER_ID, "NOW() - INTERVAL 3 DAY"),
        ]))
        rows = [r.split("\t") for r in self.sql(STMTS["scan"][0] + ";").splitlines()]
        by_id = {r[0]: r for r in rows}
        self.assertEqual(sorted(by_id), ["fx-cancel", "fx-lost"],
                         "an aggregated, an unsettled and an out-of-window match are all excluded")
        # match_id, halves, open_halves, end_status, roster, idle
        self.assertEqual(by_id["fx-lost"][1:5], ["2", "1", "NULL", "2"])
        self.assertEqual(by_id["fx-cancel"][1:5], ["1", "0", "cancelled", "0"])
        self.assertGreaterEqual(int(by_id["fx-lost"][5]), 140 * 60 - 5)

    def test_expiry_marks_and_closes_only_the_open_half(self):
        self.sql("\n".join([
            half("fx-exp", 1, SERVER_ID, "NOW() - INTERVAL 1 HOUR"),
            half("fx-exp", 2, SERVER_ID, "NOW() - INTERVAL 1 HOUR"),
            half("fx-exp-other", 1, SERVER_ID, "NOW() - INTERVAL 1 HOUR"),
        ]))
        self.sql(";\n".join(STMTS["close"]) + ";")
        got = self.sql("SELECT match_id, half, IFNULL(end_status, 'NULL'), IFNULL(UNIX_TIMESTAMP(end_time), 'NULL') "
                       "FROM ktp_matches ORDER BY match_id, half;")
        self.assertEqual(got.splitlines(), [
            f"fx-exp\t1\texpired\t{EXPIRED_AT}",
            "fx-exp\t2\tNULL\tNULL",
            "fx-exp-other\t1\tNULL\tNULL",
        ])
        self.sql("UPDATE ktp_matches SET end_status = 'completed' WHERE match_id = 'fx-exp' AND half = 1;")
        self.sql(";\n".join(STMTS["close"]) + ";")
        self.assertEqual(self.sql("SELECT end_status FROM ktp_matches WHERE match_id = 'fx-exp' AND half = 1;"),
                         "completed", "a closed half is never re-marked")

    def test_revive_reopens_only_a_half_this_daemon_expired(self):
        self.sql(half("fx-exp", 1, SERVER_ID, "NOW() - INTERVAL 1 HOUR"))
        self.sql(";\n".join(STMTS["close"]) + ";")
        self.sql(STMTS["revive"][0] + ";")
        self.assertEqual(self.sql("SELECT IFNULL(end_time, 'NULL'), IFNULL(end_status, 'NULL') FROM ktp_matches;"),
                         "NULL\tNULL", "the expired half is open again")
        self.sql("UPDATE ktp_matches SET end_time = NOW(), end_status = 'completed';")
        self.sql(STMTS["revive"][0] + ";")
        self.assertEqual(self.sql("SELECT end_status FROM ktp_matches;"), "completed",
                         "control: a half that really ended is never reopened")

    def test_ended_is_read_from_this_servers_half_and_a_replay_clears_it(self):
        self.sql(half("fx-moved", 1, SERVER_ID + 1, "NOW() - INTERVAL 1 HOUR", end="NOW()", status="'relocated'"))
        ended = STMTS["ended"][0] + ";"
        self.assertEqual(self.sql(ended), "", "control: another server's half is not this one's")
        self.sql(half("fx-moved", 2, SERVER_ID, "NOW() - INTERVAL 20 MINUTE"))
        self.assertEqual(self.sql("SELECT COUNT(*) FROM (" + STMTS["ended"][0] + ") x WHERE end_status = '';"), "1",
                         "the half being played here has a row and no end status")
        self.sql("UPDATE ktp_matches SET end_time = NOW(), end_status = 'cancelled' WHERE half = 2;")
        self.assertEqual(self.sql(ended), "cancelled")
        self.sql(";\n".join(STMTS["reopen"][1:]) + ";")
        self.assertEqual(self.sql("SELECT half, IFNULL(end_time, 'NULL'), end_status FROM ktp_matches "
                                  "WHERE half = 2 AND end_status IS NULL;"), "2\tNULL\tNULL")
        self.assertEqual(self.sql("SELECT end_status FROM ktp_matches WHERE half = 1;"), "relocated",
                         "the other server's half keeps its status")

    def test_a_replay_on_another_map_moves_only_its_own_half(self):
        self.sql("\n".join([
            half("fx-remap", 1, SERVER_ID, "NOW() - INTERVAL 20 MINUTE", end="NOW()", status="'forcereset'"),
            half("fx-remap", 2, SERVER_ID, "NOW() - INTERVAL 5 MINUTE", end="NOW()", status="'forcereset'"),
            half("fx-other", 1, SERVER_ID, "NOW() - INTERVAL 5 MINUTE", end="NOW()", status="'forcereset'"),
        ]))
        self.assertEqual(self.sql(STMTS["remap"][1] + ";"), "forcereset")
        self.sql(";\n".join(STMTS["remap"][2:]) + ";")
        got = self.sql("SELECT match_id, half, map_name, UNIX_TIMESTAMP(start_time), IFNULL(end_time, 'NULL'), "
                       "IFNULL(end_status, 'NULL') FROM ktp_matches WHERE end_time IS NULL;")
        self.assertEqual(got, f"fx-remap\t1\tdod_halle\t{EXPIRED_AT}\tNULL\tNULL")
        self.assertEqual(self.sql("SELECT COUNT(*) FROM ktp_matches WHERE map_name = 'dod_anzio' "
                                  "AND end_status = 'forcereset';"), "2", "the other halves are untouched")

    def attempts(self):
        """A half abandoned at 01:00 and replayed at 01:20, with a kill of each kind in both."""
        self.sql("""
            DROP TABLE IF EXISTS hlstats_Players, hlstats_Events_Frags, hlstats_Events_Teamkills,
                hlstats_Events_Suicides, ktp_damage_events;
            CREATE TABLE hlstats_Players (playerId INT) COLLATE utf8mb4_unicode_ci;
            CREATE TABLE hlstats_Events_Frags (match_id VARCHAR(64), half TINYINT, serverId INT,
                killerId INT, victimId INT, headshot TINYINT, eventTime DATETIME) COLLATE utf8mb4_unicode_ci;
            CREATE TABLE hlstats_Events_Teamkills (match_id VARCHAR(64), half TINYINT, killerId INT, eventTime DATETIME) COLLATE utf8mb4_unicode_ci;
            CREATE TABLE hlstats_Events_Suicides (match_id VARCHAR(64), half TINYINT, playerId INT, eventTime DATETIME) COLLATE utf8mb4_unicode_ci;
            CREATE TABLE ktp_damage_events (match_id VARCHAR(64), half TINYINT, attacker_id INT,
                damage_capped INT, event_time DATETIME) COLLATE utf8mb4_unicode_ci;
            INSERT INTO hlstats_Players VALUES (101), (102);""")
        self.sql(roster("fx-remap", 101) + roster("fx-remap", 102))
        for at in ("2027-01-10 01:05:00", "2027-01-10 01:20:00"):
            self.sql(f"""
                INSERT INTO hlstats_Events_Frags VALUES ('fx-remap', 1, {SERVER_ID}, 101, 102, 1, '{at}');
                INSERT INTO hlstats_Events_Teamkills VALUES ('fx-remap', 1, 101, '{at}');
                INSERT INTO hlstats_Events_Suicides VALUES ('fx-remap', 1, 101, '{at}');
                INSERT INTO ktp_damage_events VALUES ('fx-remap', 1, 101, 80, '{at}');""")
        self.addCleanup(self.sql, "DROP TABLE hlstats_Players, hlstats_Events_Frags, hlstats_Events_Teamkills, "
                                  "hlstats_Events_Suicides, ktp_damage_events;")

    def totals(self, tag):
        # Everything the match end wrote after reading the half list and the ledger.
        self.sql(";\n".join(s for s in STMTS[tag] if not s.startswith("SELECT")) + ";")
        return self.sql("SELECT half, kills, headshots, team_kills, suicides, damage FROM ktp_match_stats "
                        "WHERE player_id = 101 ORDER BY half;").splitlines()

    def test_a_moved_half_is_aggregated_from_its_replay_alone(self):
        self.attempts()
        self.sql("\n".join([
            half("fx-remap", 1, SERVER_ID, "'2027-01-10 01:20:00'"),
            half("fx-remap", 2, SERVER_ID, "'2027-01-10 01:45:00'"),
            "UPDATE ktp_matches SET created_at = IF(half = 1, '2027-01-10 01:00:00', '2027-01-10 01:45:02');"]))
        self.assertEqual(self.sql(STMTS["end_moved"][0] + ";").splitlines(),
                         ["1\t2027-01-10 01:20:00", "2\tNULL"], "only the moved half has a floor")
        self.assertEqual(self.totals("end_plain"), ["0\t2\t2\t2\t2\t160", "1\t2\t2\t2\t2\t160"],
                         "control: without the floor both attempts count")
        self.assertEqual(self.totals("end_moved"), ["0\t1\t1\t1\t1\t80", "1\t1\t1\t1\t1\t80"])

    def test_a_late_headshot_refresh_keeps_the_floor(self):
        self.attempts()
        self.sql(half("fx-remap", 1, SERVER_ID, "'2027-01-10 01:20:00'", end="NOW()")
                 + "UPDATE ktp_matches SET created_at = '2027-01-10 01:00:00';"
                 + "INSERT INTO ktp_match_stats (match_id, player_id, half, headshots) VALUES ('fx-remap', 101, 1, 0);")
        refresh = STMTS["late"][0] + ";"
        self.sql(refresh)
        self.assertEqual(self.sql("SELECT headshots FROM ktp_match_stats;"), "1")
        self.sql("UPDATE ktp_matches SET created_at = start_time;")
        self.sql(refresh)
        self.assertEqual(self.sql("SELECT headshots FROM ktp_match_stats;"), "2", "control: an unmoved half counts all")

    def test_a_moved_reopen_drops_only_that_halfs_stored_score(self):
        self.sql("INSERT INTO ktp_match_stats (match_id, player_id, half, score) VALUES "
                 "('fx-remap', 101, 1, 9), ('fx-remap', 101, 2, 4), ('fx-other', 101, 1, 3);")
        self.sql(STMTS["remap"][4] + ";")
        self.assertEqual(self.sql("SELECT match_id, half, score FROM ktp_match_stats ORDER BY match_id, half;").splitlines(),
                         ["fx-other\t1\t3", "fx-remap\t1\t0", "fx-remap\t2\t4"])

    def test_a_later_reset_cannot_relabel_a_played_out_match(self):
        self.sql("\n".join(half("fx-remap", n, SERVER_ID, "NOW()", end="NOW()", status=s) for n, s in
                           ((1, "'completed'"), (2, "'score_unverified'"), (3, "'expired'"), (4, "NULL"))))
        stamp = [s for s in STMTS["end_plain"] if "SET end_status" in s][0].replace("'completed'\n", "'forcereset'\n", 1)
        self.assertIn("= 'forcereset'", stamp)
        self.sql(stamp + ";")
        self.assertEqual(self.sql("SELECT end_status FROM ktp_matches ORDER BY half;").splitlines(),
                         ["completed", "score_unverified", "forcereset", "forcereset"])

    def test_close_never_lands_before_the_start(self):
        self.sql(half("fx-exp", 1, SERVER_ID, f"FROM_UNIXTIME({EXPIRED_AT} + 5)"))
        self.sql(";\n".join(STMTS["close"]) + ";")
        self.assertEqual(self.sql("SELECT end_time = start_time FROM ktp_matches;"), "1")

    def test_score_write_adds_and_leaves_counts_null(self):
        self.sql(roster("fx-done", 101))
        self.sql(STMTS["persist"][1] + ";")
        got = self.sql("SELECT IFNULL(kills, 'NULL'), IFNULL(deaths, 'NULL'), IFNULL(damage, 'NULL'), score "
                       "FROM ktp_match_stats WHERE match_id = 'fx-done' AND player_id = 101 AND half = 1;")
        self.assertEqual(got, "NULL\tNULL\tNULL\t7", "a score-only row does not read as zero kills")
        self.sql(STMTS["persist_again"][1] + ";")
        self.assertEqual(self.sql("SELECT score FROM ktp_match_stats WHERE match_id = 'fx-done';"), "12",
                         "a second write adds to the first")
        self.sql("UPDATE ktp_match_stats SET score = NULL WHERE match_id = 'fx-done';")
        self.sql(STMTS["persist_again"][1] + ";")
        self.assertEqual(self.sql("SELECT score FROM ktp_match_stats WHERE match_id = 'fx-done';"), "5",
                         "a NULL stored score counts as zero")
        listed = self.sql(STMTS["persist"][0] + ";")
        self.assertEqual(listed, "101", "the membership read returns the rostered player")

    def test_control_a_player_not_rostered_gets_no_row(self):
        self.sql(STMTS["persist"][1] + ";")
        self.assertEqual(self.sql("SELECT COUNT(*) FROM ktp_match_stats;"), "0")


if __name__ == "__main__":
    unittest.main(verbosity=2)
