#!/usr/bin/perl
# Regression for rebuilding a kill whose engine "killed" line never arrived.
#
# The kill line is the one line a kill produces that carries no sequence, so the
# producer's resend cannot repair it. Its frag_context marker can be repaired,
# and carries killer, victim, weapon, positions, event_epoch, match, half and
# sequence. A marker that finds no row is held, retried, and only then turned
# into a kill through doEvent_Frag. These cases run the shipped handler, the
# shipped recovery block, the shipped recordEvent and the shipped doEvent_Frag
# against an in-memory hlstats_Events_Frags, so reverting any of them fails here.
#
#   perl scripts/selftest-frag-recovery.pl        # exit 0 = pass
use strict;
use warnings;
use Test::More;

my $SCRIPT_DIR = $0;
$SCRIPT_DIR =~ s{[^/\\]+$}{};

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or die "cannot read $path: $!";
    local $/;
    my $text = <$fh>;
    close($fh);
    $text =~ s/\r//g;
    return $text;
}

sub between_markers {
    my ($source, $begin, $end) = @_;
    my $begin_at = index($source, $begin);
    die "missing source marker: $begin" if $begin_at < 0;
    my $code_at = index($source, "\n", $begin_at) + 1;
    my $end_at = index($source, $end, $code_at);
    die "missing source marker: $end" if $end_at < 0;
    return substr($source, $code_at, $end_at - $code_at);
}

my $source = slurp($SCRIPT_DIR . 'hlstats.pl');
my $handlers = slurp($SCRIPT_DIR . 'HLstats_EventHandlers.plib');

sub sub_of {
    my ($text, $name) = @_;
    my ($body) = ($text =~ /\nsub \Q$name\E\s*\{(.*?)\n\}/s);
    die "could not extract sub $name" if (!defined($body));
    return "sub $name {$body\n}\n";
}

# --- the shipped code under test ----------------------------------------------
my ($before_loop) = split /^while \(\$loop = &getLine\(\)\) \{/m, $source, 2;
my $tunables = join("\n", $before_loop =~ /^(our \$KTP_FRAG_RECOVERY_\w+\s*=\s*\d+;)/mg);
like($tunables, qr/KTP_FRAG_RECOVERY_DELAY/, 'control: the recovery tunables sit above the main loop');

my $shipped = join("\n",
    $tunables,
    between_markers($source, '# BEGIN KTP RECENT FRAGS', '# END KTP RECENT FRAGS'),
    between_markers($source, '# BEGIN KTP FRAG CONTEXT MARKER', '# END KTP FRAG CONTEXT MARKER'),
    between_markers($source, '# BEGIN KTP FRAG RECOVERY', '# END KTP FRAG RECOVERY'),
    sub_of($source, 'recordEvent'),
    sub_of($source, 'lookupPlayer'),
    sub_of($source, 'sameTeam'),
    sub_of($source, 'ktpHasExplicitProducerContext'),
    sub_of($source, 'ktpAngleOrNull'),
    sub_of($source, 'ktpLinkSeqOrNull'),
    sub_of($source, 'ktpNumOrNull'),
    sub_of($handlers, 'doEvent_Frag'),
    # The boundary handlers decide what "this match has ended" means, so they run too.
    (map { sub_of($source, $_) } qw(parseHalfNumber ktpMatchEndStatus ktpDamageExpr
        ktpBoundaryTimeSql ktpBoundaryEndSql ktpReopenReplayedHalfInterval
        doEvent_KTPMatchStart doEvent_KTPHalfEnd doEvent_KTPMatchEnd
        ktpHalfEndStatus)),
);

# The kill-line branch's own text, from the double-count guard to its doEvent_Frag.
my ($kill_branch) = ($source =~
    /\n(\t+my \(\$ktp_rebuilt, \$ktp_conflict\) = \(\$killer && \$victim\).*?\n\t+\}\n)\t+\} \n\t\t\} elsif \(\$g_servers\{\$s_addr\}->\{play_game\} == L4D\(\) && \$s_output =~ \/\^\n\t+\\\(INCAP\\\)/s);
ok(defined($kill_branch), 'control: the kill-line branch carries the double-count guard');
like($kill_branch // '', qr/else \{\s*\n\s*\$ev_status = &doEvent_Frag\(/,
    'the kill line still reaches doEvent_Frag when nothing was rebuilt');
