#!/usr/bin/perl
# A game server that restarts inside a half is reported, per stream, because its rows are not.
#
# The damage, shot and shot-miss ledgers each dedup on a key that includes the
# producer's per-stream sequence, which starts again at 1 in a new game-server
# process. If the same match and half carry on (a crash, then the same queue id
# replayed on the same server), every new row numbered at or below that stream's
# old high-water mark collides with a stored row and ON DUPLICATE KEY UPDATE
# id=id discards it. Nothing in the insert's return can show that, so the daemon
# watches each stream for a sequence that goes back while the producer clock
# moves forward, and raises an alarm naming the stream, match and half.
#
# Runs the SHIPPED ktpNoteProducerSequence, ktpEvictSequenceMarks and the three
# handlers lifted out of hlstats.pl; the context proof and SQL layer are stubs.
#
#   perl scripts/selftest-producer-sequence-restart.pl        # exit 0 = pass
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

my $SOURCE = slurp("$DIR/hlstats.pl");

sub body_of {
    my ($name) = @_;
    my ($body) = ($SOURCE =~ /\nsub \Q$name\E\s*\{(.*?)\n\}/s);
    die "could not extract sub $name" if (!defined($body));
    return "sub $name {$body\n}\n";
}

our (%g_servers, %g_ktpMatchContext, %g_ktpProducerSequenceHigh, %g_ktpSequenceRestarts,
     %g_ktpAcceptedCaptureManifests, @g_ktpShotQueue, @g_ktpShotMissQueue,
     $g_ktp_shot_queue_size, $g_ktp_shot_miss_queue_size, $KTP_CONTEXT_MAX_IDLE,
     $s_addr, @sql, @alarms, @warned, $context_error);
($KTP_CONTEXT_MAX_IDLE) = ($SOURCE =~ /^our \$KTP_CONTEXT_MAX_IDLE\s*=\s*(\d+)\s*;/m);
$g_ktp_shot_queue_size = 1000;
$g_ktp_shot_miss_queue_size = 1000;
$context_error = '';

my $A = '127.0.0.1:27015';
my $B = '127.0.0.1:27016';
%g_servers = ($A => { id => 42 }, $B => { id => 43 });

sub quoteSQL { my ($v) = @_; $v =~ s/\\/\\\\/g; $v =~ s/'/\\'/g; return $v; }
sub execNonQuery { push(@sql, $_[0]); return 1; }
sub printAlarm { push(@alarms, join(' ', @_[0, 1])); return 1; }
sub ktpIntOrNull { return defined($_[0]) ? int($_[0]) : 'NULL'; }
sub ktpHasExplicitProducerContext { return defined($_[0]) && $_[0] ne '' && $_[0] ne '-'; }
sub ktpWarnProducerClock { push(@warned, $_[1]); return; }
sub ktpResolveShotTargetPlayerId { return undef; }
sub ktpReportBatchRetry { return; }
sub ktpResolveValidatedProducerEventContext {
    my ($matchid, $half) = @_;
    return (undef, undef, $context_error, undef) if ($context_error ne '');
    return ($half, 'dod_anzio', '', 'interval');
}

{
    no strict 'vars';
    my $code = join('', map { body_of($_) } qw(ktpNoteProducerSequence ktpEvictSequenceMarks
        ktpCaptureContextKey doEvent_KTPDamage doEvent_KTPShot flushShotEvents
        doEvent_KTPShotMiss flushShotMissEvents));
    eval "$code\n1;" or die "lifted source did not compile: $@";
}

sub reset_state {
    %g_ktpProducerSequenceHigh = ();
    %g_ktpSequenceRestarts = (damage => 0, shot => 0, shot_miss => 0);
    @g_ktpShotQueue = (); @g_ktpShotMissQueue = ();
    @sql = (); @alarms = (); @warned = ();
    $context_error = '';
    $s_addr = $A;
    %g_ktpAcceptedCaptureManifests = ();
    for my $addr ($A, $B) {
        for my $half (1, 2) {
            $g_ktpAcceptedCaptureManifests{join("\x1e", $addr, '1.3-42-ny', $half)} =
                { schema => 26, shot => 1, shot_miss => 1 };
        }
    }
}

sub seen { return ktpNoteProducerSequence('damage', @_); }

