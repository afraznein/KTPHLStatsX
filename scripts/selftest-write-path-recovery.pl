#!/usr/bin/perl
# A database failure costs what it touches, and says so, without taking the
# daemon down or writing anything twice.
#
# Runs the shipped code for:
#   - doQuery: one retry, a report, and undef instead of die
#   - the KTP readers that must treat that undef as "could not prove"
#   - the per-row retry after a batch INSERT fails twice, on the stock
#     hlstats_Events_* batch and the three KTP batches
#   - per-half scores written at half end and at shutdown
#   - the damage ledger's duplicate guard (migration 055)
#
#   perl scripts/selftest-write-path-recovery.pl        # exit 0 = pass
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

# --- collaborators --------------------------------------------------------------
our ($db_conn, $g_sql_error_count, $g_sql_retry_count, $s_addr, %g_servers,
     %g_ktpMatchContext, %g_ktpProducerContextCache, %g_ktpScoreAccum,
     %g_eventtable_data, $ev_daemontime, @logged, @sql, $exec_return,
     $connects, @query_answers);
$g_sql_error_count = 0;
$g_sql_retry_count = 0;
$s_addr = '127.0.0.1:27015';
%g_servers = ($s_addr => { id => 42 });
$exec_return = 1;
$connects = 0;
$ev_daemontime = 0;

sub printEvent { push(@logged, join(' ', map { defined($_) ? $_ : '' } @_[0, 1])); return 1; }
sub printAlarm { return 1; }
sub doConnect { $connects++; return 1; }
sub quoteSQL { my ($v) = @_; $v =~ s/\\/\\\\/g; $v =~ s/'/\\'/g; return $v; }
sub execNonQuery { push(@sql, $_[0]); return $exec_return; }
sub ktpHasExplicitProducerContext { return 1; }
sub ktpResolveValidatedProducerEventContext { return (1, 'dod_anzio', '', 'test'); }
sub ktpWarnProducerClock { return; }
sub ktpIntOrNull { return defined($_[0]) ? int($_[0]) : 'NULL'; }

# A connection whose prepare/execute/do answers come from scripts.
{
    package FakeStatement;
    sub new { my ($class, $ok, $rows) = @_; return bless({ ok => $ok, rows => $rows || [] }, $class); }
    sub execute { return $_[0]->{ok} ? 1 : undef; }
    sub fetchrow_hashref { my ($self) = @_; return shift(@{$self->{rows}}); }
    sub fetchrow_array { return (); }
    sub finish { return 1; }
    package FakeConn;
    sub new { my ($class) = @_; return bless({ execs => [], rejects => qr/\A\z/, done => [], down => 0 }, $class); }
    sub ping { return 1; }
    sub prepare {
        my ($self, $q) = @_;
        my $ok = @{$self->{execs}} ? shift(@{$self->{execs}}) : 1;
        if (!$ok) { $DBI::errstr = 'Lost connection to MySQL server during query'; }
        return FakeStatement->new($ok);
    }
    sub do {
        my ($self, $q) = @_;
        push(@{$self->{done}}, $q);
        if ($self->{down} || $q =~ $self->{rejects}) {
            $DBI::errstr = "Data too long for column 'x' at row 1";
            return undef;
        }
        return 1;
    }
}
$DBI::errstr = '';

{
    no strict 'vars';
    my $code = body_of('HLstats.plib', 'doQuery')
        . body_of('hlstats.pl', 'ktpRetryBatchRows')
        . body_of('hlstats.pl', 'ktpReportBatchRetry')
        . body_of('hlstats.pl', 'flushEventTable')
        . body_of('hlstats.pl', 'ktpPersistMatchScores')
        . body_of('hlstats.pl', 'doEvent_KTPDamage')
        . body_of('hlstats.pl', 'ktpNoteProducerSequence')
        . body_of('hlstats.pl', 'ktpEvictSequenceMarks');
    eval "$code\n1;" or die "lifted source did not compile: $@";
}

# --- 1. doQuery retries once and reports instead of dying -----------------------
$db_conn = FakeConn->new();
ok(defined(doQuery('SELECT 1')), 'a read that works returns its handle');
is($g_sql_retry_count + $g_sql_error_count, 0, 'and counts nothing');