my $suicide_notes = () = $source =~
    /ktpNoteDeath\(\$g_servers\{\$s_addr\}->\{'id'\}, \$ktp_suicide->\{playerid\}, \$ev_remotetime\)\s*\n\s*if \(\$ktp_suicide\);\s*\n\s*\$ev_status = &doEvent_Suicide\(/g;
is($suicide_notes, 2, 'both suicide branches note the death before doEvent_Suicide');
like(sub_of($source, 'flushAll'), qr/if \(\$flushevents\)\s*\{.*?ktpRetryPendingFragMarkers\(time\(\) \+ \$KTP_FRAG_RECOVERY_DELAY\);.*?flushEventTable\(\$table\)/s,
    'shutdown runs every held marker before the event tables are flushed');

# --- collaborators ------------------------------------------------------------
our (%g_servers, %g_ktpMatchContext, %g_ktpRecentFrags, %g_ktpRecentFragsSwept,
     %g_eventtable_data, $g_event_queue_size, $s_addr, $ev_unixtime, $ev_remotetime,
     $g_stdin, %ev_properties_hash, $ev_status, $rcmd, $k_name, $k_skill, $v_name,
     $v_skill, $update_data, $coords, $i, $j, %g_roles_accum, %g_weapons_accum,
     %g_maps_accum, @logged, @rejected, @table, $next_id, $player_minkills);
our ($g_player_minkills) = (0);
our (@g_ktpPendingFragMarkers, %g_ktpRecoveredFrags, %g_ktpRecoveredFragKeys, %g_ktpRoundMarks,
     %g_ktpRecentDeaths, %g_ktpRecentDeathsSwept, %match_totals, @match_rows, $end_status_fails,
     %g_ktpScoreAccum, %g_ktpLastBoundaryAt, %g_ktpContextRebuildDone);
our $KTP_REPLAY_REOPEN_MAX_AGE = 21600;

sub L4D { 99 } sub ZPS { 98 } sub FF { 97 } sub TFC { 96 } sub FOF { 95 } sub PVKII { 94 } sub TF { 93 }

{
    package FakeServer;
    sub get_map { return 'dod_anzio'; }
    sub increment { my ($s, $k, $v) = @_; $s->{$k} += defined($v) ? $v : 1; }
}
{
    package FakePlayer;
    sub increment { my ($s, $k, $v) = @_; $s->{$k} += defined($v) ? $v : 1; }
    sub set { my ($s, $k, $v) = @_; $s->{$k} = $v; }
    sub updateDB { return 1; }
}

$s_addr = '10.0.0.1:27015';
my $SERVER_ID = 7;
my $MID = 'recover-TEST';
my $E = time() - 20;

sub quoteSQL { my ($v) = @_; $v =~ s/\\/\\\\/g; $v =~ s/'/\\'/g; return $v; }
sub printEvent { push(@logged, join(' ', map { defined($_) ? $_ : '' } @_[0, 1])); return 1; }
sub ktpRejectCaptureMarker { push(@rejected, $_[3]); return; }
sub ktpWarnProducerClock { return; }
sub ktpBoundaryIsRecent { return 0; }
sub ktpRefreshLateHeadshots { return; }
sub checkBonusRound { return 0; }
sub endKillStreak { return; }
sub getPlayerInfoString { return $_[0] ? $_[0]->{name} : ''; }
sub calcSkill { my ($mode, $ks, $kk, $vs) = @_; return ($ks + 5, $vs - 5); }
sub ktpTrackMatchPlayer { return 1; }
sub doEvent_PlayerAction { return ''; }
sub doEvent_Chat { return ''; }
sub printAlarm { return 1; }
sub flushAccumulators { return; }
sub ktpPersistMatchScores { return 0; }
sub ktpValidMapName { return $_[0]; }
sub ktpResolveValidatedProducerEventContext {
    my ($matchid, $half) = @_;
    return ($half, 'dod_anzio', '', 'stub') if (defined($matchid) && $matchid eq $MID);
    return (undef, undef, 'found 0 event-time match intervals', undef);
}

my $loaded = eval "no strict 'vars'; no warnings;\n$shipped\n1;";
die "cannot load shipped code: $@" unless $loaded;

# --- an in-memory hlstats_Events_Frags ----------------------------------------
sub flushEventTable {
    my ($table) = @_;
    return if ($table ne 'Frags');
    for my $value (@{$g_eventtable_data{Frags}{queue}}) {
        my ($at, $server, $mid, $killer, $victim, $weapon) = ($value =~
            /^\(FROM_UNIXTIME\((\d+)\),(\d+),'[^']*',(NULL|'[^']*'),'(\d+)','(\d+)','([^']*)'/)
            or die "unexpected Frags row: $value";
        $mid =~ s/^'|'$//g;
        push(@table, { id => $next_id++, eventTime => $at, serverId => $server,
            match_id => $mid, killerId => $killer, victimId => $victim, weapon => $weapon,
            claimed => 0 });
    }
    $g_eventtable_data{Frags}{queue} = [];
}

sub rows_where {
    my ($sql) = @_;
    my @rows = @table;
    my $rest = $sql;
    while ($rest =~ s/\b(serverId|killerId|victimId|id|producer_half|event_epoch|producer_sequence) = (\d+)//) {
        my ($col, $v) = ($1, $2);
        @rows = grep { defined($_->{$col}) && $_->{$col} == $v } @rows;
    }
    while ($rest =~ s/\bproducer_match_id = '([^']*)'//) {
        my $v = $1;
        @rows = grep { defined($_->{producer_match_id}) && $_->{producer_match_id} eq $v } @rows;
    }
    while ($rest =~ s/\bweapon IN \(([^)]*)\)//) {
        my %ok = map { my $w = $_; $w =~ s/^\s*'|'\s*$//g; ($w => 1) } split(/,/, $1);
        @rows = grep { $ok{$_->{weapon}} } @rows;
    }
    @rows = grep { !$_->{claimed} } @rows if ($rest =~ s/\bfrag_context_recorded = 0//);
    @rows = () if ($rest =~ s/\b1 = 0//);
    while ($rest =~ s/\beventTime (>=|<|=) FROM_UNIXTIME\((-?\d+)\)//) {
        my ($op, $t) = ($1, $2);
        @rows = grep { $op eq '>=' ? $_->{eventTime} >= $t
            : $op eq '<' ? $_->{eventTime} < $t : $_->{eventTime} == $t } @rows;
    }
    $rest =~ s/\b(?:AND|WHERE)\b|\s+//g;
    die "clause interpreter does not understand: '$rest' in [$sql]" if ($rest ne '');
    return @rows;
}

sub ordered {
    my ($order, @rows) = @_;
    return sort { $a->{id} <=> $b->{id} } @rows if ($order eq 'id ASC');
    if ($order =~ /^ABS\(UNIX_TIMESTAMP\(eventTime\) - (-?\d+)\) ASC, id ASC$/) {
        my $e = $1;
        return sort { abs($a->{eventTime} - $e) <=> abs($b->{eventTime} - $e)
            || $a->{id} <=> $b->{id} } @rows;
    }
    die "unknown ORDER BY: $order";
}

# ktp_matches, unique on match and half. A stored time is only set or unset here.
sub match_rows_where {
    my ($sql) = @_;
    my @rows = @match_rows;
    my ($rest) = ($sql =~ /\bWHERE\b(.*)/s);
    while ($rest =~ s/\b(match_id|server_id|half) = '?([\w.:-]+)'?//) {
        my ($col, $v) = ($1, $2);
        @rows = grep { $_->{$col} eq $v } @rows;
    }
    if ($rest =~ s/\(end_status IS NULL OR end_status NOT IN \(([^)]*)\)\)//) {
        my %kept = map { $_ => 1 } ($1 =~ /'(\w+)'/g);
        @rows = grep { !defined($_->{end_status}) || !$kept{$_->{end_status}} } @rows;
    }
    while ($rest =~ s/\b(end_time|end_status) IS (NOT )?NULL//) {
        my ($col, $not) = ($1, $2);
        @rows = grep { $not ? defined($_->{$col}) : !defined($_->{$col}) } @rows;
    }
    $rest =~ s/ORDER BY (?:half|start_time DESC)|LIMIT 1|\bAND\b|\s+//g;
    die "match clause not understood: '$rest' in [$sql]" if ($rest ne '');
    return @rows;
}