# --- one process: nothing to report ---------------------------------------------
reset_state();
seen('1.3-42-ny', 1, $_, 1800000000 + $_) for (5, 9, 14, 20);
is(scalar(@alarms), 0, 'rising sequence and clock raise nothing');
seen('1.3-42-ny', 1, 20, 1800000020);
is(scalar(@alarms), 0, 'an exact replay of the newest line raises nothing');
seen('1.3-42-ny', 1, 9, 1800000009);
seen('1.3-42-ny', 1, 6, 1800000003);
is(scalar(@alarms), 0, 'a resent or late line carries its original clock and raises nothing');
seen('1.3-42-ny', 1, 25, 1800000025);
seen('1.3-42-ny', 1, 24, 1800000025);
is(scalar(@alarms), 0, 'a reorder inside one clock second raises nothing');

# --- the producer restarts inside the half ------------------------------------
is(seen('1.3-42-ny', 1, 1, 1800000400), 1, 'a sequence back at 1 with a later clock is a restart');
is(scalar(@alarms), 1, 'one alarm');
like($alarms[0], qr/^KTP_SEQUENCE_RESTART /, 'under its own code');
like($alarms[0], qr/match 1\.3-42-ny half 1: damage sequence/, 'naming the match, half and stream');
like($alarms[0], qr/server \Q$A\E/, 'and the server');
like($alarms[0], qr/up to 25 /, 'and how far the collisions can reach');
is($g_ktpSequenceRestarts{damage}, 1, 'counted for the KTP_HEALTH line under its stream');

seen('1.3-42-ny', 1, 26, 1800000024);
seen('1.3-42-ny', 1, $_, 1800000400 + $_) for (2, 3, 7, 30, 31);
is(scalar(@alarms), 1,
    'a straggler from the old process (higher sequence, older clock) does not become the mark');

seen('1.3-42-ny', 1, 2, 1800000900);
is(scalar(@alarms), 2, 'control: a second restart in the same half is reported too');
is($g_ktpSequenceRestarts{damage}, 2, 'and counted');

# --- keys are independent -------------------------------------------------------
reset_state();
seen('1.3-42-ny', 1, 50, 1800000050);
seen('1.3-42-ny', 2, 1, 1800000900);
is(scalar(@alarms), 0, 'half 2 starting at 1 is not a restart of half 1');
seen('1.3-77-ny', 1, 1, 1800000900);
is(scalar(@alarms), 0, 'another match is not one either');
$s_addr = $B;
seen('1.3-42-ny', 1, 1, 1800000900);
is(scalar(@alarms), 0, 'nor is the same match id on another server');
$s_addr = $A;
ktpNoteProducerSequence('shot', '1.3-42-ny', 1, 1, 1800000900);
is(scalar(@alarms), 0, 'nor is another stream, which has its own counter, starting low');

# --- malformed input is ignored, not alarmed on ----------------------------------
reset_state();
seen('1.3-42-ny', 1, 50, 1800000050);
seen('1.3-42-ny', 1, 0, 1800000900);
seen('1.3-42-ny', 1, 'x', 1800000900);
seen('1.3-42-ny', 1, 3, undef);
is(scalar(@alarms), 0, 'sequence 0, a non-number or a missing clock is not evidence');

# --- the bound evicts by age, then by least recently seen -------------------------
reset_state();
seen('live-match', 1, 50, 1800000050);
for my $i (1 .. 511) {
    my $key = join("\x1e", 'damage', $A, "old-$i", 1);
    $g_ktpProducerSequenceHigh{$key} = { seq => 9, epoch => 1, seen => time() - $KTP_CONTEXT_MAX_IDLE - 60 };
}
is(scalar(keys %g_ktpProducerSequenceHigh), 512, 'control: the table is at its bound');
seen('new-match', 1, 1, 1800000100);
is(scalar(keys %g_ktpProducerSequenceHigh), 2, 'a new key evicts every mark idle past the context ceiling');
seen('live-match', 1, 1, 1800000400);
is(scalar(@alarms), 1, 'and a live half keeps its mark through the eviction, so its restart is still seen');

reset_state();
my $now = time();
for my $i (1 .. 512) {
    my $key = join("\x1e", 'damage', $A, "busy-$i", 1);
    $g_ktpProducerSequenceHigh{$key} = { seq => 9, epoch => 1, seen => $now - 1000 + $i };
}
seen('new-match', 1, 1, 1800000100);
is(scalar(keys %g_ktpProducerSequenceHigh), 512, 'with every mark live, the table stays at its bound');
ok(!exists($g_ktpProducerSequenceHigh{join("\x1e", 'damage', $A, 'busy-1', 1)}),
    'by dropping only the least recently seen mark');
