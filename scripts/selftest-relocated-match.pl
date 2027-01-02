#!/usr/bin/perl
# A match whose second half is played on another server under the same match id
# stays one match: each half is kept and the total is their sum.
#
# Runs the shipped doEvent_KTPMatchEnd against a small model of ktp_matches and
# ktp_match_stats. Rows that KTP_MATCH_START and KTP_HALF_END would write are
# seeded directly; kills per player per half stand in for the event tables.
#
#   perl scripts/selftest-relocated-match.pl        # exit 0 = pass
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
my $SRC = slurp("$DIR/hlstats.pl");

sub body_of {
    my ($name) = @_;
    my ($body) = ($SRC =~ /\nsub \Q$name\E\s*\{(.*?)\n\}/s);
    die "could not extract sub $name from hlstats.pl" if (!defined($body));
    return "sub $name {$body\n}\n";
}

our ($s_addr, %g_servers, %g_ktpScoreAccum, %g_ktpMatchContext, %g_ktpLastBoundaryAt,
     @match_rows, %kills, %stats, @logged);
my $A = '127.0.0.1:27015';
my $B = '127.0.0.1:27016';
%g_servers = ($A => { id => 1 }, $B => { id => 2 });
my $MID = 'KTP-1800000000-ATL1';

our ($KTP_REPLAY_MOVED_START) = ($SRC =~ /^our \$KTP_REPLAY_MOVED_START\s*=\s*(\d+)\s*;/m);

sub printEvent { push(@logged, join(' ', map { defined($_) ? $_ : '' } @_[0, 1])); return 1; }
sub quoteSQL { my ($v) = @_; $v =~ s/\\/\\\\/g; $v =~ s/'/\\'/g; return $v; }
sub flushEventTable { return; }
sub flushAccumulators { return; }
sub ktpRetryPendingFragMarkers { return 0; }
sub ktpPersistMatchScores { return 0; }

{
    package Rows;
    sub new { my ($c, $r) = @_; return bless({ r => [@$r] }, $c); }
    sub fetchrow_hashref { return shift(@{$_[0]->{r}}); }
    sub fetchrow_array { my $r = shift(@{$_[0]->{r}}); return $r ? values(%$r) : (); }
    sub finish { return 1; }
}

sub doQuery {
    my ($q) = @_;
    if ($q =~ /SELECT half, .*? FROM ktp_matches\s+WHERE match_id = '([^']*)' AND server_id = (\d+)/s) {
        my ($m, $sid) = ($1, $2);
        return Rows->new([map { { half => $_->{half} } }
            sort { $a->{half} <=> $b->{half} } grep { $_->{match_id} eq $m && $_->{server_id} == $sid } @match_rows]);
    }
    if ($q =~ /SELECT DISTINCT half, .*? FROM ktp_matches\s+WHERE match_id = '([^']*)'\s+ORDER/s) {
        my $m = $1;
        my %seen = map { $_->{half} => 1 } grep { $_->{match_id} eq $m } @match_rows;
        return Rows->new([map { { half => $_ } } sort { $a <=> $b } keys %seen]);
    }
    return Rows->new([]) if ($q =~ /FROM ktp_damage_events/);
    die "unmodelled doQuery: $q";
}

sub execNonQuery {
    my ($q) = @_;
    if ($q =~ /INSERT INTO ktp_match_stats.*?SELECT\s+'[^']*', p\.playerId, (\d+),/s) {
        my $h = $1;
        $stats{$h}{$_} = $kills{$h}{$_} // 0 foreach (keys %{$kills{all}});
    } elsif ($q =~ /SELECT match_id, player_id, 0,.*WHERE match_id = '[^']*' AND half > 0/s) {
        foreach my $p (keys %{$kills{all}}) {
            my $sum = 0;
            $sum += $stats{$_}{$p} // 0 foreach (grep { $_ > 0 } keys %stats);
            $stats{0}{$p} = $sum;
        }
    } elsif ($q !~ /^\s*UPDATE ktp_matches/) {
        die "unmodelled execNonQuery: $q";
    }
    return 1;
}

{
    no strict 'vars';
    my $code = join('', map { body_of($_) } qw(ktpMatchEndStatus ktpDamageExpr doEvent_KTPMatchEnd));
    eval "$code\n1;" or die "lifted source did not compile: $@";
}

sub reset_state {
    @match_rows = (); %stats = (); @logged = ();
    %kills = (all => { 101 => 1, 102 => 1 },
              1 => { 101 => 5, 102 => 3 },
              2 => { 101 => 2, 102 => 4 });
}
sub played { my ($server, $half) = @_; push(@match_rows, { match_id => $MID, server_id => $g_servers{$server}{id}, half => $half }); }
sub match_end { my ($server, $status) = @_; $s_addr = $server; return doEvent_KTPMatchEnd($MID, 'dod_anzio', $status); }

# --- 1. half 1 on A, half 2 on B ------------------------------------------------
reset_state();
played($A, 1);
match_end($A, 'relocated');
is_deeply($stats{0}, { 101 => 5, 102 => 3 }, 'A closes its half: the total is half 1');
played($B, 2);
match_end($B, 'completed');
is_deeply([sort { $a <=> $b } keys %stats], [0, 1, 2], 'three rows: halves 1 and 2 and the total');
is_deeply($stats{1}, { 101 => 5, 102 => 3 }, 'half 1 is not overwritten by B');
is_deeply($stats{2}, { 101 => 2, 102 => 4 }, 'half 2 is aggregated on B');
is_deeply($stats{0}, { 101 => 7, 102 => 7 }, 'the total is the sum of both halves, counted once');

# --- 2. half 1 on A, then a bare KTP_MATCH_END on B -----------------------------
reset_state();
played($A, 1);
match_end($A, 'relocated');
@logged = ();
match_end($B, 'cancelled');
is_deeply($stats{0}, { 101 => 5, 102 => 3 }, 'a match end on B with no half there leaves the total alone');
is_deeply($stats{1}, { 101 => 5, 102 => 3 }, 'and half 1 alone');
like(join("\n", @logged), qr/halves=\[1\]/, 'B aggregates the half played on A, not half 0');

# --- 3. control: no half rows anywhere keeps the half-0 path --------------------
reset_state();
match_end($A, 'completed');
like(join("\n", @logged), qr/halves=\[0\]/, 'control: a match with no half rows on any server still aggregates half 0');

done_testing();