sub write_match_tables {
    my ($sql) = @_;
    if ($sql =~ /INSERT INTO ktp_matches .*?VALUES \('([^']*)', (\d+), '[^']*', (\d+),/s) {
        my ($mid, $server, $half) = ($1, $2, $3);
        push(@match_rows, { match_id => $mid, server_id => $server, half => $half,
            end_time => undef, end_status => undef })
            if (!grep { $_->{match_id} eq $mid && $_->{half} == $half } @match_rows);
        return 1;
    }
    if ($sql =~ /INSERT INTO ktp_match_stats/) {
        $match_totals{$1} = 1 if ($sql =~ /SELECT match_id, player_id, 0,.*WHERE match_id = '([^']*)'/s);
        return 1;
    }
    my ($col, $value) = ($sql =~ /UPDATE ktp_matches\s+SET (end_time|end_status) = (.*?)\s+WHERE/s)
        or die "unexpected write: $sql";
    $value = $value eq 'NULL' ? undef : $value =~ /^'(.*)'$/ ? $1 : 'set';
    my @rows = match_rows_where($sql);
    $_->{$col} = $value foreach (@rows);
    return scalar(@rows) || '0E0';
}

sub execNonQuery {
    my ($sql) = @_;
    return write_match_tables($sql) if ($sql =~ /\bktp_match(?:es|_stats)\b/);
    my ($set, $where, $order) = ($sql =~
        /UPDATE hlstats_Events_Frags\s+SET(.*?)WHERE(.*?)ORDER BY\s+(.*?)\s+LIMIT 1/s)
        or die "unexpected write: $sql";
    my ($row) = ordered($order, rows_where($where));
    return 0 unless $row;
    $row->{claimed} = 1;
    $row->{producer_match_id} = $1 if ($set =~ /producer_match_id = '([^']*)'/);
    $row->{producer_half} = $1 if ($set =~ /producer_half = (\d+)/);
    $row->{producer_sequence} = $1 if ($set =~ /producer_sequence = (\d+)/);
    $row->{event_epoch} = $1 if ($set =~ /event_epoch = (\d+)/);
    $row->{pos_x} = $1 if ($set =~ /pos_x = (-?\d+)/);
    return 1;
}