ok(exists($g_ktpProducerSequenceHigh{join("\x1e", 'damage', $A, 'busy-2', 1)}),
    'and keeping the rest');

# --- through the shipped handlers --------------------------------------------------
reset_state();
my @hit = (1, 2, 'garand', 50, 50, 1, 10.5);
like(doEvent_KTPDamage(@hit, 1800000100, '1.3-42-ny', 1, 40), qr/^Damage logged/, 'a hit is logged');
like(doEvent_KTPDamage(@hit, 1800000500, '1.3-42-ny', 1, 1), qr/^Damage logged/,
    'a hit from a restarted producer is still written');
is(scalar(@alarms), 1, 'and the damage handler raises the restart alarm');
like($sql[-1], qr/ON DUPLICATE KEY UPDATE id=id\s*$/, 'the damage key and insert are unchanged');

sub shot {
    my ($epoch, $seq) = @_;
    return doEvent_KTPShot(7, 3, '10 20 30', 90, 0, 0, 'dod_anzio', 12.5, $epoch,
        '1.3-42-ny', 1, $seq);
}
like(shot(1800000100, 80), qr/^Shot queued/, 'a shot is queued');
like(shot(1800000500, 2), qr/^Shot queued/, 'a shot from a restarted producer is still queued');
is(scalar(@alarms), 2, 'and the shot handler raises its own alarm');
like($alarms[-1], qr/half 1: shot sequence went back to 2 after reaching 80/, 'naming the shot stream');
is($g_ktpSequenceRestarts{shot}, 1, 'counted under shot');
flushShotEvents();
like($sql[-1], qr/INSERT INTO ktp_shot_events.*ON DUPLICATE KEY UPDATE id=id\s*$/s,
    'the shot batch still flushes through the unchanged key');

sub miss {
    my ($epoch, $seq) = @_;
    return doEvent_KTPShotMiss(7, { matchid => '1.3-42-ny', half => 1, weapon_id => 3,
        sequence => $seq, shot_sequence => $seq, event_epoch => $epoch, game_time => 12.5,
        cmd_traces_any => 1 });
}
like(miss(1800000100, 60), qr/^Shot miss queued/, 'a shot miss is queued');
like(miss(1800000500, 3), qr/^Shot miss queued/, 'a miss from a restarted producer is still queued');
is(scalar(@alarms), 3, 'and the shot-miss handler raises its own alarm');
like($alarms[-1], qr/half 1: shot_miss sequence went back to 3 after reaching 60/,
    'naming the shot_miss stream');
is($g_ktpSequenceRestarts{shot_miss}, 1, 'counted under shot_miss');

reset_state();
$context_error = 'no matching ktp_matches interval';
doEvent_KTPDamage(@hit, 1800000100, '1.3-42-ny', 1, 40);
shot(1800000100, 80);
miss(1800000100, 60);
is(scalar(keys %g_ktpProducerSequenceHigh), 0,
    'an unproven producer context is tracked in no stream: its row is outside the key');

# --- wiring in the shipped file -------------------------------------------------
my ($loop_at) = ($SOURCE =~ /(.*?)^while \(\$loop = &getLine\(\)\) \{/ms);
like($loop_at, qr/^%g_ktpProducerSequenceHigh = \(\);/m, 'the marks are initialised above the main loop');
like($loop_at, qr/^%g_ktpSequenceRestarts = \(damage => 0, shot => 0, shot_miss => 0\);/m,
    'and so are the per-stream counters');
for my $stream (qw(damage shot shot_miss)) {
    like($SOURCE, qr/"\Q$stream\E_seq_restarts="\.\(\$g_ktpSequenceRestarts\{\Q$stream\E\} \|\| 0\)/,
        "the $stream count rides the KTP_HEALTH line");
}
like($SOURCE, qr/\$g_ktp_unaggregated_count \|\| \$restarts\)/,
    'and a restart in any stream is enough to print that line');
unlike(body_of('ktpEvictSequenceMarks'), qr/%g_ktpProducerSequenceHigh = \(\)/,
    'the bound never wipes every mark at once');
unlike($SOURCE, qr/selftest_sentinel_not_in_source/, 'control: an absent token does not match');

done_testing();
