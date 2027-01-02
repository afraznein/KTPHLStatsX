#!/usr/bin/perl
# A server's match context ends, and is rebuilt, only on evidence.
#
# Covers the shipped code that decides how long receipt-time match tagging lasts:
#   - a context with no line naming its match for the idle ceiling is dropped,
#     loudly, so a lost KTP_MATCH_END stops tagging pub play into a dead match;
#     its open ktp_matches interval is closed as 'expired' and its scores written
#   - after a restart, a context is rebuilt from the server's single open, recent
#     ktp_matches row on the current map, and from nothing else, and is dropped
#     at a much shorter deadline unless a line names the match
#   - both log shapes of the three boundary lines go through one dispatcher, and
#     KTP_MATCH_END's status or reason reaches ktp_matches.end_status
#   - a match end whose half list cannot be read is left unaggregated, not
#     aggregated into an all-zero total
#   - matches that never aggregated are reported once each, only when the end
#     was lost or its aggregation did not land, and not again after a restart
#   - the health line prints when a counter moves, not while one is non-zero
#   - the late-headshot refresh runs only just after a boundary
#
#   perl scripts/selftest-match-context-lifetime.pl        # exit 0 = pass
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);

my $DIR = dirname($0);

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or die "cannot read $path: $!";
    local $/;
    my $text = <$fh>;
    close($fh);
    $text =~ s/\r//g;
    return $text;
}

my %SOURCE = (
    'hlstats.pl'   => slurp("$DIR/hlstats.pl"),
    'HLstats.plib' => slurp("$DIR/HLstats.plib"),
);

sub body_of {
    my ($file, $name) = @_;
    my ($body) = ($SOURCE{$file} =~ /\nsub \Q$name\E\s*\{(.*?)\n\}/s);
    die "could not extract sub $name from $file" if (!defined($body));
    return "sub $name {$body\n}\n";
}

sub constant_of {
    my ($name) = @_;
    my ($v) = ($SOURCE{'hlstats.pl'} =~ /^our \$\Q$name\E\s*=\s*(\d+)\s*;/m);
    return $v;
}

