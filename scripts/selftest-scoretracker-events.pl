#!/usr/bin/perl
#
# KTPScoreTracker's log lines reach the daemon's own handling, not the stock
# fallbacks. KTP_CAPOUT_RECOVERY and _FAILED are stored in ktp_capout_recoveries,
# the record of a final score the plugin changed. KTP_CP_CAPTURED, ktp_cap_score
# and ktp_cap_summary are consumed without a row, because stats_logging already
# stores the same facts; as generic actions they would raise an unresolved-action
# alarm for every capture.
#
# Three halves: the dispatch chain routes each line to its branch (run against the
# chain's own regexes, in source order), the shipped handler builds the INSERT
# from the line as getProperties parses it, and migration 057 creates exactly the
# columns the handler writes.
#
#   perl scripts/selftest-scoretracker-events.pl        # exit 0 = pass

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
my $source = slurp("$DIR/hlstats.pl");

sub body_of {
    my ($name) = @_;
    my ($body) = ($source =~ /\nsub \Q$name\E\s*\{(.*?)\n\}/s);
    die "could not extract sub $name from hlstats.pl" if (!defined($body));
    return $body;
}

# Lines exactly as KTPScoreTracker 1.1.9 formats them (log_message, no prefix).
my $MID = "1772072225-ATL5";
my %LINE = (
    recovery => qq{KTP_CAPOUT_RECOVERY (team "Allies") (bonus "60") (old_score "12") (new_score "72") (cps "5") (matchid "$MID") (elapsed "0.031")},
    failed   => qq{KTP_CAPOUT_RECOVERY_FAILED (team "Axis") (bonus "1000") (matchid "$MID")},
    cp       => qq{KTP_CP_CAPTURED (cp "3") (name "POINT_ANZIO_PLAZA") (new_owner "2") (old_owner "1") (matchid "$MID")},
    score    => qq{"kroD-<17><STEAM_0:1:443810><Axis>" triggered "ktp_cap_score" (cp "3") (cpname "POINT_ANZIO_PLAZA") (points "2") (matchid "$MID")},
    summary  => qq{"kroD-<17><STEAM_0:1:443810><Axis>" triggered "ktp_cap_summary" (captures "5") (cappoints "12") (matchid "$MID")},
);

# --- 1. dispatch: which top-level branch takes each line -----------------------
# Every `} elsif ($s_output =~ /.../)` of the main chain, in source order. Branches
# gated on another game first are skipped; none of them can see a DoD server.
my @chain;
while ($source =~ /^\t\t\} elsif \(\$s_output =~ \/((?:\\.|[^\\\/])*)\/([a-z]*)\s*\)/mg) {
    my ($re, $flags) = ($1, $2);
    my $compiled = eval "qr/\$re/$flags";
    die "chain regex did not compile: $@\n$re" if (!$compiled);
    push(@chain, { re => $compiled, text => $re });
}
cmp_ok(scalar(@chain), '>=', 30, "control: the main dispatch chain was read (" . scalar(@chain) . " branches)");

sub first_branch {
    my ($line) = @_;
    for my $b (@chain) {
        return $b->{text} if ($line =~ $b->{re});
    }
    return "";
}

like(first_branch($LINE{recovery}), qr/\^KTP_CAPOUT_RECOVERY\(_FAILED\)\?/,
    "KTP_CAPOUT_RECOVERY reaches the capout branch");
like(first_branch($LINE{failed}), qr/\^KTP_CAPOUT_RECOVERY\(_FAILED\)\?/,
    "KTP_CAPOUT_RECOVERY_FAILED reaches the same branch");
like(first_branch($LINE{cp}), qr/\^KTP_CP_CAPTURED/, "KTP_CP_CAPTURED reaches its own branch");
like(first_branch($LINE{score}), qr/ktp_cap_score\|ktp_cap_summary/,
    "ktp_cap_score reaches the ScoreTracker branch, ahead of the generic player-action one");
like(first_branch($LINE{summary}), qr/ktp_cap_score\|ktp_cap_summary/,
    "ktp_cap_summary reaches the ScoreTracker branch");

# Controls: neighbours must still route where they did.
like(first_branch(qq{KTP_SCORE_EVENT (matchid "$MID") (half "1")}), qr/\^KTP_SCORE_EVENT/,
    "control: stats_logging's KTP_SCORE_EVENT still reaches its branch");
unlike(first_branch(qq{"P<2><STEAM_0:1:2><Allies>" triggered "cap_break" (matchid "$MID")}),
    qr/ktp_cap_score/, "control: a stats_logging player action is not taken by the ScoreTracker branch");
unlike(first_branch(qq{"P<2><STEAM_0:1:2><Allies>" triggered "ktp_cap_scores" (matchid "$MID")}),
    qr/ktp_cap_score/, "control: a near-miss action name is not taken either");
unlike(first_branch(qq{KTP_CAPOUT_RECOVERYX (team "Allies")}), qr/KTP_CAPOUT_RECOVERY/,
    "control: a near-miss marker name is not taken by the capout branch");