$db_conn->{execs} = [0, 1];
ok(defined(doQuery('SELECT 2')), 'a read that fails once is retried and returns');
is($g_sql_retry_count, 1, 'counted as a retry');
like($logged[-1], qr/^SQL_ERROR Read succeeded on retry/, 'and reported');

$db_conn->{execs} = [0, 0];
my $died = !eval { doQuery('SELECT 3 FROM ktp_matches'); 1 };
ok(!$died, 'a read that fails twice does not kill the process');
$db_conn->{execs} = [0, 0];
ok(!defined(doQuery('SELECT 3 FROM ktp_matches')), 'it returns undef');
is($g_sql_error_count, 2, 'and counts toward the sql_failed health counter');
like($logged[-1], qr/^SQL_ERROR Read failed twice .*SELECT 3 FROM ktp_matches/,
    'with the statement in the report');
unlike(body_of('HLstats.plib', 'doQuery'), qr/\bdie\b/, 'no die remains in doQuery');

# --- 2. the KTP readers treat undef as could-not-prove ---------------------------
{
    no strict 'vars';
    no warnings 'redefine';
    my $code = body_of('hlstats.pl', 'ktpResolveProducerEventContext')
        . body_of('hlstats.pl', 'ktpReopenReplayedHalfInterval')
        . body_of('hlstats.pl', 'ktpObjectiveExistingDisposition')
        . body_of('hlstats.pl', 'ktpGrenadeExistingDisposition');
    eval "$code\n1;" or die "lifted readers did not compile: $@";
    *doQuery = sub { return undef; };
}
my (undef, undef, $err) = ktpResolveProducerEventContext('KTP-1', 1, 1800000000);
is($err, 'event-time interval lookup failed', 'the interval proof fails closed');
is(ktpReopenReplayedHalfInterval('KTP-1', 'dod_anzio', 1, 42), 'interval lookup failed',
    'a replayed-half reopen does not guess');
is(ktpObjectiveExistingDisposition(42, { match_id => 'KTP-1', half => 1, attempt_id => 1, producer_sequence => 1 }),
    'lookup_failed', 'the objective dedup read reports its own failure');
is(ktpGrenadeExistingDisposition(42, { match_id => 'KTP-1', half => 1, entindex => 1, serial => 1, producer_sequence => 1 }),
    'lookup_failed', 'and so does the grenade one');
my $src = $SOURCE{'hlstats.pl'};
is(scalar(() = $src =~ /if \(\$disposition eq "lookup_failed"\);/g), 4,
    'both ledgers check it before and after their INSERT');