# --- the bounds, read from the shipped source ----------------------------------
my ($loop_at) = ($SOURCE{'hlstats.pl'} =~ /(.*?)^while \(\$loop = &getLine\(\)\) \{/ms);
for my $name (qw(KTP_CONTEXT_MAX_IDLE KTP_REBUILT_CONTEXT_DEADLINE KTP_LATE_HEADSHOT_WINDOW
                 KTP_UNAGGREGATED_CHECK_INTERVAL KTP_UNAGGREGATED_LOOKBACK
                 KTP_UNAGGREGATED_SETTLE)) {
    like($loop_at, qr/^our \$\Q$name\E\s*=\s*\d+\s*;/m,
        "$name is assigned above the main loop, which never exits in daemon mode");
}
is(constant_of('KTP_CONTEXT_MAX_IDLE'), 1800, 'the idle ceiling is thirty minutes');
like($loop_at, qr/^\$g_ktp_lastunaggregated = time\(\);/m,
    'the first unaggregated scan waits an interval, so live servers rebuild their contexts first');
is(constant_of('KTP_LATE_HEADSHOT_WINDOW'), 30,
    'the late-headshot window matches the 30 s its SQL already uses');
cmp_ok(constant_of('KTP_UNAGGREGATED_SETTLE'), '>', constant_of('KTP_CONTEXT_MAX_IDLE'),
    'a match must sit quiet past the idle ceiling before a missing total counts');
cmp_ok(constant_of('KTP_REBUILT_CONTEXT_DEADLINE'), '<', constant_of('KTP_CONTEXT_MAX_IDLE'),
    'an unconfirmed rebuilt context is dropped well before the idle ceiling');
cmp_ok(constant_of('KTP_REBUILT_CONTEXT_DEADLINE'), '>', 2 * 300,
    'but not inside two back-to-back 300 s tech pauses, when a live half names nothing');

# --- collaborators --------------------------------------------------------------
our (%g_ktpExpiredContext, $persist_return);
$persist_return = 0;
our (%g_servers, %g_ktpMatchContext, %g_ktpLastBoundaryAt, %g_ktpContextRebuildDone,
     %g_ktpUnaggregatedReported, %g_ktpScoreAccum, $g_ktp_unaggregated_count,
     $g_ktpUnaggregatedSeeded, $g_stdin, $s_addr, @sql, @queries, @query_results,
     @logged, @alarms, @persisted, $exec_return, $KTP_CONTEXT_MAX_IDLE,
     $KTP_REBUILT_CONTEXT_DEADLINE, $KTP_LATE_HEADSHOT_WINDOW,
     $KTP_UNAGGREGATED_LOOKBACK, $KTP_UNAGGREGATED_SETTLE, @handled);
$KTP_CONTEXT_MAX_IDLE = constant_of('KTP_CONTEXT_MAX_IDLE');
$KTP_REBUILT_CONTEXT_DEADLINE = constant_of('KTP_REBUILT_CONTEXT_DEADLINE');
$KTP_LATE_HEADSHOT_WINDOW = constant_of('KTP_LATE_HEADSHOT_WINDOW');
our $KTP_REPLAY_MOVED_START = constant_of('KTP_REPLAY_MOVED_START');
$KTP_UNAGGREGATED_LOOKBACK = constant_of('KTP_UNAGGREGATED_LOOKBACK');
$KTP_UNAGGREGATED_SETTLE = constant_of('KTP_UNAGGREGATED_SETTLE');
$g_stdin = 0;
$g_ktp_unaggregated_count = 0;
$exec_return = 1;

my $A = '127.0.0.1:27015';
my $B = '127.0.0.1:27016';
$s_addr = $A;

sub quoteSQL { my ($v) = @_; $v =~ s/\\/\\\\/g; $v =~ s/'/\\'/g; return $v; }
sub execNonQuery { push(@sql, $_[0]); return $exec_return; }
sub printEvent { push(@logged, join(' ', map { defined($_) ? $_ : '' } @_[0, 1])); return 1; }
sub printAlarm { push(@alarms, join(' ', map { defined($_) ? $_ : '' } @_[0, 1])); return 1; }
sub flushEventTable { return; }
sub flushAccumulators { return; }
our (@frag_retries);
# Records whether the match already read as ended, or was already being
# aggregated, when its held markers ran.
sub ktpRetryPendingFragMarkers {
    push(@frag_retries, [@_, (grep { /SET end_status/ } @sql) ? 'ended' : 'open',
        (grep { /INSERT INTO ktp_match_stats/ } @sql) ? 'aggregated' : 'not aggregated']);
    return 0;
}
sub ktpPersistMatchScores { push(@persisted, [@_]); return $persist_return; }

{
    package FakeResult;
    sub new { my ($class, $rows) = @_; return bless({ rows => [@$rows] }, $class); }
    sub fetchrow_hashref { my ($self) = @_; return shift(@{$self->{rows}}); }
    sub fetchrow_array {
        my ($self) = @_;
        my $r = shift(@{$self->{rows}});
        return defined($r) ? values(%$r) : ();
    }
    sub finish { return 1; }
}
# Each call takes the next scripted answer: an array ref of rows, or undef for a
# read that failed twice.
sub doQuery {
    push(@queries, $_[0]);
    die "unscripted doQuery: $_[0]" if (!@query_results);
    my $next = shift(@query_results);
    return defined($next) ? FakeResult->new($next) : undef;
}

sub server {
    my (%o) = @_;
    return { id => 42, map => 'dod_anzio', %o };
}

my $lifted = body_of('HLstats.plib', 'ktpValidMapName');
for my $name (qw(ktpTouchMatchContext ktpExpireIdleMatchContexts ktpCloseExpiredInterval
                 ktpReviveExpiredContext ktpBoundaryEndSql ktpRebuildMatchContext
                 ktpReportUnaggregatedMatches ktpBoundaryIsRecent ktpMatchEndStatus
                 ktpDispatchMatchBoundary ktpDamageExpr doEvent_KTPMatchEnd)) {
    $lifted .= body_of('hlstats.pl', $name);
}
{
    no strict 'vars';
    eval "$lifted\n1;" or die "lifted source did not compile: $@";
}
unlike($lifted, qr/selftest_sentinel_not_in_source/,
    'control: a token that is in no source file does not match the lift');

sub reset_state {
    %g_ktpMatchContext = ();
    %g_ktpLastBoundaryAt = ();
    %g_ktpContextRebuildDone = ();
    %g_ktpUnaggregatedReported = ();
    %g_ktpScoreAccum = ();
    %g_ktpExpiredContext = ();
    $persist_return = 0;
    $g_ktp_unaggregated_count = 0;
    $g_ktpUnaggregatedSeeded = 1;
    @sql = (); @queries = (); @query_results = (); @logged = (); @alarms = ();
    @persisted = ();
    $s_addr = $A;
    %g_servers = ($A => server(), $B => server(map => 'dod_flash'));
}

my $NOW = 1_800_000_000;
my $MID = 'KTP-1800000000-NY1';

# --- 1. a context is kept alive only by lines naming its match ------------------
reset_state();
$g_ktpMatchContext{$A} = { match_id => $MID, half_num => 2, last_seen_at => $NOW };
ktpTouchMatchContext('"p<1><STEAM_0:0:1><Allies>" triggered "damage" (matchid "OTHER-1") (half "2")', $NOW + 100);
is($g_ktpMatchContext{$A}{last_seen_at}, $NOW, 'a line naming another match does not refresh it');
ktpTouchMatchContext('"p<1><STEAM_0:0:1><Allies>" killed "q<2><STEAM_0:0:2><Axis>" with "garand"', $NOW + 100);
is($g_ktpMatchContext{$A}{last_seen_at}, $NOW, 'nor does a line naming no match');
ktpTouchMatchContext('"p<1><STEAM_0:0:1><Allies>" triggered "life_boundary" (matchid "'.$MID.'") (half "2")', $NOW + 200);
is($g_ktpMatchContext{$A}{last_seen_at}, $NOW + 200, 'a line naming the match does');
ktpTouchMatchContext('KTP_ROUND_LIVE (matchid "'.$MID.'")', $NOW + 300);
is($g_ktpMatchContext{$A}{last_seen_at}, $NOW + 300, 'so does a round marker');

# --- 2. silence past the ceiling drops it, loudly --------------------------------
ktpExpireIdleMatchContexts($NOW + 300 + $KTP_CONTEXT_MAX_IDLE);
ok(defined($g_ktpMatchContext{$A}), 'exactly at the ceiling the context is kept');
is(scalar(@alarms), 0, 'and nothing is reported');
ktpExpireIdleMatchContexts($NOW + 301 + $KTP_CONTEXT_MAX_IDLE);
ok(!defined($g_ktpMatchContext{$A}), 'one second past it the context is dropped');
is(scalar(@alarms), 1, 'with one alarm');
like($alarms[0] // '', qr/^KTP_CONTEXT_EXPIRED .*\Q$MID\E half 2/,
    'naming the match and half it was tagging');

reset_state();
$g_ktpMatchContext{$A} = { match_id => $MID, half_num => 2, last_seen_at => $NOW };
$g_ktpScoreAccum{$MID} = { 7 => { 2 => 5 } };
ktpExpireIdleMatchContexts($NOW + 1 + $KTP_CONTEXT_MAX_IDLE);
my ($status_close) = grep { /SET end_status = 'expired'/ } @sql;
my ($time_close) = grep { /SET end_time = / } @sql;
like($status_close // '', qr/WHERE match_id = '\Q$MID\E'\s+AND server_id = 42\s+AND half = 2\s+AND end_time IS NULL AND end_status IS NULL/,
    'the expired half is marked expired, on this server and half, only while it is open');
like($time_close // '', qr/SET end_time = GREATEST\(start_time, FROM_UNIXTIME\($NOW\)\) WHERE match_id = '\Q$MID\E'\s+AND server_id = 42\s+AND half = 2\s+AND end_time IS NULL/,
    'and closed at the last line that named it, not at the expiry');
ok((grep { $sql[$_] =~ /end_status = 'expired'/ } 0 .. $#sql)[0] <
   (grep { $sql[$_] =~ /SET end_time/ } 0 .. $#sql)[0],
    'the status goes first, since the close removes the row from the open-row filter');
is_deeply(\@persisted, [[$MID]], 'its scores are written');
ok(!exists($g_ktpScoreAccum{$MID}), 'and leave memory with it');

# --- 2b. a match named again after expiry was not dead: reopen it ----------------
@sql = (); @alarms = ();
$g_ktpContextRebuildDone{$A} = 1;
ktpTouchMatchContext('"p<1><STEAM_0:0:1><Allies>" killed "q<2><STEAM_0:0:2><Axis>" with "garand"', $NOW + 4000);
ok(!defined($g_ktpMatchContext{$A}), 'a line naming no match does not revive it');
ktpTouchMatchContext('"p<1><STEAM_0:0:1><Allies>" triggered "damage" (matchid "'.$MID.'") (half "2")', $NOW + 4001);
is($g_ktpMatchContext{$A}{match_id}, $MID, 'a line naming the expired match revives its context');
is($g_ktpMatchContext{$A}{half_num}, 2, 'with its half');
is($g_ktpMatchContext{$A}{last_seen_at}, $NOW + 4001, 'and a fresh idle clock');
like($sql[0] // '', qr/SET end_time = NULL, end_status = NULL\s+WHERE match_id = '\Q$MID\E'\s+AND server_id = 42\s+AND half = 2\s+AND end_status = 'expired'/,
    'and reopens only the half this daemon expired');
like($alarms[0] // '', qr/named again after its context expired/, 'saying the expiry was wrong');
ok(!defined($g_ktpExpiredContext{$A}), 'once');

reset_state();
$g_ktpExpiredContext{$A} = { match_id => $MID, half_num => 2 };
$g_ktpContextRebuildDone{$A} = 1;
ktpTouchMatchContext('KTP_MATCH_START (matchid "'.$MID.'") (map "dod_anzio") (half "2nd")', $NOW);
ok(!defined($g_ktpMatchContext{$A}) && !defined($g_ktpExpiredContext{$A}),
    'a boundary line, even one naming the match, sets the context itself and forgets the expired one');
is(scalar(@sql), 0, 'and reopens nothing');

reset_state();
$g_ktpMatchContext{$A} = { match_id => $MID, half_num => 2, last_seen_at => $NOW };
$g_ktpScoreAccum{$MID} = { 7 => { 2 => 5 } };
$persist_return = -1;
ktpExpireIdleMatchContexts($NOW + 1 + $KTP_CONTEXT_MAX_IDLE);
ok(exists($g_ktpScoreAccum{$MID}), 'a failed score write at expiry keeps the scores for the shutdown flush');
like($alarms[0] // '', qr/interval closed as 'expired'/, 'the alarm says the interval was closed');

reset_state();
$g_ktpMatchContext{$A} = { match_id => $MID, half_num => 2, last_seen_at => $NOW };
$g_ktpMatchContext{$B} = { match_id => $MID, half_num => 2, last_seen_at => $NOW + $KTP_CONTEXT_MAX_IDLE };
$g_ktpScoreAccum{$MID} = { 7 => { 2 => 5 } };
ktpExpireIdleMatchContexts($NOW + 1 + $KTP_CONTEXT_MAX_IDLE);
ok(!defined($g_ktpMatchContext{$A}) && defined($g_ktpMatchContext{$B}),
    'control: only the idle server expires');
is(scalar(@persisted), 0, 'and a match another server still holds keeps its scores in memory');
ok(exists($g_ktpScoreAccum{$MID}), 'untouched');

reset_state();
$g_servers{$A} = { map => 'dod_anzio' };
$g_ktpMatchContext{$A} = { match_id => $MID, half_num => 2, last_seen_at => $NOW };
ktpExpireIdleMatchContexts($NOW + 1 + $KTP_CONTEXT_MAX_IDLE);
is(scalar(grep { /UPDATE ktp_matches/ } @sql), 0, 'a server with no id writes no close');
ok(!defined($g_ktpMatchContext{$A}), 'but the context still goes');

reset_state();
$g_ktpMatchContext{$A} = { match_id => $MID, half_num => 1 };
ktpExpireIdleMatchContexts($NOW);
is($g_ktpMatchContext{$A}{last_seen_at}, $NOW,
    'a context with no stamp is stamped, not expired on the spot');

# --- 3. a restart rebuilds from the single open row, and only from it -----------
reset_state();
@query_results = ([{ match_id => $MID, half => 2, map_name => 'dod_anzio', match_type => 0 }]);
ktpTouchMatchContext('"p<1><STEAM_0:0:1><Allies>" killed "q<2><STEAM_0:0:2><Axis>" with "garand"', $NOW);
is($g_ktpMatchContext{$A}{match_id}, $MID, 'the open half is restored after a restart');
is($g_ktpMatchContext{$A}{half_num}, 2, 'with its half');
is($g_ktpMatchContext{$A}{last_seen_at}, $NOW, 'and an idle clock starting now');
like($queries[0], qr/end_time IS NULL/, 'the lookup reads only open intervals');
like($queries[0], qr/start_time >= NOW\(\) - INTERVAL $KTP_CONTEXT_MAX_IDLE SECOND/,
    'no older than the idle ceiling, so a lost end is not rebuilt');
like($queries[0], qr/server_id = 42/, 'on this server');
ktpTouchMatchContext('"p<1><STEAM_0:0:1><Allies>" killed "q<2><STEAM_0:0:2><Axis>" with "garand"', $NOW + 1);
is(scalar(@queries), 1, 'and the lookup is not repeated on the next line');
ok($g_ktpMatchContext{$A}{rebuilt_unconfirmed}, 'a line not naming the match leaves the rebuild unconfirmed');
ktpExpireIdleMatchContexts($NOW + $KTP_REBUILT_CONTEXT_DEADLINE);
ok(defined($g_ktpMatchContext{$A}), 'an unconfirmed rebuild lasts to its deadline');
ktpExpireIdleMatchContexts($NOW + $KTP_REBUILT_CONTEXT_DEADLINE + 1);
ok(!defined($g_ktpMatchContext{$A}), 'and not a second past it');
like($alarms[0] // '', qr/^KTP_CONTEXT_EXPIRED .*was rebuilt after a restart and no line named it/,
    'with an alarm saying it was never confirmed');
ok(scalar(grep { /SET end_time = GREATEST\(start_time, FROM_UNIXTIME\($NOW\)\)/ } @sql),
    'and its interval closed at the rebuild');

reset_state();
@query_results = ([{ match_id => $MID, half => 2, map_name => 'dod_anzio', match_type => 0 }]);
ktpTouchMatchContext('x', $NOW);
ktpTouchMatchContext('"p<1><STEAM_0:0:1><Allies>" triggered "damage" (matchid "'.$MID.'") (half "2")', $NOW + 60);
ok(!$g_ktpMatchContext{$A}{rebuilt_unconfirmed}, 'the first line naming the match confirms the rebuild');
is($g_ktpMatchContext{$A}{last_seen_at}, $NOW + 60, 'and refreshes it');
ktpExpireIdleMatchContexts($NOW + 60 + $KTP_REBUILT_CONTEXT_DEADLINE + 1);
ok(defined($g_ktpMatchContext{$A}), 'a confirmed rebuild then gets the full ceiling');
ktpExpireIdleMatchContexts($NOW + 61 + $KTP_CONTEXT_MAX_IDLE);
ok(!defined($g_ktpMatchContext{$A}), 'and no more');

reset_state();
@query_results = ([{ match_id => $MID, half => 2, map_name => 'dod_anzio', match_type => 0 }]);
ktpTouchMatchContext('KTP_ROUND_LIVE (matchid "'.$MID.'")', $NOW);
ok(defined($g_ktpMatchContext{$A}) && !$g_ktpMatchContext{$A}{rebuilt_unconfirmed},
    'a rebuild triggered by a line naming the match is confirmed by that line');

reset_state();
@query_results = ([{ match_id => $MID, half => 2, map_name => 'dod_anzio', match_type => 0 }]);
ktpTouchMatchContext('KTP_ROUND_LIVE (matchid "OTHER-1")', $NOW);
ok($g_ktpMatchContext{$A}{rebuilt_unconfirmed}, 'control: a line naming another match does not');

reset_state();
@query_results = ([{ match_id => $MID, half => 1, map_name => 'DOD_ANZIO', match_type => 0 }]);
ktpTouchMatchContext('x', $NOW);
ok(!defined($g_ktpMatchContext{$A}), 'a row on a different map (case counts) is not trusted');
like(join("\n", @logged), qr/Declined to rebuild match context: open interval is on 'DOD_ANZIO'/,
    'and the refusal says why');

reset_state();
@query_results = ([{ match_id => $MID, half => 1, map_name => 'dod_anzio' },
                   { match_id => 'KTP-2', half => 1, map_name => 'dod_anzio' }]);
ktpTouchMatchContext('x', $NOW);
ok(!defined($g_ktpMatchContext{$A}), 'two open rows are ambiguous and rebuild nothing');

reset_state();
@query_results = ([]);
ktpTouchMatchContext('x', $NOW);
ok(!defined($g_ktpMatchContext{$A}), 'no open row rebuilds nothing');
ok($g_ktpContextRebuildDone{$A}, 'and the server is not asked again');

reset_state();
@query_results = (undef);
ktpTouchMatchContext('x', $NOW);
ok(!defined($g_ktpMatchContext{$A}), 'a failed read rebuilds nothing and does not die');

reset_state();
$g_servers{$A} = server(map => '');
ktpTouchMatchContext('x', $NOW);
is(scalar(@queries), 0, 'with the map not yet known, nothing is read');
ok(!$g_ktpContextRebuildDone{$A}, 'and the attempt stays open for a later line');

reset_state();
ktpTouchMatchContext('KTP_MATCH_START (matchid "'.$MID.'") (map "dod_anzio") (half "1st")', $NOW);
is(scalar(@queries), 0, 'a boundary line sets the context itself, so nothing is read');
ok($g_ktpContextRebuildDone{$A}, 'and the server needs no rebuild after it');

reset_state();
{
    local $g_stdin = 1;
    ktpTouchMatchContext('x', $NOW);
}
is(scalar(@queries), 0, 'an --stdin import never rebuilds from the live table');

my $match_start = body_of('hlstats.pl', 'doEvent_KTPMatchStart');
like($match_start, qr/last_seen_at => time\(\)/, 'a match start stamps its context');
like($match_start, qr/\$g_ktpContextRebuildDone\{\$s_addr\} = 1;/,
    'and closes the rebuild for that server');
like($SOURCE{'hlstats.pl'}, qr/ktpTouchMatchContext\(\$s_output, time\(\)\);\n\n\t\t# Now we parse the events\./,
    'every line passes through the touch before it is dispatched');
like($SOURCE{'hlstats.pl'}, qr/flushAccumulators\(\);\n\t\t\t\$g_accum_lastflush = \$ev_daemontime;\n\t\t\tktpExpireIdleMatchContexts\(time\(\)\);/,
    'and expiry rides the 30 s housekeeping gate');

# --- 4. one dispatcher for both shapes, and the end status reaches it ------------
{
    no warnings qw(redefine once);
    *doEvent_KTPMatchStart = sub { push(@handled, ['start', @_]); return 'started'; };
    *doEvent_KTPHalfEnd = sub { push(@handled, ['half', @_]); return 'half ended'; };
}
@handled = ();
my ($type, $status) = ktpDispatchMatchBoundary('KTP_MATCH_START',
    { matchid => $MID, map => 'dod_anzio', half => '1st', type => '0', event_epoch => '1800000001' });
is($type, 600, 'a match start is event type 600');
is_deeply($handled[0], ['start', $MID, 'dod_anzio', '1st', '0', '1800000001'],
    'and reaches the handler with every field, the epoch included');
($type) = ktpDispatchMatchBoundary('KTP_HALF_END',
    { matchid => $MID, map => 'dod_anzio', half => '1st', event_epoch => '1800000002' });
is($type, 602, 'a half end is 602');
is_deeply($handled[1], ['half', $MID, 'dod_anzio', '1st', '1800000002'], 'with its epoch');
like(join("\n", @logged), qr/KTP_MATCH_START parsed: matchid='\Q$MID\E'/,
    'the documented debug line is printed for every shape now');

my @shapes = ($SOURCE{'hlstats.pl'} =~ /(KTP_MATCH_START\|KTP_MATCH_END\|KTP_HALF_END)\)\\s\+\(\.\*\)\$\/\) \{/g);
is(scalar(@shapes), 2, 'the plugin-prefixed and bare branches both match all three lines');

is(ktpMatchEndStatus(undef), 'completed', 'a bare match end is stored as completed');
is(ktpMatchEndStatus(''), 'completed', 'so is an empty one');
is(ktpMatchEndStatus('cancelled'), 'cancelled', 'a named status is kept');
is(ktpMatchEndStatus('abandoned_2nd_half'), 'abandoned_2nd_half', 'underscores included');
is(ktpMatchEndStatus("x'); DROP TABLE y; --"), 'unrecognised', 'anything else is not stored verbatim');
is(ktpMatchEndStatus('a' x 33), 'unrecognised', 'nor is anything longer than the column');

# --- 5. a match end: status stored, half-list failure does not fake a total -----
sub run_match_end {
    my ($status, $halves, $elsewhere) = @_;
    $elsewhere ||= [];
    @sql = (); @persisted = ();
    my @run = (!defined($halves) || @$halves) ? (defined($halves) ? @$halves : ())
        : (@$elsewhere ? @$elsewhere : (0));
    @query_results = defined($halves)
        ? ([map { { half => $_ } } @$halves],
           (@$halves ? () : ([map { { half => $_ } } @$elsewhere])),
           map { [{ x => 1 }] } @run)
        : (undef);
    $g_ktpMatchContext{$A} = { match_id => $MID, half_num => 2 };
    @frag_retries = ();
    return doEvent_KTPMatchEnd($MID, 'dod_anzio', $status);
}

reset_state();
run_match_end('cancelled', [1, 2]);
is_deeply([map { [@{$_}[1, 2]] } @frag_retries], [[$A, $MID]],
    'a match end runs its held frag markers before it aggregates');
is($frag_retries[0][3], 'open',
    'a match end drains its held markers while the match still reads as open, so they keep the match tag');
is($frag_retries[0][4], 'not aggregated',
    'and before any half is aggregated, so the rebuilt kills are in the totals');
my ($status_sql) = grep { /SET end_status/ } @sql;
like($status_sql // '', qr/SET end_status = 'cancelled'/, 'a cancel is stored as cancelled');
like($status_sql // '', qr/WHERE match_id = '\Q$MID\E'\s+AND server_id = 42\s+AND \(end_status IS NULL OR end_status NOT IN \('completed', 'score_unverified'\)\)\s*$/s,
    'on every half row of the match on this server');
is(scalar(grep { /INSERT INTO ktp_match_stats/ } @sql), 3,
    'and it is still aggregated: two halves and a total');
ok(defined($g_ktpLastBoundaryAt{$A}), 'the end is stamped for the late-headshot gate');
ok(!defined($g_ktpMatchContext{$A}), 'and the context is cleared');

reset_state();
run_match_end(undef, [1]);
($status_sql) = grep { /SET end_status/ } @sql;
like($status_sql // '', qr/SET end_status = 'completed'/, 'a bare end is stored as completed');

reset_state();
run_match_end(undef, undef);
is(scalar(grep { /INSERT INTO ktp_match_stats/ } @sql), 0,
    'when the half list cannot be read, nothing is aggregated');
is(scalar(@persisted), 1, 'but the in-memory scores are written out');
is(scalar(grep { /SET end_time = NOW\(\)/ } @sql), 1, 'and the interval is still closed');
like(join("\n", @logged), qr/aggregation skipped/, 'and the skip is reported');

reset_state();
$exec_return = undef;
run_match_end('completed', [1, 2]);
$exec_return = 1;
is(scalar(grep { /SELECT match_id, player_id, 0,/ } @sql), 0,
    'when a half fails to aggregate, no total is written, so the scan still sees the match');
like(join("
", @logged), qr/failed to aggregate; no total written/, 'and the skip is reported');

reset_state();
run_match_end(undef, []);
is(scalar(grep { /INSERT INTO ktp_match_stats/ } @sql), 1,
    'control: a match with no half rows on any server keeps the old half-0 path');

reset_state();
run_match_end('cancelled', [], [1]);
is(scalar(grep { /'\Q$MID\E', p\.playerId, 0,/ } @sql), 0,
    'a match moved off this server never aggregates half 0 over its total');
is(scalar(grep { /'\Q$MID\E', p\.playerId, 1,/ } @sql), 1, 'it re-aggregates the half played elsewhere');
like(join("\n", @queries), qr/SELECT DISTINCT half, .*? AS replay_start FROM ktp_matches\s+WHERE match_id = '\Q$MID\E'\s+ORDER/s,
    'found by a half list that is not filtered to this server');

# --- 6. unaggregated matches are reported once each ------------------------------
reset_state();
my $row = { match_id => 'KTP-LOST-1', halves => 2, open_halves => 1, end_status => undef,
            roster => 6, idle => 7200 };
@query_results = ([$row, { match_id => $MID, halves => 1, open_halves => 1, roster => 4, idle => 4000 }]);
$g_ktpMatchContext{$B} = { match_id => $MID };
is(ktpReportUnaggregatedMatches(), 1, 'one match is reported');
like($alarms[0] // '', qr/^KTP_MATCH_UNAGGREGATED match KTP-LOST-1 .*2 half row\(s\), 1 still open, end_status none, 6 rostered/,
    'with what the scan saw');
like($alarms[0] // '', qr/KTP_MATCH_END never arrived/, 'as a lost end');
is(scalar(grep { /\Q$MID\E/ } @alarms), 0, 'a match a server still holds is never reported');
is($g_ktp_unaggregated_count, 1, 'and the health counter moves');
@query_results = ([$row]);
is(ktpReportUnaggregatedMatches(), 0, 'the next scan does not repeat it');
@query_results = (undef);
is(ktpReportUnaggregatedMatches(), -1, 'a failed read is a could-not-look, not a zero');
my $scan_sql = $queries[0];
like($scan_sql, qr/s\.half = 0/, 'the scan keys on the totals row');
like($scan_sql, qr/INTERVAL $KTP_UNAGGREGATED_SETTLE SECOND/, 'past the settle time');
like($scan_sql, qr/INTERVAL $KTP_UNAGGREGATED_LOOKBACK SECOND/, 'within the lookback');
like($scan_sql, qr/FROM ktp_match_players mp WHERE mp\.match_id = m\.match_id\) AS roster/,
    'and counts who the match would aggregate');
unlike($scan_sql, qr/hlstats_Events_/, 'and never touches a MyISAM event table');
unlike(body_of('hlstats.pl', 'ktpReportUnaggregatedMatches'), qr/INSERT|UPDATE|execNonQuery/,
    'it reports and never repairs');
like($SOURCE{'hlstats.pl'}, qr/unaggregated_matches=\$g_ktp_unaggregated_count/,
    'the count rides the KTP_HEALTH line the ingest monitor reads');

reset_state();
@query_results = ([
    { match_id => 'KTP-CANCEL', halves => 1, open_halves => 0, end_status => 'cancelled', roster => 0, idle => 4000 },
    { match_id => 'KTP-NOAGG', halves => 2, open_halves => 0, end_status => 'completed', roster => 8, idle => 4000 },
    { match_id => 'KTP-EXPIRED', halves => 1, open_halves => 0, end_status => 'expired', roster => 0, idle => 4000 },
]);
is(ktpReportUnaggregatedMatches(), 2, 'an ended match with no enemy frag is not reported');
is(scalar(grep { /KTP-CANCEL/ } @alarms), 0, 'so an ordinary cancel raises nothing');
like(join("\n", @alarms), qr/match KTP-NOAGG .*arrived but the aggregation did not land/,
    'an end that arrived for a rostered match with no totals is still reported, as a failed aggregation');
like(join("\n", @alarms), qr/match KTP-EXPIRED .*end_status expired.*never arrived/,
    'and an expired match is a lost end even with nobody rostered');

reset_state();
$g_ktpUnaggregatedSeeded = 0;
@query_results = ([$row, { %$row, match_id => 'KTP-LOST-2' }]);
is(ktpReportUnaggregatedMatches(), 0, 'the first scan after a start reports nothing per match');
is(scalar(@alarms), 1, 'only one summary of what was already missing');
like($alarms[0] // '', qr/^KTP_MATCH_UNAGGREGATED 2 match\(es\) .*already lacked totals when this process started: KTP-LOST-1, KTP-LOST-2/,
    'naming them');
is($g_ktp_unaggregated_count, 0, 'without moving the health counter');
@query_results = ([$row, { %$row, match_id => 'KTP-LOST-3' }]);
is(ktpReportUnaggregatedMatches(), 1, 'a match that goes quiet later is reported as usual');
like($alarms[1] // '', qr/match KTP-LOST-3 /, 'by itself');

reset_state();
$g_ktpUnaggregatedSeeded = 0;
@query_results = ([]);
ktpReportUnaggregatedMatches();
is(scalar(@alarms), 0, 'control: a clean start summarises nothing');

# The counters never fall, so the line must print on a change, not while one is non-zero.
my ($health_block) = ($SOURCE{'hlstats.pl'} =~ /(if \(\$g_ktp_lasthealth \+ 300 < \$ev_daemontime\).*?\n\t\t\})/s);
like($health_block // '', qr/\$health ne \$g_ktp_last_health_line/, 'the health line prints only when it changed');
like($health_block // '', qr/\$g_ktp_last_health_line = \$health;\s+&printEvent\("KTP_HEALTH", \$health, 1\);/,
    'and remembers what it printed');

# --- 7. the late-headshot refresh is gated on a recent boundary ----------------
reset_state();
ok(!ktpBoundaryIsRecent($A, $NOW), 'no boundary seen: no refresh');
$g_ktpLastBoundaryAt{$A} = $NOW;
ok(ktpBoundaryIsRecent($A, $NOW + $KTP_LATE_HEADSHOT_WINDOW), 'inside the window: refresh');
ok(!ktpBoundaryIsRecent($A, $NOW + $KTP_LATE_HEADSHOT_WINDOW + 1), 'past it: none');
ok(!ktpBoundaryIsRecent($B, $NOW), 'and the window is per server');
like($SOURCE{'hlstats.pl'},
    qr/!defined\(\$g_ktpMatchContext\{\$s_addr\}\) &&\s+ktpBoundaryIsRecent\(\$s_addr, time\(\)\)\) \{\s+ktpRefreshLateHeadshots\(/,
    'the refresh call site is behind the gate');
like(body_of('hlstats.pl', 'doEvent_KTPHalfEnd'), qr/\$g_ktpLastBoundaryAt\{\$s_addr\} = time\(\);/,
    'a half end stamps the window too');

done_testing();