{
    package FakeSth;
    sub new { my ($c, @r) = @_; return bless { rows => [@r] }, $c; }
    sub fetchrow_array { my ($s) = @_; my $r = shift(@{$s->{rows}}); return defined($r) ? ($r) : (); }
    sub fetchrow_hashref { my ($s) = @_; return shift(@{$s->{rows}}); }
    sub finish { 1 }
}
sub doQuery {
    my ($sql) = @_;
    # Answered so that judging the end by the match's total fails below, not dies here.
    if ($sql =~ /FROM ktp_match_stats\s+WHERE match_id = '([^']*)'\s+AND half = 0\s+LIMIT 1/s) {
        return FakeSth->new($match_totals{$1} ? $1 : ());
    }
    return FakeSth->new() if ($sql =~ /FROM ktp_damage_events/);
    if ($sql =~ /SELECT COALESCE\(end_status, ''\) AS end_status FROM ktp_matches/) {
        return undef if ($end_status_fails);
        return FakeSth->new(map { $_->{end_status} // '' } match_rows_where($sql));
    }
    if ($sql =~ /SELECT end_status FROM ktp_matches/) {
        return FakeSth->new(map { { end_status => $_->{end_status} } } match_rows_where($sql));
    }
    if ($sql =~ /SELECT (?:DISTINCT )?half, .*? AS replay_start FROM ktp_matches/s) {
        return FakeSth->new(map { { half => $_->{half} } }
            sort { $a->{half} <=> $b->{half} } match_rows_where($sql));
    }
    if ($sql =~ /UNIX_TIMESTAMP\(end_time\) AS end_epoch/) {
        return FakeSth->new(map { { map_name => 'dod_anzio', start_epoch => $E - 600,
            end_epoch => $E - 60, now_epoch => $E } } match_rows_where($sql));
    }
    my ($where) = ($sql =~ /FROM hlstats_Events_Frags\s+WHERE(.*?)LIMIT 1/s)
        or die "unexpected SELECT: $sql";
    my ($row) = rows_where($where);
    return FakeSth->new($row ? $row->{id} : ());
}

# --- the world ------------------------------------------------------------------
my %IDENT = (
    killer => { name => 'Killer', userid => 11, uniqueid => '0:1:111', team => 'Allies' },
    victim => { name => 'Victim', userid => 12, uniqueid => '0:1:222', team => 'Axis' },
    other  => { name => 'Other', userid => 13, uniqueid => '0:1:333', team => 'Allies' },
);
my %PID = (killer => 501, victim => 502, other => 503);

sub reset_world {
    @table = (); $next_id = 100; @logged = (); @rejected = ();
    %g_ktpRecentFrags = (); %g_ktpRecentFragsSwept = ();
    @g_ktpPendingFragMarkers = (); %g_ktpRecoveredFrags = (); %g_ktpRecoveredFragKeys = ();
    %g_ktpRoundMarks = ();
    %g_ktpRecentDeaths = (); %g_ktpRecentDeathsSwept = (); %match_totals = ();
    @match_rows = ({ match_id => $MID, server_id => $SERVER_ID, half => 1,
        end_time => undef, end_status => undef });
    $g_stdin = 0;
    $g_event_queue_size = 1_000_000;
    %g_eventtable_data = (Frags => { nullallowed => 0, queue => [] });
    my %players;
    for my $who (qw(killer victim other)) {
        my $id = $IDENT{$who};
        $players{"$id->{userid}/$id->{uniqueid}"} = bless({
            %{$id}, playerid => $PID{$who}, role => '', is_bot => 0, skill => 1000,
            total_kills => 100, kills => 0, deaths => 0, kills_per_life => 0,
            deaths_in_a_row => 0, death_streak => 0, display_events => 0,
        }, 'FakePlayer');
    }
    %g_servers = ($s_addr => bless({
        id => $SERVER_ID, srv_players => \%players, num_trackable_players => 2,
        minplayers => 0, play_game => 1, ignore_bots => 0, game_type => 0,
        game => 'dod', broadcasting_events => 0, nextkillx => '', nextkilly => '',
        nextkillz => '', nextkillvicx => '', nextkillvicy => '', nextkillvicz => '',
        nextkillheadshot => 0,
    }, 'FakeServer'));
    %g_ktpMatchContext = ($s_addr => { match_id => $MID, half_num => 1, round_live => 1 });
}

sub player { my ($who) = @_; my $id = $IDENT{$who};
    return $g_servers{$s_addr}{srv_players}{"$id->{userid}/$id->{uniqueid}"}; }

sub marker_props {
    my (%o) = @_;
    return {
        headshot => 0, k_prone => 0, v_prone => 0, k_scope => 0, v_scope => 0,
        k_clip => 5, k_ammo => 40, v_clip => 8, v_ammo => 24, is_last_flag_defense => 0,
        k_yaw => '10.0', k_pitch => '1.0', v_yaw => '20.0', v_pitch => '2.0',
        k_position => '100 200 300', v_position => '110 210 310',
        matchid => $MID, half => $o{half} // 1, game_time => '123.45',
        event_epoch => $o{epoch} // $E, sequence => $o{sequence} // 224,
    };
}

# One marker off the wire, as the dispatch branch hands it over.
sub marker {
    my (%o) = @_;
    local $ev_unixtime = $o{read_at} // ($E + 3);
    my ($status, $outcome) = ktpApplyFragContextMarker($IDENT{killer}, $IDENT{victim},
        $PID{killer}, $PID{victim}, $o{weapon} // 'garand', marker_props(%o), 'first');
    return $outcome;
}

# One engine kill line, through the shipped branch text.
sub kill_line {
    my (%o) = @_;
    local $ev_unixtime = $o{read_at};
    local $ev_remotetime = $o{logged_at};
    our ($killer, $victim, $killerinfo, $victiminfo, $killerUniqueId, $victimUniqueId,
         $ev_obj_b, $headshot, $ev_Xcoord, $ev_Ycoord, $ev_Zcoord, $ev_XcoordKV,
         $ev_YcoordKV, $ev_ZcoordKV);
    my $who = $o{killer} // 'killer';
    ($killer, $victim) = (player($who), player('victim'));
    ($killerinfo, $victiminfo) = ($IDENT{$who}, $IDENT{victim});
    ($killerUniqueId, $victimUniqueId) = ($IDENT{$who}{uniqueid}, $IDENT{victim}{uniqueid});
    ($ev_obj_b, $headshot) = ($o{weapon} // 'garand', 0);
    ($ev_Xcoord, $ev_Ycoord, $ev_Zcoord, $ev_XcoordKV, $ev_YcoordKV, $ev_ZcoordKV) = ('') x 6;
    %ev_properties_hash = ();
    $ev_status = undef;
    eval "no strict 'vars';\n$kill_branch\n1;" or die "cannot run shipped kill branch: $@";
    return $ev_status;
}

sub retry { my ($at) = @_; return ktpRetryPendingFragMarkers($at); }
sub recovered_lines { return scalar(grep { /^KTP_FRAG_RECOVERED / } @logged); }

# --- marker, then the real line late but inside the hold ------------------------
reset_world();
is(marker(), 'deferred', 'a marker with no row yet is held, not refused');
is(scalar(@rejected), 0, 'a held marker is not counted as rejected');
is(scalar(@g_ktpPendingFragMarkers), 1, 'and it waits in the retry queue');
is(retry(time()), 0, 'nothing retries before the delay has run');
kill_line(logged_at => $E, read_at => $E + 6);
flushEventTable('Frags');
is(scalar(@table), 1, 'the late kill line stores its row the normal way');
is(retry(time() + 60), 1, 'the held marker retries once its delay has run');
is(scalar(@table), 1, 'late line: the kill is stored once');
ok($table[0]{claimed}, 'late line: the marker claims the real row');
is($table[0]{producer_sequence}, 224, 'late line: the real row gets the producer clocks');
is(recovered_lines(), 0, 'late line: nothing is rebuilt');
is(scalar(@rejected), 0, 'late line: the marker is not rejected');
is(player('killer')->{kills}, 1, 'late line: the killer is credited once');

# --- marker, and no line ever -------------------------------------------------
reset_world();
is(marker(), 'deferred', 'lost line: the marker is held');
is(retry(time() + 60), 1, 'lost line: the held marker comes due');
is(scalar(@table), 1, 'lost line: the kill is rebuilt as one row');
my $row = $table[0];
is($row->{eventTime}, $E, 'lost line: the row is stamped at the kill, not at the retry');
is($row->{weapon}, 'garand', 'lost line: the stock weapon name is stored');
is($row->{match_id}, $MID, 'lost line: the row carries the match through recordEvent');
ok($row->{claimed}, 'lost line: the marker then claims the rebuilt row');
is($row->{producer_sequence}, 224, 'lost line: the rebuilt row carries the producer sequence');
is($row->{pos_x}, 100, 'lost line: the marker positions land on the row');
is(recovered_lines(), 1, 'lost line: one KTP_FRAG_RECOVERED line per recovery');
is(scalar(@rejected), 0, 'lost line: the recovered marker is not rejected');
is(player('killer')->{kills}, 1, 'lost line: doEvent_Frag credits the kill');
is(player('victim')->{deaths}, 1, 'lost line: doEvent_Frag records the death');
is(player('killer')->{skill}, 1005, 'lost line: skill moves through calcSkill');
is(player('victim')->{deaths_in_a_row}, 1, 'lost line: streaks move too');
is(retry(time() + 600), 0, 'lost line: a recovered marker never retries again');
is(scalar(@table), 1, 'lost line: still one row');

# --- recovered, then the real line arrives late -----------------------------------
kill_line(logged_at => $E, read_at => $E + 40);
flushEventTable('Frags');
is(scalar(@table), 1, 'late line after recovery: no second row');
is(player('killer')->{kills}, 1, 'late line after recovery: the kill is not credited twice');
is(player('victim')->{deaths}, 1, 'late line after recovery: the death is not counted twice');
like($logged[-1], qr/^KTP_FRAG_RECOVERED .*late kill line not counted again/,
    'late line after recovery: the skip is logged');
kill_line(logged_at => $E + 30, read_at => $E + 42);
flushEventTable('Frags');
is(scalar(@table), 2, 'a later kill of the same pair is a new kill, not the rebuilt one');

# --- an alternate-fire weapon is rebuilt under its stock name ------------------
reset_world();
marker(weapon => 'garandbutt');
retry(time() + 60);
is($table[0]{weapon}, 'garand', 'alias: the rebuilt row stores the stock weapon');
ok($table[0]{claimed}, 'alias: and the marker still claims it');

# --- refusals -------------------------------------------------------------------
reset_world();
marker(weapon => 'mortar');
retry(time() + 60);
is(scalar(@table), 0, 'unresolved weapon: nothing is rebuilt');
like($rejected[0] // '', qr/no matching frag row/, 'unresolved weapon: the marker is refused as before');
like($logged[-1], qr/not rebuilt: the marker does not name the weapon/, 'unresolved weapon: and says why');

reset_world();
marker();
delete $g_servers{$s_addr}{srv_players}{"12/0:1:222"};
retry(time() + 60);
is(scalar(@table), 0, 'victim gone: nothing is rebuilt');
like($logged[-1], qr/not rebuilt: killer or victim has left the server/, 'victim gone: and says why');

reset_world();
marker();
player('victim')->{team} = 'Allies';
retry(time() + 60);
is(scalar(@table), 0, 'now one team: no teamkill is rebuilt from a frag marker');

reset_world();
marker();
kill_line(logged_at => $E, read_at => $E + 6, weapon => 'spade');
retry(time() + 60);
is(scalar(@table), 1, 'a line that arrived but did not match is not stored a second time');
like($logged[-1], qr/the victim already has a death logged/, 'and the refusal says so');

reset_world();
marker();
retry(time() + 60);
is(scalar(@table), 1, 'duplicate: first copy rebuilt');
marker();
retry(time() + 60);
is(scalar(@table), 1, 'duplicate: a second copy of the same marker is not rebuilt');
%g_ktpRecoveredFragKeys = (); %g_ktpRecentFrags = (); %g_ktpRecentDeaths = ();
marker();
retry(time() + 60);
is(scalar(@table), 1, 'duplicate: the stored producer sequence refuses it even without the memory');

reset_world();
$g_stdin = 1;
is(marker(), 'rejected', 'log import: a marker with no row is refused at once, as before');

reset_world();
marker(sequence => 0);
is(scalar(@g_ktpPendingFragMarkers), 0, 'no producer sequence: not held');

reset_world();
marker();
delete $g_servers{$s_addr};
retry(time() + 60);
is(scalar(@rejected), 1, 'server gone: a held marker is counted as refused, not dropped');
like($logged[-1], qr/held marker dropped, its server is gone/, 'server gone: and logged');

# --- forced drain ---------------------------------------------------------------
reset_world();
marker();
is(ktpRetryPendingFragMarkers(time(), $s_addr, $MID, 2), 0, 'drain: another half is left alone');
is(ktpRetryPendingFragMarkers(time(), $s_addr, $MID, 1), 1, 'drain: its own half runs before the delay');
is(scalar(@table), 1, 'drain: and the kill is rebuilt');

# --- freeze ---------------------------------------------------------------------
reset_world();
ktpNoteRoundMark($s_addr, $g_ktpMatchContext{$s_addr}, $E - 5, 0);
$g_ktpMatchContext{$s_addr}{round_live} = 0;
marker();
$g_ktpMatchContext{$s_addr}{round_live} = 1;
retry(time() + 60);
is($table[0]{match_id}, 'NULL', 'freeze: a kill inside the freeze is stored untagged, as its line would have been');
is($g_ktpMatchContext{$s_addr}{round_live}, 1, 'freeze: the live context is left as it was');

reset_world();
ktpNoteRoundMark($s_addr, $g_ktpMatchContext{$s_addr}, $E - 30, 0);
ktpNoteRoundMark($s_addr, $g_ktpMatchContext{$s_addr}, $E - 20, 1);
$g_ktpMatchContext{$s_addr}{round_live} = 0;
marker();
retry(time() + 60);
is($table[0]{match_id}, $MID, 'freeze: a kill after the round went live is tagged although it is frozen now');

reset_world();
delete $g_ktpMatchContext{$s_addr};
marker();
retry(time() + 60);
is($table[0]{match_id}, $MID, 'half over, match still running: the validated producer match still tags the kill');
ok(!exists($g_ktpMatchContext{$s_addr}), 'half over: no match context is left behind');

# --- the engine and DODX name different killers for one death ----------------
reset_world();
marker();
kill_line(logged_at => $E, read_at => $E + 4, killer => 'other');
retry(time() + 60);
flushEventTable('Frags');
is(scalar(@table), 1, 'other killer during the hold: the death is not rebuilt a second time');
is(player('victim')->{deaths}, 1, 'other killer during the hold: the victim dies once');
is(player('killer')->{kills}, 0, 'other killer during the hold: the marker killer is not credited');
like($logged[-1], qr/not rebuilt: the victim already has a death logged/, 'other killer during the hold: the refusal says why');

reset_world();
marker();
retry(time() + 60);
@logged = ();
kill_line(logged_at => $E + 1, read_at => $E + 50, killer => 'other');
ok(scalar(grep { /^KTP_FRAG_RECOVERY_CONFLICT .*killer=503 for victim=502.*killer=501/ } @logged),
    'other killer after the rebuild: the conflict is logged under its own tag');
flushEventTable('Frags');
is(scalar(@table), 1, 'other killer after the rebuild: the late line is not stored');
is(player('victim')->{deaths}, 1, 'other killer after the rebuild: the victim dies once');
is(player('other')->{kills}, 0, 'other killer after the rebuild: the line killer is not credited');

reset_world();
ktpNoteDeath($SERVER_ID, $PID{victim}, $E);
marker();
retry(time() + 60);
is(scalar(@table), 0, 'a suicide logged in the second of the marker blocks the rebuild');

# A drain at the end of a half rebuilds before the delay, so a late line is likelier.
reset_world();
marker();
ktpRetryPendingFragMarkers(time(), $s_addr, $MID, 1);
@logged = ();
kill_line(logged_at => $E, read_at => $E + 9, killer => 'other');
flushEventTable('Frags');
is(scalar(@table), 1, 'forced rebuild, then another killer: one row');
is(player('victim')->{deaths}, 1, 'forced rebuild, then another killer: one death');
ok(scalar(grep { /^KTP_FRAG_RECOVERY_CONFLICT .*killer=503 for victim=502.*killer=501.*kept the rebuilt kill/ } @logged),
    'forced rebuild, then another killer: the conflict names both killers');
kill_line(logged_at => $E + 1, read_at => $E + 10, killer => 'other');
flushEventTable('Frags');
is(scalar(@table), 2, 'the conflict is spent: a different second line is stored as usual');

# UDP can deliver one late line twice.
for my $who (qw(killer other)) {
    reset_world();
    marker();
    retry(time() + 60);
    kill_line(logged_at => $E, read_at => $E + 15, killer => $who) for (1 .. 2);
    flushEventTable('Frags');
    is(scalar(@table), 1, "late line delivered twice, naming $who: still one row");
    is(player('victim')->{deaths}, 1, "late line delivered twice, naming $who: one death");
    is(player('killer')->{kills} + player('other')->{kills}, 1,
        "late line delivered twice, naming $who: one kill credited");
}

# The guard's age is counted on the game host's clock, like the death memory's.
reset_world();
marker();
retry(time() + 60);
kill_line(logged_at => $E + 299, read_at => $E + 299, killer => 'other');
is(scalar(@{$g_ktpRecoveredFrags{$SERVER_ID} || []}), 1, 'guard kept while the log is inside its lifetime');
kill_line(logged_at => $E + 301, read_at => $E + 301, killer => 'other');
is(scalar(@{$g_ktpRecoveredFrags{$SERVER_ID} || []}), 0, 'guard dropped once the log has moved past it');

# A resent marker can arrive minutes after the death it describes.
reset_world();
my $E7 = time() - 250;
kill_line(logged_at => $E7, read_at => $E7 + 1, killer => 'other');
flushEventTable('Frags');
ktpNoteDeath($SERVER_ID, 999, $E7 + 200);
marker(epoch => $E7, read_at => $E7 + 200);
retry(time() + 60);
flushEventTable('Frags');
is(scalar(grep { $_->{killerId} == $PID{killer} } @table), 0,
    'marker resent 200 s after a death to another killer: nothing is rebuilt');
is(player('victim')->{deaths}, 1, 'marker resent late: the victim still dies once');

reset_world();
ktpNoteDeath($SERVER_ID, 999, time());
marker(epoch => time() - 400);
retry(time() + 60);
is(scalar(@table), 0, 'a kill older than the death memory is not rebuilt');
like($logged[-1], qr/not rebuilt: the kill is older than the death memory/, 'and the refusal says why');

# --- which match end counts: driven through the shipped boundary handlers -------
my $A = $s_addr;
my $B = '10.0.0.2:27015';
my $B_ID = 8;

# No match yet, and a second server the same players can move to.
sub two_servers {
    reset_world();
    $s_addr = $A;
    @match_rows = (); %g_ktpMatchContext = ();
    %g_ktpLastBoundaryAt = (); %g_ktpContextRebuildDone = ();
    my %players = map { $_ => bless({ %{$g_servers{$A}{srv_players}{$_}} }, 'FakePlayer') }
        keys %{$g_servers{$A}{srv_players}};
    $g_servers{$B} = bless({ %{$g_servers{$A}}, id => $B_ID, srv_players => \%players }, 'FakeServer');
}
sub on { my ($addr, $code) = @_; local $s_addr = $addr; return $code->(); }
sub start_half { my ($addr, $half) = @_; on($addr, sub { doEvent_KTPMatchStart($MID, 'dod_anzio', $half, 2) }); }
sub end_half { my ($addr, $half) = @_; on($addr, sub { doEvent_KTPHalfEnd($MID, 'dod_anzio', $half) }); }
sub end_match { my ($addr, $status) = @_; on($addr, sub { doEvent_KTPMatchEnd($MID, 'dod_anzio', $status) }); }

# What a daemon restart forgets. The database rows stay.
sub restart_daemon {
    %g_ktpMatchContext = (); %g_ktpRecoveredFragKeys = ();
    %g_ktpRoundMarks = (); %g_ktpContextRebuildDone = ();
}

# The match one lost kill is stored under when its marker is read now.
sub tag_of_lost_kill {
    my ($addr, $half) = @_;
    @table = (); %g_ktpRecentDeaths = (); %g_ktpRecoveredFrags = (); %g_ktpRecoveredFragKeys = ();
    %g_ktpRecentFrags = (); @logged = ();
    on($addr, sub { marker(half => $half) });
    retry(time() + 60);
    return scalar(@table) == 1 ? $table[0]{match_id} : scalar(@table) . ' rows';
}

two_servers();
start_half($A, '1st half');
is(tag_of_lost_kill($A, 1), $MID, 'one server: a kill in a live half is tagged');
end_half($A, '1st half');
start_half($A, '2nd half');
end_half($A, '2nd half');
is(tag_of_lost_kill($A, 2), $MID, 'one server: tagged between the half end and the match end');
end_match($A, undef);
is(tag_of_lost_kill($A, 2), 'NULL', 'after KTP_MATCH_END: it lands untagged, like a late kill line');
is($table[0]{producer_match_id}, $MID, 'after KTP_MATCH_END: the producer columns still name the match');
like((grep { /^KTP_FRAG_RECOVERED / } @logged)[0] // '', qr/untagged: the match already ended/,
    'after KTP_MATCH_END: the journal says why it is untagged');
restart_daemon();
is(tag_of_lost_kill($A, 2), 'NULL', 'after KTP_MATCH_END and a daemon restart: untagged too');

two_servers();
start_half($A, '1st half');
end_match($A, 'relocated');
ok($match_totals{$MID}, 'control: the first server already wrote the match a total');
start_half($B, '2nd half');
is(tag_of_lost_kill($B, 2), $MID, 'moved match: a kill in the half the second server is playing is tagged');
is(tag_of_lost_kill($A, 1), 'NULL', 'moved match: a late kill from the first server, already aggregated, is not');
restart_daemon();
is(tag_of_lost_kill($B, 2), $MID, 'moved match: still tagged when the daemon restarted during that half');
end_half($B, '2nd half');
is(tag_of_lost_kill($B, 2), $MID, 'moved match: tagged between the second server\'s half end and match end');
end_match($B, 'completed');
is(tag_of_lost_kill($B, 2), 'NULL', 'moved match: untagged once the second server ended it');

two_servers();
start_half($A, '1st half');
end_match($A, 'relocated');
restart_daemon();
start_half($B, '2nd half');
is(tag_of_lost_kill($B, 2), $MID, 'moved match: a restart between the halves changes nothing');

two_servers();
start_half($A, '2nd half');
end_match($A, 'completed');
start_half($A, 'OT1');
is(tag_of_lost_kill($A, 3), $MID, 'overtime under the same id after a match end: its kills are tagged');
end_match($A, 'completed');
is(tag_of_lost_kill($A, 3), 'NULL', 'overtime: untagged once it has ended too');

two_servers();
start_half($A, '1st half');
end_match($A, 'cancelled');
is(tag_of_lost_kill($A, 1), 'NULL', 'repeated id: the cancelled run has ended');
start_half($A, '1st half');
is(tag_of_lost_kill($A, 1), $MID, 'repeated id: the same half starting again is live');
end_half($A, '1st half');
is(tag_of_lost_kill($A, 1), $MID, 'repeated id: and stays so until its own match end');
end_match($A, 'completed');
is(tag_of_lost_kill($A, 1), 'NULL', 'repeated id: which ends it');

# A finished id typed again on another map and then reset must leave the finished match alone.
two_servers();
start_half($A, '1st half');
end_half($A, '1st half');
start_half($A, '2nd half');
end_half($A, '2nd half');
end_match($A, 'completed');
on($A, sub { doEvent_KTPMatchStart($MID, 'dod_halle', '1st half', 2) });
end_match($A, 'forcereset');
is(join(',', map { $_->{end_status} // 'NULL' } @match_rows), 'completed,completed',
    'retyped id: a reset does not turn the finished halves into abandoned ones');

two_servers();
start_half($A, '1st half');
$match_rows[0]{end_status} = 'expired';
is(tag_of_lost_kill($A, 1), $MID, 'an expired half was never aggregated, so its kill is tagged');

# Not knowing whether the half ended must not tag a kill into written totals.
two_servers();
start_half($A, '1st half');
{
    local $end_status_fails = 1;
    is(tag_of_lost_kill($A, 1), 'NULL', 'the end status cannot be read: the kill is stored untagged');
}
is(tag_of_lost_kill($A, 1), $MID, 'control: the same kill is tagged once it can be read');
@match_rows = ();
is(tag_of_lost_kill($A, 1), 'NULL', 'no ktp_matches row for the half: the kill is stored untagged');

done_testing();
