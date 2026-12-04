#!/usr/bin/perl
# At startup the daemon says which columns it writes that the database lacks.
#
# Code ahead of schema loses data quietly: the writes are built as strings, so a
# missing column fails inside MySQL and the event is gone. ktpCheckWrittenSchema
# reads information_schema once and raises one alarm per missing column. This
# holds its column list to the INSERTs and UPDATEs in the shipped hlstats.pl, in
# both directions, and runs the shipped check against scripted column lists.
#
#   perl scripts/selftest-schema-columns.pl        # exit 0 = pass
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
my $PLIB = slurp("$DIR/HLstats.plib");

sub body_of {
    my ($name) = @_;
    my ($body) = ($SOURCE =~ /\nsub \Q$name\E\s*\{(.*?)\n\}/s);
    die "could not extract sub $name" if (!defined($body));
    return "sub $name {$body\n}\n";
}

our (%g_eventTables, @queries, @query_results, @alarms, @logged, $query_dies,
     $g_sql_error_count);
$g_sql_error_count = 0;
{
    my ($tables) = ($PLIB =~ /^(%g_eventTables = \(.*?^\);)/ms);
    die "could not extract %g_eventTables from HLstats.plib" if (!defined($tables));
    no strict 'vars';
    eval "$tables\n1;" or die "event table list did not compile: $@";
}
ok(scalar(keys %g_eventTables) > 0, 'control: the stock event table list was read');

sub quoteSQL { my ($v) = @_; $v =~ s/\\/\\\\/g; $v =~ s/'/\\'/g; return $v; }
sub printAlarm { push(@alarms, join(' ', @_[0, 1])); return 1; }
sub printEvent { push(@logged, join(' ', map { defined($_) ? $_ : '' } @_[0, 1])); return 1; }

{
    package FakeResult;
    sub new { my ($class, $rows) = @_; return bless({ rows => [@$rows] }, $class); }
    sub fetchrow_array { my ($self) = @_; my $r = shift(@{$self->{rows}}); return $r ? @$r : (); }
    sub finish { return 1; }
}
sub doQuery {
    push(@queries, $_[0]);
    die "HLstats.plib before the retry fix dies here\n" if ($query_dies);
    my $next = shift(@query_results);
    return defined($next) ? FakeResult->new($next) : undef;
}

{
    no strict 'vars';
    my $code = body_of('ktpWrittenSchemaColumns') . body_of('ktpCheckWrittenSchema');
    eval "$code\n1;" or die "lifted source did not compile: $@";
}

my $expected = ktpWrittenSchemaColumns();
my %listed;
for my $table (keys %{$expected}) {
    $listed{$table}{$_} = 1 for @{$expected->{$table}};
}