like($src, qr/my \$fc_seen_id;\n\t+if \(\$fc_skip\) \{/, 'the frag-context skip read is guarded');
like(body_of('hlstats.pl', 'ktpAssertActionsSeeded'), qr/if \(!\$result\) \{/,
    'and so is the startup actions check');

# --- 3. a failed batch is retried row by row and its cost reported -------------
$db_conn = FakeConn->new();
$db_conn->{rejects} = qr/'BAD'/;
my $head = 'INSERT INTO t (a) VALUES ';
my @rows = ("('1')", "('BAD')", "('3')", "('4')");
my ($stored, $lost, $first) = ktpRetryBatchRows($head, \@rows, ' ON DUPLICATE KEY UPDATE id=id');
is($stored, 3, 'one bad row costs one row: the other three are stored');
is($lost, 1, 'and one is lost');
like($first, qr/Data too long/, 'with the first error kept for the report');
is($db_conn->{done}[0], "INSERT INTO t (a) VALUES ('1') ON DUPLICATE KEY UPDATE id=id",
    'each row is sent with the batch head and tail');

$db_conn = FakeConn->new();
$db_conn->{down} = 1;
($stored, $lost) = ktpRetryBatchRows($head, [map { "('$_')" } 1 .. 100]);
is($stored, 0, 'a database that takes nothing stores nothing');
is($lost, 100, 'every row is counted lost');
is(scalar(@{$db_conn->{done}}), 3, 'after three refusals it stops asking');

$db_conn = FakeConn->new();
$db_conn->{rejects} = qr/'BAD'/;
%g_eventtable_data = (Frags => { query => 'INSERT INTO hlstats_Events_Frags (x) VALUES ',
    queue => ["('1')", "('BAD')", "('3')"], lastflush => 0 });
@logged = ();
$exec_return = undef;
flushEventTable('Frags');
$exec_return = 1;
like($logged[-1] // '', qr/^SQL_ERROR hlstats_Events_Frags batch INSERT failed -- per-row retry stored 2 of 3; 1 row\(s\) lost/,
    'the stock event batch now says what a failure cost');
is(scalar(@{$g_eventtable_data{Frags}{queue}}), 0, 'and its queue is still cleared');
@logged = ();
%g_eventtable_data = (Frags => { query => 'INSERT INTO hlstats_Events_Frags (x) VALUES ',
    queue => ["('1')"], lastflush => 0 });
flushEventTable('Frags');
is(scalar(@logged), 0, 'control: a batch that succeeds reports nothing');

for my $pair (['flushShotEvents', 'ktp_shot_events'], ['flushShotMissEvents', 'ktp_shot_miss_events'],
              ['flushPositionEvents', 'ktp_position_samples']) {
    my ($flush, $table) = @$pair;
    like(body_of('hlstats.pl', $flush),
        qr/ktpReportBatchRetry\("\Q$table\E", \$head, \\\@rows, \$tail\) if \(!defined\(\$rv\)\);/,
        "$flush retries its rows when the batch fails");
}

# --- 4. scores survive a half end and a shutdown, and add up across them ---------
our (@listed_players, @score_reads);
{
    no warnings 'redefine';
    *doQuery = sub {
        push(@score_reads, $_[0]);
        return undef if (!@listed_players);
        return FakeStatement->new(1, [map { { player_id => $_ } } @listed_players]);
    };
}
@sql = (); @score_reads = ();
@listed_players = (7, 8);
%g_ktpScoreAccum = ('KTP-9' => { 7 => { 1 => 4, 2 => 6 }, 8 => { 1 => 0, 2 => 2 } });
is(ktpPersistMatchScores('KTP-9', 1), 1, 'one statement for the half that ended');
like($score_reads[0], qr/SELECT player_id FROM ktp_match_players\s+WHERE match_id = 'KTP-9'/,
    'after reading which players the match aggregates');
like($sql[0], qr/SELECT mp\.match_id, mp\.player_id, 1,\s+NULL, NULL, NULL, NULL, NULL, NULL, CASE mp\.player_id WHEN 7 THEN 4 END/,
    'carrying only that half and only non-zero scores');
like($sql[0], qr/\(match_id, player_id, half, kills, deaths, headshots,\s+team_kills, suicides, damage, score\)/,
    'naming every count column, so none takes the 0 default');
like($sql[0], qr/FROM ktp_match_players mp\s+WHERE mp\.match_id = 'KTP-9'\s+AND mp\.player_id IN \(7\)/,
    'for players the match aggregates, so no row appears that aggregation would not make');
like($sql[0], qr/ON DUPLICATE KEY UPDATE score = COALESCE\(ktp_match_stats\.score, 0\) \+ VALUES\(score\)\s*$/,
    'adding to a stored score and touching nothing else');
ok(!exists($g_ktpScoreAccum{'KTP-9'}{7}{1}), 'what was written leaves memory');
is($g_ktpScoreAccum{'KTP-9'}{7}{2}, 6, 'and the half still running stays');

@sql = ();
is(ktpPersistMatchScores('KTP-9', 1), 0, 'writing the same half again writes nothing');
$g_ktpScoreAccum{'KTP-9'}{7}{1} = 12;
is(ktpPersistMatchScores('KTP-9', 1), 1, 'until more score arrives for it');
like($sql[0], qr/WHEN 7 THEN 12 END/, 'and then only the new score is added');

@sql = ();
is(ktpPersistMatchScores('KTP-9'), 1, 'at shutdown every remaining half is written');
like($sql[0], qr/, 2,\s+NULL.*WHEN 7 THEN 6 WHEN 8 THEN 2/s, 'both players of half 2');
ok(!exists($g_ktpScoreAccum{'KTP-9'}{7}) && !exists($g_ktpScoreAccum{'KTP-9'}{8}),
    'and a player with nothing left is dropped');
is(ktpPersistMatchScores('NOPE'), 0, 'control: a match with no scores writes nothing');

@sql = ();
@listed_players = (7);
%g_ktpScoreAccum = ('KTP-9' => { 7 => { 1 => 3 }, 9 => { 1 => 5 } });
is(ktpPersistMatchScores('KTP-9', 1), 1, 'a player not yet in ktp_match_players gets no row');
like($sql[0], qr/IN \(7\)/, 'only the listed one is written');
is($g_ktpScoreAccum{'KTP-9'}{9}{1}, 5, 'and the other keeps the score for a later write');

@sql = ();
@listed_players = ();
is(ktpPersistMatchScores('KTP-9', 1), -1, 'an unreadable player list writes nothing, and says so');
is($g_ktpScoreAccum{'KTP-9'}{9}{1}, 5, 'and drops nothing');

@sql = ();
@listed_players = (9);
$exec_return = undef;
is(ktpPersistMatchScores('KTP-9', 1), -1, 'a failed write reads as a failure');
is($g_ktpScoreAccum{'KTP-9'}{9}{1}, 5, 'and keeps the score for the next write');
$exec_return = 1;
my $aggregate = body_of('hlstats.pl', 'doEvent_KTPMatchEnd');
my ($per_half) = ($aggregate =~ /COALESCE\(s\.suicides, 0\), \$damage_expr, 0.*?ON DUPLICATE KEY UPDATE(.*?)"\);/s);
unlike($per_half // 'score', qr/score/, 'the aggregation upsert leaves a written score alone');
like($aggregate, qr/\) dmg ON p\.playerId = dmg\.playerId.*?ktpPersistMatchScores\(\$matchid, \$half_num\);\n\t\}/s,
    'a match end adds each half through the same helper, after that half is aggregated');
unlike($aggregate, qr/UPDATE ktp_match_stats SET score/, 'and never replaces a stored score');
like(body_of('hlstats.pl', 'doEvent_KTPHalfEnd'), qr/ktpPersistMatchScores\(\$matchid, \$half_num\);/,
    'a half end writes its half');
like(body_of('hlstats.pl', 'flushAll'), qr/ktpPersistMatchScores\(\$_\) foreach \(keys %g_ktpScoreAccum\);\n\t\t%g_ktpScoreAccum = \(\);/,
    'and shutdown writes before it clears');

# --- 5. the damage ledger ignores a retried duplicate ---------------------------
@sql = ();
$exec_return = 1;
my $st = doEvent_KTPDamage(1, 2, 'garand', 50, 50, 1, 10.5, 1800000000, 'KTP-1', 1, 77);
like($st, qr/^Damage logged/, 'a new hit is logged');
like($sql[0], qr/ON DUPLICATE KEY UPDATE id=id\s*$/, 'through an INSERT that no-ops on the key');
unlike($sql[0], qr/INSERT IGNORE/, 'not one that silences every other error');
$exec_return = undef;
$st = doEvent_KTPDamage(1, 2, 'garand', 50, 50, 1, 10.5, 1800000000, 'KTP-1', 1, 78);
is($st, 'Damage SQL failed', 'control: a real failure still reads as one');
$exec_return = 1;

my $mig = slurp("$DIR/../sql/migrate_055_damage_events_dedup.sql");
like($mig, qr/\A-- ENGINE: mysql /, 'migration 055 declares its engine on line 1');
like($mig, qr/ADD UNIQUE INDEX uniq_damage_producer_sequence \(server_id, producer_match_id, producer_half, \(NULLIF\(producer_sequence, 0\)\)\)/,
    'the key excludes sequence 0, which untracked and legacy hits share');
like($mig, qr/t1\.producer_sequence <> 0/, 'and the dedup never deletes a sequence-0 row');
for my $col (qw(attacker_id victim_id weapon damage game_time)) {
    like($mig, qr/AND t1\.\Q$col\E = t2\.\Q$col\E/,
        "the dedup deletes only a row whose $col matches too, so a reused sequence keeps both hits");
}
my $mig56 = slurp("$DIR/../sql/migrate_056_match_end_status.sql");
like($mig56, qr/\A-- ENGINE: mysql /, 'migration 056 declares its engine on line 1');
like($mig56, qr/ADD COLUMN end_status VARCHAR\(32\) DEFAULT NULL/, 'end_status is nullable');
unlike($mig56, qr/\bAFTER\b/, 'and appended, which keeps the add INSTANT on any MySQL 8');

done_testing();