# The outcome comes from the optional suffix group of that branch's own regex.
{
    my ($capout) = grep { $_->{text} =~ /^\^KTP_CAPOUT_RECOVERY/ } @chain;
    ok($capout, "the capout branch regex was found");
    ok($LINE{failed} =~ $capout->{re} && defined($1), "_FAILED sets the suffix group (outcome failed)");
    ok($LINE{recovery} =~ $capout->{re} && !defined($1), "a plain recovery leaves it unset (outcome awarded)");
    like($source, qr/my \$outcome = defined\(\$1\) \? "failed" : "awarded";/,
        "the branch maps that group to the outcome");
}

# --- 2. the shipped handler, collaborators stubbed -----------------------------
our (%g_servers, %g_ktpMatchContext, $s_addr, @sql, @queries, $query_half, $exec_rv);
$s_addr = "10.0.0.1:27015";
sub execNonQuery { push(@sql, $_[0]); return $exec_rv; }
sub quoteSQL { my ($v) = @_; $v =~ s/'/''/g; return $v; }
{
    package FakeResult;
    sub new { my ($c, $v) = @_; return bless({ v => $v }, $c); }
    sub fetchrow_array { my ($s) = @_; return defined($s->{v}) ? ($s->{v}) : (); }
    sub finish { return 1; }
}
sub doQuery { push(@queries, $_[0]); return FakeResult->new($query_half); }
{
    no strict 'vars';
    no warnings 'redefine';
    eval "sub getProperties {" . body_of('getProperties') . "\n}\n"
       . "sub ktpNumOrNull {" . body_of('ktpNumOrNull') . "\n}\n"
       . "sub doEvent_KTPCapoutRecovery {" . body_of('doEvent_KTPCapoutRecovery') . "\n}\n1;"
        or die "handler eval failed: $@";
}

sub props_of {
    my ($line) = @_;
    my ($tail) = ($line =~ /^KTP_\w+\s+(.*)$/) or die "not a marker line: $line";
    return { getProperties($tail) };
}

# Column name -> SQL literal for the one INSERT a call produced.
sub run_handler {
    my ($outcome, $p, %opt) = @_;
    @sql = (); @queries = ();
    $exec_rv = exists($opt{exec_rv}) ? $opt{exec_rv} : 1;
    $query_half = $opt{query_half};
    %g_servers = ($s_addr => { id => 9, map => "dod_anzio" });
    %g_ktpMatchContext = ();
    $g_ktpMatchContext{$s_addr} = $opt{ctx} if ($opt{ctx});
    my $status = doEvent_KTPCapoutRecovery($outcome, $p);
    return (undef, $status) if (@sql != 1);
    my ($cols, $vals) = ($sql[0] =~ /INSERT INTO ktp_capout_recoveries\s*\((.*?)\)\s*VALUES\s*\((.*)\)\s*$/s)
        or return (undef, "unparsed SQL");
    my @c = map { s/^\s+|\s+$//gr } split(/,/, $cols);
    my @v = map { s/^\s+|\s+$//gr } split(/,/, $vals);
    return (undef, "column/value count " . scalar(@c) . "/" . scalar(@v)) if (@c != @v);
    my %row;
    @row{@c} = @v;
    return (\%row, $status);
}

my $live = { match_id => $MID, half_num => 2 };
my ($row, $status);

($row, $status) = run_handler("awarded", props_of($LINE{recovery}), ctx => $live);
ok($row, "an awarded recovery produces one parseable INSERT") or diag($status);
is($row->{server_id}, 9, "server id from the server record");
is($row->{match_id}, "'$MID'", "match id from the line");
is($row->{half}, 2, "half from the live context");
is($row->{half_source}, "'context'", "and says so");
is($row->{outcome}, "'awarded'", "outcome awarded");
is($row->{team}, "'Allies'", "team as logged");
is($row->{bonus}, 60, "bonus");
is($row->{old_score}, 12, "old score");
is($row->{new_score}, 72, "new score");
is($row->{cps}, 5, "control point count");
is($row->{elapsed}, 0.031, "elapsed since the last flip");
is($row->{map_name}, "'dod_anzio'", "the server's map");
is($row->{event_time}, "NOW()", "receipt time: the line carries no producer epoch");
is(scalar(@queries), 0, "a live context needs no lookup");
like($status, qr/^Capout recovery awarded: match=\Q$MID\E half=2 team=Allies bonus=60$/, "status line");

($row, $status) = run_handler("failed", props_of($LINE{failed}), ctx => $live);
ok($row, "a failed recovery is stored too") or diag($status);
is($row->{outcome}, "'failed'", "outcome failed");
is($row->{team}, "'Axis'", "its team");
is($row->{bonus}, 1000, "its bonus");
is($row->{$_}, "NULL", "a failed line carries no $_, so it is NULL, never 0")
    for qw(old_score new_score cps elapsed);

# The half end arrived first: the context is gone, so the newest half is looked up.
($row, $status) = run_handler("awarded", props_of($LINE{recovery}), query_half => 1);
is($row->{half}, 1, "no context: half from ktp_matches");
is($row->{half_source}, "'interval'", "and says so");
is(scalar(@queries), 1, "one lookup");
like($queries[0] // "", qr/FROM ktp_matches\s+WHERE match_id = '\Q$MID\E' AND server_id = 9\s+ORDER BY start_time DESC/,
    "scoped to this match on this server, newest half first");

($row) = run_handler("awarded", props_of($LINE{recovery}), ctx => { match_id => "OTHER-1", half_num => 1 },
    query_half => 2);
is($row->{half_source}, "'interval'", "a context for another match is not trusted");
is($row->{half}, 2, "the lookup answers instead");

($row, $status) = run_handler("awarded", props_of($LINE{recovery}), query_half => undef);
ok($row, "no context and no interval: still stored") or diag($status);
is($row->{half}, "NULL", "half unknown is NULL");
is($row->{half_source}, "NULL", "and so is its source");

# Refusals: nothing is written, and the status says why.
my %bad = (
    "a missing matchid"  => qq{KTP_CAPOUT_RECOVERY (team "Allies") (bonus "60") (matchid "")},
    "a spectator team"   => qq{KTP_CAPOUT_RECOVERY (team "Spectators") (bonus "60") (matchid "$MID")},
    "a zero bonus"       => qq{KTP_CAPOUT_RECOVERY (team "Allies") (bonus "0") (matchid "$MID")},
    "a non-numeric bonus"=> qq{KTP_CAPOUT_RECOVERY (team "Allies") (bonus "60x") (matchid "$MID")},
);
for my $what (sort keys %bad) {
    ($row, $status) = run_handler("awarded", props_of($bad{$what}), ctx => $live);
    ok(!$row && @sql == 0, "$what writes nothing");
    like($status, qr/^Capout recovery dropped: /, "$what is reported as dropped");
}

($row) = run_handler("awarded",
    props_of(qq{KTP_CAPOUT_RECOVERY (team "Allies") (bonus "60") (old_score "abc") (new_score "") (cps "5") (matchid "$MID") (elapsed "-1")}),
    ctx => $live);
is($row->{old_score}, "NULL", "a malformed score is NULL, not 0");
is($row->{new_score}, "NULL", "an empty score is NULL");
is($row->{elapsed}, "NULL", "a negative elapsed is NULL");
is($row->{cps}, 5, "control: the well-formed field beside them is kept");
($row) = run_handler("awarded",
    props_of(qq{KTP_CAPOUT_RECOVERY (team "Allies") (bonus "60") (cps "300") (matchid "$MID")}), ctx => $live);
is($row->{cps}, "NULL", "a control-point count outside TINYINT UNSIGNED is NULL, not a failed INSERT");
($row, $status) = run_handler("awarded",
    props_of(qq{KTP_CAPOUT_RECOVERY (team "Allies") (bonus "60") (matchid "} . ("M" x 65) . qq{")}), ctx => $live);
ok(!$row && @sql == 0, "a match id longer than the column writes nothing");
like($status, qr/^Capout recovery dropped: matchid longer than 64/, "and says why");

($row, $status) = run_handler("awarded", props_of($LINE{recovery}), ctx => $live, exec_rv => undef);
like($status, qr/^Capout recovery SQL failed$/, "a failed write says so instead of reporting success");

# --- 3. the migration creates what the handler writes --------------------------
{
    my $mig = slurp("$DIR/../sql/migrate_057_capout_recoveries.sql");
    like($mig, qr/\A-- ENGINE: mysql /, "migration 057 declares its engine on line 1");
    like($mig, qr/^-- GRANTS: /m, "and says who may read the table");
    my ($body) = ($mig =~ /CREATE TABLE IF NOT EXISTS ktp_capout_recoveries \((.*?)\n\) ENGINE=InnoDB/s);
    ok($body, "it creates ktp_capout_recoveries");
    my @created = grep { !/^(?:id|created_at|PRIMARY|KEY|UNIQUE|--)$/ }
        map { /^\s*(\S+)/ ? $1 : () } split(/\n/, $body // "");
    my ($listed) = ($source =~ /ktp_capout_recoveries => \[qw\((.*?)\)\]/s);
    my @written = split(' ', $listed // "");
    ok(@written, "the startup schema check lists the table's columns");
    is_deeply([sort @created], [sort @written],
        "the migration's columns are exactly the ones the schema check names");
    my ($insert_cols) = ($source =~ /INSERT INTO ktp_capout_recoveries\s*\((.*?)\)\s*VALUES/s);
    is_deeply([sort map { s/^\s+|\s+$//gr } split(/,/, $insert_cols // "")], [sort @written],
        "and the handler's INSERT names those same columns");
    like($body, qr/\bteam ENUM\('Allies','Axis'\) NOT NULL/, "team admits only the two sides the handler accepts");
    like($body, qr/\boutcome ENUM\('awarded','failed'\) NOT NULL/, "outcome admits the two the dispatcher passes");
}

done_testing();