# --- the list covers every column the shipped writes name ----------------------
my $inserts = 0;
while ($SOURCE =~ /INSERT\s+(?:IGNORE\s+)?INTO\s+(ktp_\w+)\s*\((.*?)\)\s*(?:VALUES|SELECT)/gs) {
    my ($table, $cols) = ($1, $2);
    $inserts++;
    for my $col (map { s/^\s+|\s+$//gr } split(/,/, $cols)) {
        ok($listed{$table}{$col}, "INSERT INTO $table names $col, and the check reads it");
    }
}
cmp_ok($inserts, '>=', 20, 'control: the INSERT scan found the KTP writes');

my $updates = 0;
while ($SOURCE =~ /UPDATE\s+(ktp_\w+|hlstats_Events_(?:Frags|PlayerActions))\s+SET\s(.*?)\bWHERE\b/gs) {
    my ($table, $set) = ($1, $2);
    $updates++;
    for my $col ($set =~ /(?:^|,)\s*(\w+)\s*=(?!=)/mg) {
        ok($listed{$table}{$col}, "UPDATE $table sets $col, and the check reads it");
    }
}
cmp_ok($updates, '>=', 5, 'control: the UPDATE scan found the KTP writes');

for my $var (qw(fc_clock_sql fc_pos_sql)) {
    my ($built) = ($SOURCE =~ /\$\Q$var\E (?:\.)?= (.*?);\n/s);
    ok(defined($built), "control: \$$var is built in the source");
    for my $col (($built // '') =~ /,\s*(\w+)\s*=/g) {
        ok($listed{hlstats_Events_Frags}{$col}, "frag context sets $col through \$$var");
    }
}

# ...and lists nothing the shipped file no longer writes.
my %stock = map { ("hlstats_Events_$_" => 1) } keys %g_eventTables;
for my $table (sort keys %{$expected}) {
    for my $col (@{$expected->{$table}}) {
        next if ($stock{$table} && grep { $_ eq $col } ('eventTime', 'serverId', 'map', 'match_id',
            @{$g_eventTables{$table =~ s/^hlstats_Events_//r}}));
        like($SOURCE, qr/\b\Q$col\E\b\s*=|[(,]\s*\Q$col\E\s*[,)]/,
            "$table.$col is still written somewhere");
    }
}

# --- behaviour against scripted column lists ------------------------------------
sub present {
    my (%drop) = @_;
    my @rows;
    for my $table (keys %{$expected}) {
        next if ($drop{$table} && !ref($drop{$table}));
        my %gone = map { $_ => 1 } @{ref($drop{$table}) ? $drop{$table} : []};
        my %seen;
        push @rows, map { [$table, $_] }
            grep { !$gone{$_} && !$seen{$_}++ } @{$expected->{$table}};
    }
    return \@rows;
}
sub reset_state { @queries = (); @query_results = (); @alarms = (); @logged = (); $query_dies = 0; }

reset_state();
@query_results = (present());
is(ktpCheckWrittenSchema(), 0, 'a complete schema reports nothing missing');
is(scalar(@alarms), 0, 'and raises no alarm');
like($logged[-1], qr/^HLSTATSX Schema check: \d+ tables, every written column present/,
    'one summary line says the check ran');
is(scalar(@queries), 1, 'it costs one query');
like($queries[0], qr/MAX_EXECUTION_TIME\(\d+\)/, 'under an execution-time guard');
like($queries[0], qr/information_schema\.COLUMNS/, 'against information_schema');
like($queries[0], qr/TABLE_SCHEMA = DATABASE\(\)/, 'scoped to the connected database');
like($queries[0], qr/'ktp_matches'/, 'naming the tables it writes');

reset_state();
@query_results = (present(ktp_matches => ['end_status']));
is(ktpCheckWrittenSchema(), 1, 'one missing column is counted');
is(scalar(@alarms), 1, 'one alarm');
like($alarms[0], qr/^KTP_SCHEMA_MISSING column ktp_matches\.end_status does not exist/,
    'naming the table and column');

reset_state();
@query_results = (present(ktp_damage_events => ['producer_sequence', 'health_after']));
is(ktpCheckWrittenSchema(), 2, 'two missing columns');
is(scalar(@alarms), 2, 'two alarms, one per column');

reset_state();
@query_results = (present(ktp_aim_vis => 1));
my $aim_cols = scalar(@{$expected->{ktp_aim_vis}});
is(ktpCheckWrittenSchema(), $aim_cols, 'a missing table counts all of its columns');
is(scalar(@alarms), 1, 'but raises one alarm, not one per column');
like($alarms[0], qr/^KTP_SCHEMA_MISSING table ktp_aim_vis does not exist/, 'naming the table');

reset_state();
@query_results = ([map { [uc($_->[0]), uc($_->[1])] } @{present()}]);
is(ktpCheckWrittenSchema(), 0, 'names are compared without regard to case');

reset_state();
@query_results = ([]);
is(ktpCheckWrittenSchema(), -1, 'no visible tables at all is a different condition');
is(scalar(@alarms), 1, 'reported once, not as every column missing');
like($alarms[0], qr/^KTP_SCHEMA_UNCHECKED /, 'as unchecked');

reset_state();
@query_results = (undef);
my $rv = eval { ktpCheckWrittenSchema() };
is($rv, -1, 'a failed read returns instead of stopping the daemon');
like($alarms[0] // '', qr/^KTP_SCHEMA_UNCHECKED could not read/, 'and says the check did not run');

reset_state();
$query_dies = 1;
$g_sql_error_count = 0;
$rv = eval { ktpCheckWrittenSchema() };
is($rv, -1, 'a library whose doQuery dies on failure does not stop the daemon either');
is($g_sql_error_count, 1, 'and its failure is counted, since that library never reached its own counter');
like($alarms[0] // '', qr/^KTP_SCHEMA_UNCHECKED could not read/, 'and reports it the same way');

# --- wiring in the shipped file --------------------------------------------------
my ($loop_at) = ($SOURCE =~ /(.*?)^while \(\$loop = &getLine\(\)\) \{/ms);
like($loop_at, qr/^&ktpCheckWrittenSchema\(\);/m, 'the check runs at startup, before the main loop');
my ($after_connect) = ($SOURCE =~ /^&doConnect;\n(.*?)^while \(\$loop/ms);
like($after_connect // '', qr/^&ktpCheckWrittenSchema\(\);/m, 'after the database connection is up');
my ($after_reset) = ($SOURCE =~ /^\$g_sql_error_count = 0;\n(.*?)^while \(\$loop/ms);
like($after_reset // '', qr/^&ktpCheckWrittenSchema\(\);/m,
    'and after the health counters are zeroed, so its failure still counts');
unlike(body_of('ktpCheckWrittenSchema'), qr/\b(?:die|exit)\b/, 'and nothing in it stops the daemon');

done_testing();
