#!/usr/bin/perl
# A game server that restarts inside a half is reported, because its damage is not.
#
# The damage ledger's dedup key includes the producer's sequence, which starts
# again at 1 in a new game-server process. If the same match and half carry on
# (a crash, then the same queue id replayed on the same server), every new hit
# numbered at or below the old high-water mark collides with a stored row and
# ON DUPLICATE KEY UPDATE id=id discards it. Nothing in the insert's return can
# show that, so the daemon watches for a sequence that goes back while the
# producer clock moves forward, and raises an alarm naming the match and half.
#
# Runs the SHIPPED ktpNoteDamageSequence and doEvent_KTPDamage lifted out of
# hlstats.pl; the context proof and SQL layer are stubs.
#
#   perl scripts/selftest-damage-sequence-restart.pl        # exit 0 = pass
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

our (%g_servers, %g_ktpMatchContext, %g_ktpDamageSequenceHigh,
     $g_ktp_damage_seq_restart_count, $s_addr, @sql, @alarms, @warned,
     $context_error);
$g_ktp_damage_seq_restart_count = 0;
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
sub ktpResolveValidatedProducerEventContext {
    my ($matchid, $half) = @_;
    return (undef, undef, $context_error, undef) if ($context_error ne '');
    return ($half, 'dod_anzio', '', 'interval');
}

{
    no strict 'vars';
    my $code = body_of('ktpNoteDamageSequence') . body_of('doEvent_KTPDamage');
    eval "$code\n1;" or die "lifted source did not compile: $@";
}

sub reset_state {
    %g_ktpDamageSequenceHigh = ();
    $g_ktp_damage_seq_restart_count = 0;
    @sql = (); @alarms = (); @warned = ();
    $context_error = '';
    $s_addr = $A;
}

sub seen { return ktpNoteDamageSequence(@_); }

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
like($alarms[0], qr/^KTP_DAMAGE_SEQUENCE_RESTART /, 'under its own code');
like($alarms[0], qr/match 1\.3-42-ny half 1:/, 'naming the match and the half');
like($alarms[0], qr/server \Q$A\E/, 'and the server');
like($alarms[0], qr/up to 25 /, 'and how far the collisions can reach');
is($g_ktp_damage_seq_restart_count, 1, 'counted for the KTP_HEALTH line');

seen('1.3-42-ny', 1, 26, 1800000024);
seen('1.3-42-ny', 1, $_, 1800000400 + $_) for (2, 3, 7, 30, 31);
is(scalar(@alarms), 1,
    'a straggler from the old process (higher sequence, older clock) does not become the mark');
is(scalar(@alarms), 1, 'and the new process numbering upward is not a second restart');

seen('1.3-42-ny', 1, 2, 1800000900);
is(scalar(@alarms), 2, 'control: a second restart in the same half is reported too');
is($g_ktp_damage_seq_restart_count, 2, 'and counted');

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

# --- malformed input is ignored, not alarmed on ----------------------------------
reset_state();
seen('1.3-42-ny', 1, 50, 1800000050);
seen('1.3-42-ny', 1, 0, 1800000900);
seen('1.3-42-ny', 1, 'x', 1800000900);
seen('1.3-42-ny', 1, 3, undef);
is(scalar(@alarms), 0, 'sequence 0, a non-number or a missing clock is not evidence');

# --- through the shipped damage handler ------------------------------------------
reset_state();
my @hit = (1, 2, 'garand', 50, 50, 1, 10.5);
like(doEvent_KTPDamage(@hit, 1800000100, '1.3-42-ny', 1, 40), qr/^Damage logged/, 'a hit is logged');
like(doEvent_KTPDamage(@hit, 1800000500, '1.3-42-ny', 1, 1), qr/^Damage logged/,
    'a hit from a restarted producer is still written');
is(scalar(@alarms), 1, 'and the handler raises the restart alarm');
like($sql[-1], qr/ON DUPLICATE KEY UPDATE id=id\s*$/, 'the key and the insert are unchanged');

reset_state();
$context_error = 'no matching ktp_matches interval';
doEvent_KTPDamage(@hit, 1800000100, '1.3-42-ny', 1, 40);
doEvent_KTPDamage(@hit, 1800000500, '1.3-42-ny', 1, 1);
is(scalar(@alarms), 0, 'an unproven producer context is not tracked: its row is outside the key');
is(scalar(keys %g_ktpDamageSequenceHigh), 0, 'and allocates nothing');

# --- wiring in the shipped file -------------------------------------------------
my ($loop_at) = ($SOURCE =~ /(.*?)^while \(\$loop = &getLine\(\)\) \{/ms);
like($loop_at, qr/^%g_ktpDamageSequenceHigh = \(\);/m, 'the mark is initialised above the main loop');
like($loop_at, qr/^\$g_ktp_damage_seq_restart_count = 0;/m, 'and so is the counter');
like($SOURCE, qr/damage_seq_restarts=\$g_ktp_damage_seq_restart_count/,
    'the count rides the KTP_HEALTH line');
like($SOURCE, qr/\$g_ktp_unaggregated_count \|\| \$g_ktp_damage_seq_restart_count\)/,
    'and a restart alone is enough to print that line');
unlike($SOURCE, qr/selftest_sentinel_not_in_source/, 'control: an absent token does not match');

done_testing();
