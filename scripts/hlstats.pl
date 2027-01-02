#!/usr/bin/perl
# HLstatsX Community Edition - Real-time player and clan rankings and statistics
# Copyleft (L) 2008-20XX Nicholas Hastings (nshastings@gmail.com)
# http://www.hlxcommunity.com
#
# HLstatsX Community Edition is a continuation of 
# ELstatsNEO - Real-time player and clan rankings and statistics
# Copyleft (L) 2008-20XX Malte Bayer (steam@neo-soft.org)
# http://ovrsized.neo-soft.org/
# 
# ELstatsNEO is an very improved & enhanced - so called Ultra-Humongus Edition of HLstatsX
# HLstatsX - Real-time player and clan rankings and statistics for Half-Life 2
# http://www.hlstatsx.com/
# Copyright (C) 2005-2007 Tobias Oetzel (Tobi@hlstatsx.com)
#
# HLstatsX is an enhanced version of HLstats made by Simon Garner
# HLstats - Real-time player and clan rankings and statistics for Half-Life
# http://sourceforge.net/projects/hlstats/
# Copyright (C) 2001  Simon Garner
#             
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 2
# of the License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.
# 
# For support and installation notes visit http://www.hlxcommunity.com

use strict;
no strict 'vars';

$SIG{HUP} = 'HUP_handler';
$SIG{INT} = 'INT_handler';  # unix
$SIG{INT2} = 'INT_handler';  # windows
# systemd stops the unit with SIGTERM. With no handler Perl died inside
# IO::Select::can_read and the unit reported status=6/ABRT on every clean
# restart, firing OnFailure= for a stop that was asked for. Same flush-and-exit
# path as SIGINT. Set AFTER the requires below -- see there for why.

##
## Settings
##

# $opt_configfile - Absolute path and filename of configuration file.
$opt_configfile = "./hlstats.conf";

# $opt_libdir - Directory to look in for local required files
#               (our *.plib, *.pm files).
$opt_libdir = "./";


##
##
################################################################################
## No need to edit below this line
##

use Getopt::Long;
use Time::Local;
use IO::Socket;
use IO::Select;
use DBI;
use Digest::MD5;
use Encode;
use Socket qw(sockaddr_in inet_ntoa SO_RCVBUF);
use bytes;

require "$opt_libdir/ConfigReaderSimple.pm";
require "$opt_libdir/TRcon.pm";
require "$opt_libdir/BASTARDrcon.pm";
require "$opt_libdir/HLstats_Server.pm";
require "$opt_libdir/HLstats_Player.pm";
require "$opt_libdir/HLstats_Game.pm";
do "$opt_libdir/HLstats_GameConstants.plib";
do "$opt_libdir/HLstats.plib";

# BASTARDrcon.pm has a bare `use sigtrap`, which is stack-trace
# old-interface-signals -- a list carrying TERM but not INT or HUP. Loaded above,
# it overwrites any earlier $SIG{TERM}, so this must come after the requires.
$SIG{TERM} = 'INT_handler';
do "$opt_libdir/HLstats_EventHandlers.plib";

$|=1;
Getopt::Long::Configure ("bundling");

$last_trend_timestamp = 0;

binmode STDIN, ":utf8";
binmode STDOUT, ":utf8";

##
## Functions
##

sub lookupPlayer
{
	my ($saddr, $id, $uniqueid) = @_;
	if (defined($g_servers{$saddr}->{"srv_players"}->{"$id/$uniqueid"}))
	{
		return $g_servers{$saddr}->{"srv_players"}->{"$id/$uniqueid"};
	}
	return undef;
}

sub removePlayer
{
	my ($saddr, $id, $uniqueid, $dontUpdateCount) = @_;
	my $deleteplayer = 0;
	if(defined($g_servers{$saddr}->{"srv_players"}->{"$id/$uniqueid"}))
	{
		$deleteplayer = 1;
	}
	else
	{
		&::printEvent("400", "Bad attempted delete ($saddr) ($id/$uniqueid)");
	}

	if ($deleteplayer == 1) {
		$g_servers{$saddr}->{"srv_players"}->{"$id/$uniqueid"}->playerCleanup();
		delete($g_servers{$saddr}->{"srv_players"}->{"$id/$uniqueid"});
		if (!$dontUpdateCount)  # double negative, i know...
		{
			$g_servers{$saddr}->updatePlayerCount();
		}
	}
}

sub checkBonusRound
{
   if ($g_servers{$s_addr}->{bonusroundtime} > 0 && ($::ev_remotetime > ($g_servers{$s_addr}->{bonusroundtime_ts} + $g_servers{$s_addr}->{bonusroundtime}))) {
		if ($g_servers{$s_addr}->{bonusroundtime_state} == 1) {
			&printEvent("SERVER", "Bonus Round Expired",1);
		}
		$g_servers{$s_addr}->set("bonusroundtime_state",0);
	}
	
	if($g_servers{$s_addr}->{bonusroundignore} == 1 && $g_servers{$s_addr}->{bonusroundtime_state} == 1) {
		return 1;
	}
	return 0;
}

sub is_number ($) { ( $_[0] ^ $_[0] ) eq '0' }


#
# void printNotice (string notice)
#
# Prins a debugging notice to stdout.
#

sub printNotice
{
	my ($notice) = @_;
	
	if ($g_debug > 1) {
		print ">> $notice\n";
	}
}

# BEGIN KTP UNCONDITIONAL ALARM
#
# void printAlarm (string code, string description)
#
# An alarm whose audibility is a side effect of DebugLevel is not an alarm.
# printEvent prints only when $g_debug > 0 in UDP mode, and its force_output
# escape hatch is reachable only under --stdin, so every detector routed
# through it goes silent the day someone quietens the daemon -- including the
# ones whose whole job is to report that a stats stream has stopped.
#
# Reserved for conditions an operator must see at any DebugLevel: bounded in
# volume, and reporting data that is being lost or a pipeline that has gone
# quiet. Per-event drop reports do not qualify; they would flood a daemon that
# was deliberately quietened.
#
# This lifts printEvent's gate rather than reimplementing it, so the line
# format stays identical and anything grepping these codes is unaffected.
# force_output covers --stdin, where the debug clause never applies.
sub printAlarm
{
	my ($code, $description) = @_;

	local $g_debug = 1;
	&printEvent($code, $description, 1, 1);
}
# END KTP UNCONDITIONAL ALARM

sub track_hlstats_trend
{
	if ($last_trend_timestamp > 0) {
		if ($last_trend_timestamp+299 < $ev_daemontime) {
			my $query = "
				SELECT 
					COUNT(*),
					a.game
				FROM
					hlstats_Players a
				INNER JOIN
					(
						SELECT
							game
						FROM
							hlstats_Servers
						GROUP BY
							game
					) AS b 
				ON
					a.game = b.game
				GROUP BY
					a.game
			";
			my $result = &execCached("get_total_player_counts", $query);
			my $insvalues = "";
			while ( my($total_players, $game) = $result->fetchrow_array) {
				my $query = "
					SELECT
						SUM(kills),
						SUM(headshots),
						COUNT(serverId),
						SUM(act_players),
						SUM(max_players)
					FROM
						hlstats_Servers
					WHERE
						game=?
				";
				my $data = &execCached("get_game_stat_counts", $query, &quoteSQL($game));
				my ($total_kills, $total_headshots, $total_servers, $act_slots, $max_slots) = $data->fetchrow_array;
				if ($max_slots > 0) {
					if ($act_slots > $max_slots) {
						$act_slots = $max_slots;
					}
				}
				if ($insvalues ne "") {
					$insvalues .= ",";
				}
				$insvalues .= "
					(
						$ev_daemontime,
						'".&quoteSQL($game)."',
						$total_players,
						$total_kills,
						$total_headshots,
						$total_servers,
						$act_slots,
						$max_slots
					)
				";
			}
			if ($insvalues ne "") {
				&execNonQuery("
					INSERT INTO
						hlstats_Trend
						(
							timestamp,
							game,
							players,
							kills,
							headshots,
							servers,
							act_slots,
							max_slots
						)
						VALUES $insvalues
				");
			}
			$last_trend_timestamp = $ev_daemontime;
			&::printEvent("HLSTATSX", "Insert new server trend timestamp", 1);
		}
	} else {
		$last_trend_timestamp = $ev_daemontime;
	}  
}

sub send_global_chat
{
	my ($message) = @_;
	while( my($server) = each(%g_servers))
	{	
		if ($server ne $s_addr && $g_servers{$server}->{"srv_players"})
		{
			my @userlist;
			my %players_temp=%{$g_servers{$server}->{"srv_players"}};
			my $pcount = scalar keys %players_temp;
			
			if ($pcount > 0) {
				while ( my($pl, $b_player) = each(%players_temp) ) {
					my $b_userid  = $b_player->{userid};
					if ($g_global_chat == 2)  {
						my $b_steamid = $b_player->{uniqueid};
						if ($g_servers{$server}->is_admin($b_steamid) == 1) {
							if (($b_player->{display_events} == 1) && ($b_player->{display_chat} == 1)) {
								push(@userlist, $b_player->{userid});
							} 
						}
					} else {  
						if (($b_player->{display_events} == 1) && ($b_player->{display_chat} == 1)) {
							push(@userlist, $b_player->{userid});
						}
					}
				}
				$g_servers{$server}->messageMany($message, 0, @userlist);
			}
		}
	}
}

#
# void buildEventInsertData ()
#
# Ran at startup to init event table queues, build initial queries, and set allowed-null columns
#

my %g_eventtable_data = ();

sub buildEventInsertData
{
	my $insertType = "";
	$insertType = " DELAYED" if ($db_lowpriority);
	while ( my ($table, $colsref) = each(%g_eventTables) )
	{
		$g_eventtable_data{$table}{queue} = [];
		$g_eventtable_data{$table}{nullallowed} = 0;
		$g_eventtable_data{$table}{lastflush} = $ev_daemontime;
		$g_eventtable_data{$table}{query} = "
		INSERT$insertType INTO
			hlstats_Events_$table
			(
				eventTime,
				serverId,
				map,
				match_id"
				;
		my $j = 0;
		foreach $i (@{$colsref})
		{
			$g_eventtable_data{$table}{query} .= ",\n$i";
			if (substr($i, 0, 4) eq 'pos_') {
				$g_eventtable_data{$table}{nullallowed} |= (1 << $j);
			}
			$j++;
		}
		$g_eventtable_data{$table}{query} .= ") VALUES\n";
	}
}

#
# void recordEvent (string table, array cols, bool getid, [mixed eventData ...])
#
# Queues an event for addition to an Events table, flushing when hitting table queue limit.
#

sub recordEvent
{
	my $table = shift;
	my $unused = shift;
	my @coldata = @_;

	# KTP: Get match_id from context if active for this server (NULL if no match)
	# Only tag events with match_id when round is live (filter freeze-time kills)
	my $ktp_match_id_sql = "NULL";
	if (defined($g_ktpMatchContext{$s_addr}) && $g_ktpMatchContext{$s_addr}{match_id} ne "") {
		if (!defined($g_ktpMatchContext{$s_addr}{round_live}) || $g_ktpMatchContext{$s_addr}{round_live}) {
			$ktp_match_id_sql = "'".quoteSQL($g_ktpMatchContext{$s_addr}{match_id})."'";
		}
	}

	my $value = "(FROM_UNIXTIME($::ev_unixtime),".$g_servers{$s_addr}->{'id'}.",'".quoteSQL($g_servers{$s_addr}->get_map())."',".$ktp_match_id_sql;
	$j = 0;
	for $i (@coldata) {
		if ($g_eventtable_data{$table}{nullallowed} & (1 << $j) && (!defined($i) || $i eq "")) {
			$value .= ",NULL";
		} elsif (!defined($i)) {
			$value .= ",''";
		} else {
			$value .= ",'".quoteSQL($i)."'";
		}
		$j++;
	}
	$value .= ")";
	
	push(@{$g_eventtable_data{$table}{queue}}, $value);
	
	if (scalar(@{$g_eventtable_data{$table}{queue}}) > $g_event_queue_size)
	{
		flushEventTable($table);
	}
}

sub flushEventTable
{
	my ($table) = @_;
	
	if (scalar(@{$g_eventtable_data{$table}{queue}}) == 0)
	{
		return;
	}
	
	my $query = $g_eventtable_data{$table}{query};
	my @rows = @{$g_eventtable_data{$table}{queue}};
	foreach (@rows)
	{
		$query .= $_.",";
	}
	$query =~ s/,$//;
	my $rv = execNonQuery($query);
	$g_eventtable_data{$table}{lastflush} = $ev_daemontime;
	$g_eventtable_data{$table}{queue} = [];
	# KTP: say how many rows a failed batch cost, after trying each on its own.
	ktpReportBatchRetry("hlstats_Events_$table", $g_eventtable_data{$table}{query}, \@rows, "") if (!defined($rv));
}


# BEGIN KTP BATCH ROW RETRY
# A multi-row INSERT fails whole, so one row MySQL rejects used to cost every
# row queued with it. Once the batch has failed twice, each row gets one attempt
# of its own. A database that refuses the first few rows outright is down, not
# picky, so the rest are counted lost instead of each waiting on it.
sub ktpRetryBatchRows
{
	my ($head, $rows, $tail) = @_;
	my ($stored, $lost, $first_err) = (0, 0, "");
	return ($stored, $lost, $first_err) if (!$rows || !@$rows);
	&doConnect() unless ($db_conn && $db_conn->ping());
	my $index = 0;
	foreach my $row (@$rows) {
		if ($stored == 0 && $lost >= 3) {
			$lost += scalar(@$rows) - $index;
			last;
		}
		$index++;
		my $rv = $db_conn->do($head . $row . (defined($tail) ? $tail : ""));
		if (defined($rv)) {
			$stored++;
		} else {
			$lost++;
			$first_err = ($DBI::errstr || "unknown error") if ($first_err eq "");
		}
	}
	return ($stored, $lost, $first_err);
}

sub ktpReportBatchRetry
{
	my ($table, $head, $rows, $tail) = @_;
	my $queued = $rows ? scalar(@$rows) : 0;
	my ($stored, $lost, $first_err) = ktpRetryBatchRows($head, $rows, $tail);
	&printEvent("SQL_ERROR", "$table batch INSERT failed -- per-row retry stored $stored of "
		."$queued; $lost row(s) lost".($lost ? " (first error: ".substr($first_err, 0, 160).")" : ""), 1);
	return $lost;
}
# END KTP BATCH ROW RETRY

#
# array calcSkill (int skill_mode, int killerSkill, int killerKills, int victimSkill, int victimKills, string weapon)
#
# Returns an array, where the first index contains the killer's new skill, and
# the second index contains the victim's new skill. 
#

sub calcSkill
{
  my ($skill_mode, $killerSkill, $killerKills, $victimSkill, $victimKills, $weapon, $killerTeam) = @_;
  my @newSkill;
  
  # ignored bots never do a "comeback"
  return ($g_skill_minchange, $victimSkill) if ($killerSkill < 1);
  return ($killerSkill + $g_skill_minchange, $victimSkill) if ($victimSkill < 1);
  
  if ($g_debug > 2) {
    &printNotice("Begin calcSkill: killerSkill=$killerSkill");
    &printNotice("Begin calcSkill: victimSkill=$victimSkill");
  }

  my $modifier = 1.00;
  # Look up the weapon's skill modifier
  if (defined($g_games{$g_servers{$s_addr}->{game}}{weapons}{$weapon})) {
    $modifier = $g_games{$g_servers{$s_addr}->{game}}{weapons}{$weapon}{modifier};
  }

  # Calculate the new skills
  
  my $killerSkillChange = 0;
  if ($g_skill_ratio_cap > 0) {
    # SkillRatioCap, from *XYZ*SaYnt
    #
    # dgh...we want to cap the ratio between the victimkill and killerskill.  For example, if the number 1 player
    # kills a newbie, he gets 1000/5000 * 5 * 1 = 1 points.  If gets killed by the newbie, he gets 5000/1000 * 5 *1
    # = -25 points.   Not exactly fair.  To fix this, I'm going to cap the ratio to 1/2 and 2/1.
    # these numbers are designed such that an excellent player will have to get about a 2:1 ratio against noobs to
    # hold steady in points.
    my $lowratio = 0.7;
    my $highratio = 1.0 / $lowratio;
    my $ratio = ($victimSkill / $killerSkill);
    if ($ratio < $lowratio) { $ratio = $lowratio; }
    if ($ratio > $highratio) { $ratio = $highratio; }
    $killerSkillChange = $ratio * 5 * $modifier;
  } else {
    $killerSkillChange = ($victimSkill / $killerSkill) * 5 * $modifier;
  }

  if ($killerSkillChange > $g_skill_maxchange) {
    &printNotice("Capping killer skill change of $killerSkillChange to $g_skill_maxchange") if ($g_debug > 2);
    $killerSkillChange = $g_skill_maxchange;
  }
  
  my $victimSkillChange = $killerSkillChange;

  if ($skill_mode == 1)
  {
    $victimSkillChange = $killerSkillChange * 0.75;
  }
  elsif ($skill_mode == 2)
  {
    $victimSkillChange = $killerSkillChange * 0.5;
  }
  elsif ($skill_mode == 3)
  {
    $victimSkillChange = $killerSkillChange * 0.25;
  }
  elsif ($skill_mode == 4)
  {
    $victimSkillChange = 0;
  }
  elsif ($skill_mode == 5)
  {
    #Zombie Panic: Source only
    #Method suggested by heimer. Survivor's lose half of killer's gain when dying, but Zombie's only lose a quarter. 
    if ($killerTeam eq "Undead")
    {
      $victimSkillChange = $killerSkillChange * 0.5;
    }
    elsif ($killerTeam eq "Survivor")
    {
      $victimSkillChange = $killerSkillChange * 0.25;
    }
  }
  
  if ($victimSkillChange > $g_skill_maxchange) {
    &printNotice("Capping victim skill change of $victimSkillChange to $g_skill_maxchange") if ($g_debug > 2);
    $victimSkillChange = $g_skill_maxchange;
  }
  
  if ($g_skill_maxchange >= $g_skill_minchange) {
    if ($killerSkillChange < $g_skill_minchange) {
      &printNotice("Capping killer skill change of $killerSkillChange to $g_skill_minchange") if ($g_debug > 2);
      $killerSkillChange = $g_skill_minchange;
    } 
  
    if (($victimSkillChange < $g_skill_minchange) && ($skill_mode != 4)) {
      &printNotice("Capping victim skill change of $victimSkillChange to $g_skill_minchange") if ($g_debug > 2);
      $victimSkillChange = $g_skill_minchange;
    }
  }
  if (($killerKills < $g_player_minkills ) || ($victimKills < $g_player_minkills )) {
    $killerSkillChange = $g_skill_minchange;
    if ($skill_mode != 4) {
      $victimSkillChange = $g_skill_minchange;
    } else {
      $victimSkillChange = 0;
    }  
  }
  
  $killerSkill += $killerSkillChange;
  $victimSkill -= $victimSkillChange;
  
  # we want int not float
  $killerSkill = sprintf("%d", $killerSkill + 0.5);
  $victimSkill = sprintf("%d", $victimSkill + 0.5);
  
  if ($g_debug > 2) {
    &printNotice("End calcSkill: killerSkill=$killerSkill");
    &printNotice("End calcSkill: victimSkill=$victimSkill");
  }

  return ($killerSkill, $victimSkill);
}

sub calcL4DSkill
{
	my ($killerSkill, $weapon, $difficulty) = @_;
	
	# ignored bots never do a "comeback"
	#return ($killerSkill, $victimSkill) if ($killerSkill < 1);
	#return ($killerSkill, $victimSkill)	if ($victimSkill < 1);
	
	if ($g_debug > 2) {
		&printNotice("Begin calcSkill: killerSkill=$killerSkill");
	}

	my $modifier = 1.00;
	# Look up the weapon's skill modifier
	if (defined($g_games{$g_servers{$s_addr}->{game}}{weapons}{$weapon})) {
		$modifier = $g_games{$g_servers{$s_addr}->{game}}{weapons}{$weapon}{modifier};
	}

	# Calculate the new skills

	my $diffweight = 0.5;
	if ($difficulty > 0) {
			$diffweight = $difficulty / 2;
	}

	my $killerSkillChange = $modifier * $diffweight;

	if ($killerSkillChange > $g_skill_maxchange) {
		&printNotice("Capping killer skill change of $killerSkillChange to $g_skill_maxchange") if ($g_debug > 2);
		$killerSkillChange = $g_skill_maxchange;
	}

	if ($g_skill_maxchange >= $g_skill_minchange) {
		if ($killerSkillChange < $g_skill_minchange) {
			&printNotice("Capping killer skill change of $killerSkillChange to $g_skill_minchange") if ($g_debug > 2);
			$killerSkillChange = $g_skill_minchange;
		} 
	}
	
	$killerSkill += $killerSkillChange;
	# we want int not float
	$killerSkill = sprintf("%d", $killerSkill + 0.5);
	
	if ($g_debug > 2) {
		&printNotice("End calcSkill: killerSkill=$killerSkill");
	}
	
	return $killerSkill;
}


# Gives members of 'team' an extra 'reward' skill points. Members of the team
# who have been inactive (no events) for more than 2 minutes are not rewarded.
#

sub rewardTeam
{
	my ($team, $reward, $actionid, $actionname, $actioncode) = @_;
	$rcmd = $g_servers{$s_addr}->{broadcasting_command};
	
	my $player;
	
	&printNotice("Rewarding team \"$team\" with \"$reward\" skill for action \"$actionid\" ...");
	my @userlist;
	foreach $player (values(%g_players)) {
		my $player_team      = $player->{team};
		my $player_timestamp = $player->{timestamp};
		if (($g_servers{$s_addr}->{ignore_bots} == 1) && (($player->{is_bot} == 1) || ($player->{userid} <= 0))) {
			$desc = "(IGNORED) BOT: ";
		} else {
			if ($player_team eq $team) {
				if ($g_debug > 2) {
					&printNotice("Rewarding " . $player->getInfoString() . " with \"$reward\" skill for action \"$actionid\"");
				}
				
				&recordEvent(
					"TeamBonuses", 0,
					$player->{playerid},
					$actionid,
					$reward
					);
				$player->increment("skill", $reward, 1);
				$player->increment("session_skill", $reward, 1);
				$player->updateDB();
			}
			if ($player->{is_bot} == 0 && $player->{userid} > 0 && $player->{display_events} == 1) {
				push(@userlist, $player->{userid});
			}    
		}
	}
	if (($g_servers{$s_addr}->{broadcasting_events} == 1) && ($g_servers{$s_addr}->{broadcasting_player_actions} == 1)) {
		my $coloraction = $g_servers{$s_addr}->{format_action};
		my $verb = "got";
		if ($reward < 0) {
			$verb = "lost";
		}
		my $msg = sprintf("%s %s %s points for %s%s", $team, $verb, abs($reward), $coloraction, $actionname);
		$g_servers{$s_addr}->messageMany($msg, 0, @userlist);
	}
}


#
# int getPlayerId (uniqueId)
#
# Looks up a player's ID number, from their unique (WON) ID. Returns their PID.
#

sub getPlayerId
{
	my ($uniqueId) = @_;

	my $query = "
		SELECT
			playerId
		FROM
			hlstats_PlayerUniqueIds
		WHERE
			uniqueId='" . &::quoteSQL($uniqueId) . "' AND
			game='" . $g_servers{$s_addr}->{game} . "'
	";
	my $result = &doQuery($query);

	if ($result->rows > 0) {
		my ($playerId) = $result->fetchrow_array;
		$result->finish;
		return $playerId;
	} else {
		$result->finish;
		return 0;
	}
}


#
# int updatePlayerProfile (object player, string field, string value)
#
# Updates a player's profile information in the database.
#

sub updatePlayerProfile
{
	my ($player, $field, $value) = @_;
	$rcmd = $g_servers{$s_addr}->{player_command};
	
	unless ($player) {
		&printNotice("updatePlayerInfo: Bad player");
		return 0;
	}

	$value = &quoteSQL($value);
	if ($value eq "none" || $value eq " ") {
		$value = "";
	}
	
	my $playerName = &abbreviate($player->{name});
	my $playerId   = $player->{playerid};

	&execNonQuery("
		UPDATE
			hlstats_Players
		SET
			$field='$value'
		WHERE
			playerId=$playerId
	");
	
	if ($g_servers{$s_addr}->{player_events} == 1) {
		my $p_userid  = $g_servers{$s_addr}->format_userid($player->{userid});
		my $p_is_bot  = $player->{is_bot};
		$cmd_str = $rcmd." $p_userid ".$g_servers{$s_addr}->quoteparam("SET command successful for '$playerName'.");
		$g_servers{$s_addr}->dorcon($cmd_str);
	}
	return 1;
}

#
# mixed getClanId (string name)
#
# Looks up a player's clan ID from their name. Compares the player's name to tag
# patterns in hlstats_ClanTags. Patterns look like:  [AXXXXX] (matches 1 to 6
# letters inside square braces, e.g. [ZOOM]Player)  or  =\*AAXX\*= (matches
# 2 to 4 letters between an equals sign and an asterisk, e.g.  =*RAGE*=Player).
#
# Special characters in the pattern:
#    A    matches one character  (i.e. a character is required)
#    X    matches zero or one characters  (i.e. a character is optional)
#    a    matches literal A or a
#    x    matches literal X or x
#
# If no clan exists for the tag, it will be created. Returns the clan's ID, or
# 0 if the player is not in a clan.
#

sub getClanId
{
	my ($name) = @_;
	my $clanTag  = "";
	my $clanName = "";
	my $clanId   = 0;
	my $result = &doQuery("
		SELECT
			pattern,
			position,
			LENGTH(pattern) AS pattern_length
		FROM
			hlstats_ClanTags
		ORDER BY
			pattern_length DESC,
			id
	");
	
	while ( my($pattern, $position) = $result->fetchrow_array) {
		my $regpattern = quotemeta($pattern);
		$regpattern =~ s/([A-Za-z0-9]+[A-Za-z0-9_-]*)/\($1\)/; # to find clan name from tag
		$regpattern =~ s/A/./g;
		$regpattern =~ s/X/.?/g;
		
		if ($g_debug > 2) {
			&printNotice("regpattern=$regpattern");
		}
		
		if ((($position eq "START" || $position eq "EITHER") && $name =~ /^($regpattern).+/i) ||
			(($position eq "END"   || $position eq "EITHER") && $name =~ /.+($regpattern)$/i)) {
			
			if ($g_debug > 2) {
				&printNotice("pattern \"$regpattern\" matches \"$name\"! 1=\"$1\" 2=\"$2\"");
			}
			
			$clanTag  = $1;
			$clanName = $2;
			last;
		}
	}
	
	unless ($clanTag) {
		return 0;
	}

	my $query = "
		SELECT
			clanId
		FROM
			hlstats_Clans
		WHERE
			tag='" . &quoteSQL($clanTag) . "' AND
			game='$g_servers{$s_addr}->{game}'
		";
	$result = &doQuery($query);

	if ($result->rows) {
		($clanId) = $result->fetchrow_array;
		$result->finish;
		return $clanId;
	} else {
		# The clan doesn't exist yet, so we create it.
		$query = "
			REPLACE INTO
				hlstats_Clans
				(
					tag,
					name,
					game
				)
			VALUES
			(
				'" . &quoteSQL($clanTag)  . "',
				'" . &quoteSQL($clanName) . "',
				'".&quoteSQL($g_servers{$s_addr}->{game})."'
			)
		";
		&execNonQuery($query);
		
		$clanId = $db_conn->{'mysql_insertid'};

		&printNotice("Created clan \"$clanName\" <C:$clanId> with tag "
				. "\"$clanTag\" for player \"$name\"");
		return $clanId;
	}
}

#
# object getServer (string address, int port)
#
# Looks up a server's ID number in the Servers table, by searching for a
# matching IP address and port. NOTE you must specify IP addresses in the
# Servers table, NOT hostnames.
#
# Returns a new "Server object".
#

sub getServer
{
	my ($address, $port) = @_;

	my $query = "
		SELECT
			a.serverId,
			a.game,
			a.name,
			a.rcon_password,
			a.publicaddress,
			IFNULL(b.`value`,3) AS game_engine,
			IFNULL(c.`realgame`, 'hl2mp') AS realgame,
			IFNULL(a.max_players, 0) AS maxplayers
			
		FROM
			hlstats_Servers a LEFT JOIN hlstats_Servers_Config b on a.serverId = b.serverId AND b.`parameter` = 'GameEngine' LEFT JOIN `hlstats_Games` c ON a.game = c.code
		WHERE
			address=? AND
			port=? LIMIT 1
		";
	my @vals = (
		$address,
		$port
	);
	my $result = &execCached("get_server_information", $query, @vals);

	if ($result->rows) {
		my ($serverId, $game, $name, $rcon_pass, $publicaddress, $gameengine, $realgame, $maxplayers) = $result->fetchrow_array;
		$result->finish;
		if (!defined($g_games{$game})) {
			$g_games{$game} = new HLstats_Game($game);
			&ktpAssertActionsSeeded($game);
		}
		# l4d code should be reused for l4d2
		# trying first using l4d as "realgame" code for l4d2 in db. if default server config settings won't work, will leave as own "realgame" code in db but uncomment line.
		#$realgame = "l4d" if $realgame eq "l4d2";
		
		return new HLstats_Server($serverId, $address, $port, $name, $rcon_pass, $game, $publicaddress, $gameengine, $realgame, $maxplayers);
	} else {
		$result->finish;
		return 0;
	}
}

#
# 
#
#
#

sub queryServer
{
	my ($iaddr, $iport, @query)            = @_;
	my $game = "";
	my $timeout=2;
	my $message = IO::Socket::INET->new(Proto=>"udp",Timeout=>$timeout,PeerPort=>$iport,PeerAddr=>$iaddr) or die "Can't make UDP socket: $@";
	$message->send("\xFF\xFF\xFF\xFFTSource Engine Query\x00");
	my ($datagram,$flags);
	my $end = time + $timeout;
	my $rin = '';
	vec($rin, fileno($message), 1) = 1;

	my %hash = ();
	my $challenged = 0;

	while (1) {
		my $timeleft = $end - time;
		last if ($timeleft <= 0);
		my ($nfound, $t) = select(my $rout = $rin, undef, undef, $timeleft);
		last if ($nfound == 0); # either timeout or end of file
		$message->recv($datagram,1024,$flags);

		# 'A': the server answers with a challenge it wants echoed back. Echo it
		# once; unpacked as an info reply it yields a plausible-looking map name.
		if (defined($datagram) && length($datagram) >= 9 && $challenged == 0) {
			my ($chal_header, $chal_type) = unpack("LC", $datagram);
			if ($chal_header == 0xFFFFFFFF && $chal_type == 0x41) {
				$challenged = 1;
				$message->send("\xFF\xFF\xFF\xFFTSource Engine Query\x00" . substr($datagram, 5, 4));
				next;
			}
		}

		my $info = &ktpParseServerInfo($datagram);
		next if (!defined($info));
		%hash = %{$info};
		last;
	}

	return @hash{@query};
}


#
# hashref ktpParseServerInfo (string datagram)
#
# An A2S_INFO reply's fields, or undef for anything else on the wire. Unpacking
# every datagram the socket produced turned challenge and stray packets into
# non-empty garbage that the caller could not tell from a map name.
#

sub ktpParseServerInfo
{
	my ($datagram) = @_;

	return undef if (!defined($datagram) || length($datagram) < 6);

	my ($header, $type) = unpack("LC", $datagram);
	return undef if ($header != 0xFFFFFFFF);

	my %info = ();
	if ($type == 0x49) {        # 'I' -- Source query format, what ReHLDS answers
		@info{qw/key type netver hostname mapname gamedir gamename id numplayers maxplayers numbots dedicated os passreq secure gamever edf port/} = unpack("LCCZ*Z*Z*Z*vCCCCCCCZ*Cv",$datagram);
	} elsif ($type == 0x6D) {   # 'm' -- legacy GoldSrc format, address first
		@info{qw/key type address hostname mapname gamedir gamename numplayers maxplayers netver dedicated os passreq ismod/} = unpack("LCZ*Z*Z*Z*Z*CCCCCCC",$datagram);
	} else {
		return undef;
	}

	return \%info;
}


sub getServerMod
{
	my ($address, $port) = @_;
	my ($playgame);

	&printEvent ("DETECT", "Querying $address".":$port for gametype");

	my @query = (
			'gamename',
			'gamedir',
			'hostname',
			'numplayers',
			'maxplayers',
			'mapname'
			);

	my ($gamename, $gamedir, $hostname, $numplayers, $maxplayers, $mapname) = &queryServer($address, $port, @query);

	if ($gamename =~ /^Counter-Strike$/i) {
		$playgame = "cstrike";
	} elsif ($gamename =~ /^Counter-Strike/i) {
		$playgame = "css";
	} elsif ($gamename =~ /^Team Fortress C/i) {
		$playgame = "tfc";
	} elsif ($gamename =~ /^Team Fortress/i) {
		$playgame = "tf";
	} elsif ($gamename =~ /^Day of Defeat$/i) {
		$playgame = "dod";
	} elsif ($gamename =~ /^Day of Defeat/i) {
		$playgame = "dods";
	} elsif ($gamename =~ /^Insurgency/i) {
		$playgame = "insmod";
	} elsif ($gamename =~ /^Neotokyo/i) {
		$playgame = "nts";
	} elsif ($gamename =~ /^Fortress Forever/i) {
		$playgame = "ff";
	} elsif ($gamename =~ /^Age of Chivalry/i) {
		$playgame = "aoc";
	} elsif ($gamename =~ /^Dystopia/i) {
		$playgame = "dystopia";
	} elsif ($gamename =~ /^Stargate/i) {
		$playgame = "sgtls";
	} elsif ($gamename =~ /^Battle Grounds/i) {
		$playgame = "bg2";
	} elsif ($gamename =~ /^Hidden/i) {
		$playgame = "hidden";
	} elsif ($gamename =~ /^L4D /i) {
		$playgame = "l4d";
	} elsif ($gamename =~ /^Left 4 Dead 2/i) {
		$playgame = "l4d2";
	} elsif ($gamename =~ /^ZPS /i) {
		$playgame = "zps";
	} elsif ($gamename =~ /^NS /i) {
		$playgame = "ns";
	} elsif ($gamename =~ /^pvkii/i) {
		$playgame = "pvkii";
	} elsif ($gamename =~ /^CSPromod/i) {
		$playgame = "csp";
	} elsif ($gamename eq "Half-Life") {
		$playgame = "valve";
	} elsif ($gamename eq "Nuclear Dawn") {
		$playgame = "nucleardawn";
    
	# We didn't found our mod, trying secondary way. This is required for some games such as FOF and GES and is a fallback for others
	} elsif ($gamedir =~ /^ges/i) {
		$playgame = "ges";
	} elsif ($gamedir =~ /^fistful_of_frags/i || $gamedir =~ /^fof/i) {
		$playgame = "fof";
	} elsif ($gamedir =~ /^hl2mp/i) {
		$playgame = "hl2mp";
	} elsif ($gamedir =~ /^tfc/i) {
		$playgame = "tfc";
	} elsif ($gamedir =~ /^tf/i) {
		$playgame = "tf";
	} elsif ($gamedir =~ /^ins/i) {
		$playgame = "insmod";
	} elsif ($gamedir =~ /^neotokyo/i) {
		$playgame = "nts";
	} elsif ($gamedir =~ /^fortressforever/i) {
		$playgame = "ff";
	} elsif ($gamedir =~ /^ageofchivalry/i) {
		$playgame = "aoc";
	} elsif ($gamedir =~ /^dystopia/i) {
		$playgame = "dystopia";
	} elsif ($gamedir =~ /^sgtls/i) {
		$playgame = "sgtls";
	} elsif ($gamedir =~ /^hidden/i) {
		$playgame = "hidden";
	} elsif ($gamedir =~ /^left4dead/i) {
		$playgame = "l4d";
	} elsif ($gamedir =~ /^left4dead2/i) {
		$playgame = "l4d2";
	} elsif ($gamedir =~ /^zps/i) {
		$playgame = "zps";
	} elsif ($gamedir =~ /^ns/i) {
		$playgame = "ns";
	} elsif ($gamedir =~ /^bg/i) {
		$playgame = "bg2";
	} elsif ($gamedir =~ /^pvkii/i) {
		$playgame = "pvkii";
	} elsif ($gamedir =~ /^cspromod/i) {
		$playgame = "csp";
	} elsif ($gamedir =~ /^valve$/i) {
		$playgame = "valve";
    } elsif ($gamedir =~ /^nucleardawn$/i) {
		$playgame = "nucleardawn";
	} elsif ($gamedir =~ /^dinodday$/i) {
		$playgame = "dinodday";
	} else {
		# We didn't found our mod, giving up.
		&printEvent("DETECT", "Failed to get Server Mod");
		return 0;
	}
	&printEvent("DETECT", "Saving server " . $address . ":" . $port . " with gametype " . $playgame);
	&addServerToDB($address, $port, $hostname, $playgame, $numplayers, $maxplayers, $mapname);
	return $playgame;
}

sub addServerToDB
{
	my ($address, $port, $name, $game, $act_players, $max_players, $act_map) = @_;
	my $sql = "INSERT INTO hlstats_Servers (address, port, name, game, act_players, max_players, act_map) VALUES ('$address', $port, '".&quoteSQL($name)."', '".&quoteSQL($game)."', $act_players, $max_players, '".&quoteSQL($act_map)."')";
	&execNonQuery($sql);
   
	my $last_id = $db_conn->{'mysql_insertid'};
	&execNonQuery("DELETE FROM `hlstats_Servers_Config` WHERE serverId = $last_id");
	&execNonQuery("INSERT INTO `hlstats_Servers_Config` (`serverId`, `parameter`, `value`)
				SELECT $last_id, `parameter`, `value`
				FROM `hlstats_Mods_Defaults` WHERE `code` = '';");
	&execNonQuery("INSERT INTO `hlstats_Servers_Config` (`serverId`, `parameter`, `value`) VALUES
				($last_id, 'Mod', '');");
	&execNonQuery("INSERT INTO `hlstats_Servers_Config` (`serverId`, `parameter`, `value`)
				SELECT $last_id, `parameter`, `value`
				FROM `hlstats_Games_Defaults` WHERE `code` = '".&quoteSQL($game)."'
				ON DUPLICATE KEY UPDATE `value` = VALUES(`value`);");   
	&readDatabaseConfig();

	return 1;
}

#
# boolean sameTeam (string team1, string team2)
#
# This should be expanded later to allow for team alliances (e.g. TFC-hunted).
#

sub sameTeam
{
	my ($team1, $team2) = @_;
	
	if (($team1 eq $team2) && (($team1 ne "Unassigned") || ($team2 ne "Unassigned"))) {
		return 1;
	} else {
		return 0;
	}
}


#
# string getPlayerInfoString (object player, string ident)
#

sub getPlayerInfoString
{
	my ($player) = shift;
	my @ident = @_;
	
	if ($player) {
		return $player->getInfoString();
	} else {
		return "(" . join(",", @ident) . ")";
	}
}



#
# array getPlayerInfo (string player, string $ipAddr)
#
# Get a player's name, uid, wonid and team from "Name<uid><wonid><team>".
#

sub getPlayerInfo
{
	my ($player, $create_player, $ipAddr) = @_;

	if ($player =~ /^(.*?)<(\d+)><([^<>]*)><([^<>]*)>(?:<([^<>]*)>)?.*$/) {
		my $name		= $1;
		my $userid		= $2;
		my $uniqueid	= $3;
		my $team		= $4;
		my $role		= $5;
		my $bot			= 0;
		my $haveplayer  = 0;
		
		$plainuniqueid = $uniqueid;
		$uniqueid =~ s!\[U:1:(\d+)\]!'STEAM_0:'.($1 % 2).':'.int($1 / 2)!eg;
		$uniqueid =~ s/^STEAM_[0-9]+?\://;
		
		if (($uniqueid eq "Console") && ($team eq "Console")) {
		  return 0;
		}
		if ($g_servers{$s_addr}->{play_game} == L4D()) {
		#for l4d, create meta player object for each role
			if ($uniqueid eq "") {
				#infected & witch have blank steamid
				if ($name eq "infected") {
					$uniqueid = "BOT-Horde";
					$team = "Infected";
					$userid = -9;
				} elsif ($name eq "witch") {
					$uniqueid = "BOT-Witch";
					$team = "Infected";
					$userid = -10;
				} else {
					return 0;
				}
			} elsif ($uniqueid eq "BOT") {
				#all other bots have BOT for steamid
				if ($team eq "Survivor") {
					if ($name eq "Nick") {
						$userid = -11;
					} elsif ($name eq "Ellis") {
						$userid = -13;
					} elsif ($name eq "Rochelle") {
						$userid = -14;
					} elsif ($name eq "Coach") {
						$userid = -12;
					} elsif ($name eq "Louis") {
						$userid = -4;
					} elsif ($name eq "Zoey") {
						$userid = -1;
					} elsif ($name eq "Francis") {
						$userid = -2;
					} elsif ($name eq "Bill") {
						$userid = -3;
					} else {
						&printEvent("ERROR", "No survivor match for $name",0,1);
						$userid = -4;
					}
				} else {
					if ($name eq "Smoker") {
						$userid = -5;
					} elsif ($name eq "Boomer") {
						$userid = -6;
					} elsif ($name eq "Hunter") {
						$userid = -7;
					} elsif ($name eq "Spitter") {
						$userid = -15;
					} elsif ($name eq "Jockey") {
						$userid = -16;
					} elsif ($name eq "Charger") {
						$userid = -17;
					} elsif ($name eq "Tank") {
						$userid = -8;
					} else {
						&printEvent("DEBUG", "No infected match for $name",0,1);
						$userid = -8;
					}
				}
				$uniqueid = "BOT-".$name;
				$name = "BOT-".$name;
			}
		}

		if ($ipAddr eq "none") {
			$ipAddr = "";
		}
		
		$bot = botidcheck($uniqueid);
		
		if ($g_mode eq "NameTrack") {
			$uniqueid = $name;
		} else {
			if ($g_mode eq "LAN" && !$bot && $userid > 0) {
				if ($ipAddr ne "") {
					$g_lan_noplayerinfo{"$s_addr/$userid/$name"} = {
						ipaddress => $ipAddr,
						userid => $userid,
						name => $name,
						server => $s_addr
						};
					$uniqueid = $ipAddr;
				} else {
					while ( my($index, $player) = each(%g_players) ) {
						if (($player->{userid} eq $userid) &&
							($player->{name}   eq $name)) {
						
							$uniqueid = $player->{uniqueid}; 
							$haveplayer = 1;
							last;
						}   
					}
					if (!$haveplayer) {
						while ( my($index, $player) = each(%g_lan_noplayerinfo) ) {
							if (($player->{server} eq $s_addr) &&
								($player->{userid} eq $userid) &&
								($player->{name}   eq $name)) {
						
								$uniqueid = $player->{ipaddress}; 
								$haveplayer = 1;
							}    
						}  
					}
					if (!$haveplayer) {
						$uniqueid = "UNKNOWN";
					}
				}
			} else {
				# Normal (steamid) mode player and bot, as well as lan mode bots
				if ($bot) {
					$md5 = Digest::MD5->new;
					$md5->add($name);
					$md5->add($s_addr);
					$uniqueid = "BOT:" . $md5->hexdigest;
					$unique_id = $uniqueid if ($g_mode eq "LAN");
				}
			
				if ($uniqueid eq "UNKNOWN"
					|| $uniqueid eq "STEAM_ID_PENDING" || $uniqueid eq "STEAM_ID_LAN"
					|| $uniqueid eq "VALVE_ID_PENDING" || $uniqueid eq "VALVE_ID_LAN"
				) {
					return {
						name     => $name,
						userid   => $userid,
						uniqueid => $uniqueid,
						team     => $team,
						is_bot   => $bot
					};
				}
			}
		}
		
		if (!$haveplayer)
		{
			while ( my ($index, $player) = each(%g_players) ) {
				# Cannot exit loop early as more than one player can exist with same uniqueid
				# (bug? or just bad logging)
				# Either way, we disconnect any that don't match the current line
				if ($player->{uniqueid} eq $uniqueid) {
					$haveplayer = 1;
					# Catch players reconnecting without first disconnecting
					if ($player->{userid} != $userid) {
					
						&doEvent_Disconnect(
							$player->{"userid"},
							$uniqueid,
							""
						);
						$haveplayer = 0;
					}
				}
			}
		}
		
		if ($haveplayer) {
			my $player = lookupPlayer($s_addr, $userid, $uniqueid);
			if ($player) {
				#  The only time team should go /back/ to unassigned ("") is on mapchange
				#  (which is already handled in the ChangeMap handler)
				#  So ignore when team is blank (<>) from lazy log lines
				if ($team ne "" && $player->{team} ne $team) {
					&doEvent_TeamSelection(
						$userid,
						$uniqueid,
						$team
					);
				}
				if ($role ne "" && $role ne $player->{role}) {
					&doEvent_RoleSelection(
						$player->{"userid"},
						$player->{"uniqueid"},
						$role
					);
				}
				
				$player->updateTimestamp();
			}  
		} else {
			if ($userid != 0) {
				if ($create_player > 0) {
					my $preIpAddr = "";
					if ($g_preconnect->{"$s_addr/$userid/$name"}) {
						$preIpAddr = $g_preconnect->{"$s_addr/$userid/$name"}->{"ipaddress"};
					}
					# Add the player to our hash of player objects
					$g_servers{$s_addr}->{"srv_players"}->{"$userid/$uniqueid"} = new HLstats_Player(
						server => $s_addr,
						server_id => $g_servers{$s_addr}->{id},
						userid => $userid,
						uniqueid => $uniqueid,
						plain_uniqueid => $plainuniqueid,
						game => $g_servers{$s_addr}->{game},
						name => $name,
						team => $team,
						role => $role,
						is_bot => $bot,
						display_events => $g_servers{$s_addr}->{default_display_events},
						address => (($preIpAddr ne "") ? $preIpAddr : $ipAddr)
					);
					
					if ($preIpAddr ne "") {
						&printEvent("SERVER", "LATE CONNECT [$name/$userid] - steam userid validated");
						&doEvent_Connect($userid, $uniqueid, $preIpAddr);
						delete($g_preconnect->{"$s_addr/$userid/$name"});
					}
					# Increment number of players on server
					$g_servers{$s_addr}->updatePlayerCount();
				}  
			} elsif (($g_mode eq "LAN") && (defined($g_lan_noplayerinfo{"$s_addr/$userid/$name"}))) {
				if ((!$haveplayer) && ($uniqueid ne "UNKNOWN") && ($create_player > 0)) {
					$g_servers{$s_addr}->{srv_players}->{"$userid/$uniqueid"} = new HLstats_Player(
						server => $s_addr,
						server_id => $g_servers{$s_addr}->{id},
						userid => $userid,
						uniqueid => $uniqueid,
						plain_uniqueid => $plainuniqueid,
						game => $g_servers{$s_addr}->{game},
						name => $name,
						team => $team,
						role => $role,
						is_bot => $bot
					);
					delete($g_lan_noplayerinfo{"$s_addr/$userid/$name"});
					# Increment number of players on server
					
					$g_servers{$s_addr}->updatePlayerCount();
				} 
			} else {
				&printNotice("No player object available for player \"$name\" <U:$userid>");
			}
		}
		
		return {
			name     => $name,
			userid   => $userid,
			uniqueid => $uniqueid,
			team     => $team,
			is_bot   => $bot
		};
	} elsif ($player =~ /^(.+)<([^<>]+)>$/) {
		my $name     = $1;
		my $uniqueid = $2;
		my $bot      = 0;
		
		if (&botidcheck($uniqueid)) {
			$md5 = Digest::MD5->new;
			$md5->add($ev_daemontime);
			$md5->add($s_addr);
			$uniqueid = "BOT:" . $md5->hexdigest;
			$bot = 1;
		}
		return {
			name     => $name,
			uniqueid => $uniqueid,
			is_bot   => $bot
		};
	} elsif ($player =~ /^<><([^<>]+)><>$/) {
		my $uniqueid = $1;
		my $bot      = 0;
		if (&botidcheck($uniqueid)) {
			$md5 = Digest::MD5->new;
			$md5->add($ev_daemontime);
			$md5->add($s_addr);
			$uniqueid = "BOT:" . $md5->hexdigest;
			$bot = 1;
		}
		return {
			uniqueid => $uniqueid,
			is_bot   => $bot
		};
	} else {
		return 0;
	}
}


#
# hash getProperties (string propstring)
#
# Parse (key "value") properties into a hash.
#

sub getProperties
{
	my ($propstring) = @_;
	my %properties;
	my $dods_flag = 0;
	
	# `.*?` not `.+?`: an EMPTY quoted value must match here. With `.+?` the
	# quoted branch cannot match `(matchid "")` at all, so the lazy match runs on
	# to the NEXT quote pair and yields `") (map "dod_harrington` as the value --
	# a phantom match id that spread across 13 tables before anyone noticed.
	# Nothing errors, which is why it survived. Test with an empty field: a
	# malformed-input suite passes while this case still breaks.
	# `[^\s()]+` not `\S+` for the KEY: a bare-boolean key is followed by the next
	# property's own paren, and `\S+` swallows it -- `(flagindex) (map "x")` parses the
	# key as `flagindex)` and loses the pair. Measured output-neutral on 32k real tails.
	while ($propstring =~ s/^\s*\(([^\s()]+)(?:(?: "(.*?)")|(?: ([^\)]+)))?\)//) {
		my $key = $1;
		if (defined($2)) {
			if ($key eq "player") {
				if ($dods_flag == 1) {
					$key = "player_a";
					$dods_flag++;
				} elsif ($dods_flag == 2) {
					$key = "player_b";
				}
			}
			if ($2 eq "") {
				# An EMPTY quoted field is ABSENT, not a value. Storing ""
				# defeats every `// default` downstream (defined-or sees ""),
				# and numifies to 0 -- k_prone "" read as "standing" and
				# k_clip "" as an empty magazine instead of the -1 sentinel,
				# and a half with no data read as a complete one. Reachable
				# without a malformed producer: formatex truncates tail-first.
			} else {
				$properties{$key} = $2;
			}
		} elsif (defined($3)) {
			$properties{$key} = $3;
		} else {
			$properties{$key} = 1; # boolean property
		}
		if ($key eq "flagindex") {
			$dods_flag++;
		}
	}
	
	return %properties;
}


# 
# boolean like (string subject, string compare)
#
# Returns true if 'subject' equals 'compare' with optional whitespace.
#

sub like
{
	my ($subject, $compare) = @_;
	
	if ($subject =~ /^\s*\Q$compare\E\s*$/) {
		return 1;
	} else {
		return 0;
	}
}


# 
# boolean botidcheck (string uniqueid)
#
# Returns true if 'uniqueid' is that of a bot.
#

sub botidcheck
{
	# needs cleaned up
	# added /^00000000\:\d+\:0$/ check for "whichbot"
	my ($uniqueid) = @_;
	if ($uniqueid eq "BOT" || $uniqueid eq "0" || $uniqueid =~ /^00000000\:\d+\:0$/) {
		return 1
	}
	return 0;
}

sub isTrackableTeam
{
	my ($team) = @_;
	#if ($team =~ /spectator/i || $team =~ /unassigned/i || $team eq "") {
	if ($team =~ /spectator/i || $team eq "") {
		return 0;
	}
	return 1;
}

sub reloadConfiguration
{
	&flushAll;
	&readDatabaseConfig;
	# The action cache was just rebuilt, so every verdict in here was reached
	# against the old one: a code seeded since the last reload resolves now.
	# Left stale, a SIGHUP cannot clear what the ingest monitor reads hourly.
	%g_ktpUnresolvedActions = ();
}


sub flushAll
{
	# we only need to flush events if we're about to shut down. they are unaffected by server/player deletion
	my ($flushevents) = @_;
	if ($flushevents)
	{
		# KTP: batched ktp_* queues are in-memory only, so a shutdown with a
		# partial batch pending loses those rows outright -- and their markers
		# were already counted as daemon_received/accepted, so the loss would
		# surface later as an unexplained health mismatch rather than as an
		# error. Drain them first, before anything else can exit.
		ktpRetryPendingFragMarkers(time() + $KTP_FRAG_RECOVERY_DELAY);
		flushShotEvents();
		flushShotMissEvents();
		flushPositionEvents();
		flushAccumulators();
		while ( my ($table, $colsref) = each(%g_eventTables) )
		{
			flushEventTable($table);
		}
		# KTP: persist scores before the accumulator goes with the process.
		ktpPersistMatchScores($_) foreach (keys %g_ktpScoreAccum);
		%g_ktpScoreAccum = ();
	}

	while( my($se, $server) = each(%g_servers))
	{
		while ( my($pl, $player) = each(%{$server->{"srv_players"}}) )
		{
			if ($player)
			{
				$player->playerCleanup();
			}
		}
		$server->flushDB();
	}
}


#
# KTP: Flush in-memory accumulators to database
# Batches Roles, Weapons, and Maps_Counts UPDATEs to reduce MySQL round-trips
#
sub flushAccumulators
{
	# Flush Roles accumulator: kills and deaths per game:role
	while (my ($key, $counts) = each(%g_roles_accum)) {
		my ($game, $code) = split(/:/, $key, 2);
		next if (!defined($game) || !defined($code));
		my $set_parts = "";
		if (($counts->{kills} || 0) > 0) {
			$set_parts .= "kills=kills+" . int($counts->{kills});
		}
		if (($counts->{deaths} || 0) > 0) {
			$set_parts .= ", " if ($set_parts ne "");
			$set_parts .= "deaths=deaths+" . int($counts->{deaths});
		}
		if ($set_parts ne "") {
			&execNonQuery("UPDATE hlstats_Roles SET $set_parts WHERE game='" . &quoteSQL($game) . "' AND code='" . &quoteSQL($code) . "'");
		}
	}
	%g_roles_accum = ();

	# Flush Weapons accumulator: kills and headshots per game:weapon
	while (my ($key, $counts) = each(%g_weapons_accum)) {
		my ($game, $code) = split(/:/, $key, 2);
		next if (!defined($game) || !defined($code));
		my $set_parts = "kills=kills+" . int($counts->{kills} || 0);
		if (($counts->{headshots} || 0) > 0) {
			$set_parts .= ", headshots=headshots+" . int($counts->{headshots});
		}
		&execNonQuery("UPDATE hlstats_Weapons SET $set_parts WHERE game='" . &quoteSQL($game) . "' AND code='" . &quoteSQL($code) . "'");
	}
	%g_weapons_accum = ();

	# Flush Maps_Counts accumulator: kills and headshots per game:map
	# ON DUPLICATE KEY UPDATE makes one bad name permanent, so withholding beats
	# writing it -- but say so, or the gap looks like a quiet evening.
	my $maps_withheld_kills = 0;
	my $maps_withheld_key = "";
	while (my ($key, $counts) = each(%g_maps_accum)) {
		my ($game, $map) = split(/:/, $key, 2);
		$map = &ktpValidMapName($map);
		if (!defined($game) || $game eq "" || $map eq "") {
			$maps_withheld_kills += int($counts->{kills} || 0);
			$maps_withheld_key = $key if ($maps_withheld_key eq "");
			next;
		}
		my $kills = int($counts->{kills} || 0);
		my $headshots = int($counts->{headshots} || 0);
		&execNonQuery("
			INSERT INTO hlstats_Maps_Counts (game, map, kills, headshots)
			VALUES ('" . &quoteSQL($game) . "', '" . &quoteSQL($map) . "', $kills, $headshots)
			ON DUPLICATE KEY UPDATE kills=kills+$kills, headshots=headshots+$headshots
		");
	}
	%g_maps_accum = ();
	if ($maps_withheld_kills > 0) {
		&printEvent("MAPSTATS", "Withheld $maps_withheld_kills kills from hlstats_Maps_Counts: "
			. "no usable map name (first accumulator key \"$maps_withheld_key\")", 1);
	}
}


##
## MAIN
##

# Options

$opt_help = 0;
$opt_version = 0;

$db_host = "localhost";
$db_user = "";
$db_pass = "";
$db_name = "hlstats";
$db_lowpriority = 1;

$s_ip = "";
$s_port = "27500";

$g_mailto = "";
$g_mailpath = "/bin/mail";
$g_mode = "Normal";
$g_deletedays = 5;
$g_requiremap = 0;
$g_debug = 1;
$g_nodebug = 0;
$g_rcon = 1;
$g_rcon_ignoreself = 0;
$g_rcon_record = 1;
$g_stdin = 0;
$g_server_ip = "";
$g_server_port = 27015;
$g_timestamp = 0;
$g_cpanelhack = 0;
$g_event_queue_size = 100;
# KTP: ktp_shot_events is the first ktp_* stream sized to need batching --
# ~2,500 rows/match, bursting to ~120/s (ENGINE_STATS_EXPANSION_PLAN_20260909.md
# §4.2).
#
# position is the second, and it was retrofitted for a measured reason. The
# "every other stream shows 0 drops" reading that left it on the per-row path
# came from the producer's own `dropped` counter, which is genuinely 0 -- but
# that counter cannot see loss that happens after log_message. The signals that
# can are `emitted - daemon_received` in ktp_capture_health and this daemon's
# own UDP socket drop counter, and both say the same thing:
# SEQUENCE_GAP_ROOT_CAUSE_UDP_INTAKE_LOSS_20260910.md measured
# emitted-minus-received == sequence_gap_count in 13 of 13 halves, and
# /proc/net/udp port 27500 carried drops=2356 -- the only socket on the box
# with any. position is ~0.6% of that loss by rate and ~73% by volume, because
# it is far and away the highest-volume per-row INSERT. The receive buffer is
# already pinned at net.core.rmem_max, so the only lever left is not stalling
# the single-threaded intake in the first place.
#
# The other three high-volume ktp_* streams were each checked and each has a
# specific blocker; they are excluded on purpose, not for lack of time:
#   damage (6.8% of rows)          -- read back at "SELECT 1 FROM
#                                     ktp_damage_events"; a queued row is
#                                     invisible to that lookup.
#   grenade_entity (6.8%)          -- read back for lifecycle dedup on
#                                     (entindex, serial) / producer_sequence;
#                                     same problem, worse consequence.
#   life (8.1%)                    -- uses the affected-row count to tell an
#                                     ignored duplicate from a real insert
#                                     ("Life boundary duplicate ignored"). A
#                                     multi-row INSERT IGNORE returns one
#                                     aggregate count, so that per-row signal
#                                     would be lost.
# Batching any of them means flushing before the dependent read (damage,
# grenade_entity) or giving up a diagnostic (life). position needs neither:
# nothing in this daemon reads ktp_position_samples, and its handler's return
# value carries no per-row semantics.
$g_ktp_shot_queue_size = 200;
@g_ktpShotQueue = ();
# The shot row's miss sibling, batched for the same reason: at most one per
# weapon actuation, so it shares the shot stream's rate.
$g_ktp_shot_miss_queue_size = 200;
@g_ktpShotMissQueue = ();
$g_ktp_position_queue_size = 200;
@g_ktpPositionQueue = ();
# Must stay above the main loop: it never exits in daemon mode, so file-scope code after it never runs.
our $KTP_RESEND_MAX_PER_GAP = 256;     # a late-accepted manifest opens a hole this wide; wider is an outage
our $KTP_RESEND_MAX_MISSING = 256;     # per stream slot
our $KTP_RESEND_MAX_PER_CMD = 32;      # sequences per rcon command
our $KTP_RESEND_MIN_INTERVAL = 2;      # seconds between rcon calls per server
our $KTP_REJECT_REASON_MAX_DISTINCT = 12;  # per (match, half, stream); the rest fold into "other"
our $KTP_REJECT_REASON_MAX_LEN = 120;      # one normalised reason, before the column's own budget
our $KTP_REPLAY_REOPEN_MAX_AGE = 21600;    # seconds; an interval older than one session is a reused id, not a replay
our $KTP_REPLAY_MOVED_START = 30;          # seconds start_time must lead created_at to say a replay moved it
our $KTP_BOUNDARY_EPOCH_MAX_LAG = 120;     # seconds a producer boundary may trail this clock; older is a replay, not a backlog
our $KTP_BOUNDARY_EPOCH_MAX_LEAD = 2;      # seconds it may lead it; whole-second truncation alone gives one
our $KTP_CONTEXT_MAX_IDLE = 1800;          # seconds with no line naming a server's match before its context is dropped
our $KTP_REBUILT_CONTEXT_DEADLINE = 660;   # seconds a rebuilt context waits for its first line; two full tech pauses fit inside
our $KTP_FRAG_RECOVERY_DELAY = 12;         # seconds a marker with no frag row waits for a late kill line before the kill is rebuilt
our $KTP_FRAG_RECOVERY_MAX_PENDING = 256;  # markers held at once; past this a marker is refused as before
our $KTP_FRAG_RECOVERY_LINE_SLACK = 2;     # seconds between a kill line's log time and its marker's event_epoch
our $KTP_FRAG_RECOVERY_GUARD_TTL = 300;    # seconds a rebuilt kill blocks its late kill line
our $KTP_LATE_HEADSHOT_WINDOW = 30;        # seconds after a boundary that a late frag_context can still refresh headshots
our $KTP_UNAGGREGATED_CHECK_INTERVAL = 300; # seconds between scans for matches that never aggregated
our $KTP_UNAGGREGATED_LOOKBACK = 86400;    # seconds back that scan reaches
our $KTP_UNAGGREGATED_SETTLE = 3600;      # seconds a match must be quiet before a missing total counts
$g_dns_resolveip = 1;
$g_dns_timeout = 5;
$g_skill_maxchange = 100;
$g_skill_minchange = 2;
$g_skill_ratio_cap = 0;
$g_geoip_binary = 0;
$g_player_minkills = 50;
$g_onlyconfig_servers = 1;
$g_track_stats_trend = 0;
%g_lan_noplayerinfo = ();
%g_preconnect = ();
$g_global_banning = 0;
$g_log_chat = 0;
$g_log_chat_admins = 0;
$g_global_chat = 0;
$g_ranktype = "skill";
$g_gi = undef;

my %dysweaponcodes = (
	"1" => "Light Katana",
	"2" => "Medium Katana",
	"3" => "Fatman Fist",
	"4" => "Machine Pistol",
	"5" => "Shotgun",
	"6" => "Laser Rifle",
	"7" => "BoltGun",
	"8" => "SmartLock Pistols",
	"9" => "Assault Rifle",
	"10" => "Grenade Launcher",
	"11" => "MK-808 Rifle",
	"12" => "Tesla Rifle",
	"13" => "Rocket Launcher",
	"14" => "Minigun",
	"15" => "Ion Cannon",
	"16" => "Basilisk",
	"17" => "Frag Grenade",
	"18" => "EMP Grenade",
	"19" => "Spider Grenade",
	"22" => "Cortex Bomb"
);

# Usage message

$usage = <<EOT
Usage: hlstats.pl [OPTION]...
Collect statistics from one or more Half-Life2 servers for insertion into
a MySQL database.

  -h, --help                      display this help and exit  
  -v, --version                   output version information and exit
  -d, --debug                     enable debugging output (-dd for more)
  -n, --nodebug                   disables above; reduces debug level
  -m, --mode=MODE                 player tracking mode (Normal, LAN or NameTrack)  [$g_mode]
      --db-host=HOST              database ip or ip:port  [$db_host]
      --db-name=DATABASE          database name  [$db_name]
      --db-password=PASSWORD      database password (WARNING: specifying the
                                    password on the command line is insecure.
                                    Use the configuration file instead.)
      --db-username=USERNAME      database username
      --dns-resolveip             resolve player IP addresses to hostnames
                                    (requires working DNS)
   -c,--configfile                Specific configfile to use, settings in this file can now
                                    be overidden with commandline settings.
      --nodns-resolveip           disables above
      --dns-timeout=SEC           timeout DNS queries after SEC seconds  [$g_dns_timeout]
  -i, --ip=IP                     set IP address to listen on for UDP log data
  -p, --port=PORT                 set port to listen on for UDP log data  [$s_port]
  -r, --rcon                      enables rcon command exec support (the default)
      --norcon                    disables rcon command exec support
  -s, --stdin                     read log data from standard input, instead of
                                    from UDP socket. Must specify --server-ip
                                    and --server-port to indicate the generator
                                    of the inputted log data (implies --norcon)
      --nostdin                   disables above
      --server-ip                 specify data source IP address for --stdin
      --server-port               specify data source port for --stdin  [$g_server_port]
  -t, --timestamp                 tells HLstatsX:CE to use the timestamp in the log
                                    data, instead of the current time on the
                                    database server, when recording events
      --notimestamp               disables above
      --event-queue-size=SIZE     manually set event queue size to control flushing
                                    (recommend 100+ for STDIN)

Long options can be abbreviated, where such abbreviation is not ambiguous.
Default values for options are indicated in square brackets [...].

Most options can be specified in the configuration file:
  $opt_configfile
Note: Options set on the command line take precedence over options set in the
configuration file. The configuration file name is set at the top of hlstats.pl.

HLstatsX: Community Edition http://www.hlxcommunity.com
EOT
;

%g_config_servers = ();


sub readDatabaseConfig()
{
	&printEvent("CONFIG", "Reading database config...", 1);
	%g_config_servers = ();
	%g_servers = ();
	%g_games = ();

	# elstatsneo: read the servers portion from the mysql database
	my $srv_id = &doQuery("SELECT serverId,CONCAT(address,':',port) AS addr FROM hlstats_Servers");
	while ( my($serverId,$addr) = $srv_id->fetchrow_array) {
		$g_config_servers{$addr} = ();
		my $serverConfig = &doQuery("SELECT parameter,value FROM hlstats_Servers_Config WHERE serverId=$serverId");
		while ( my($p,$v) = $serverConfig->fetchrow_array) {
			$g_config_servers{$addr}{$p} = $v;
		}
	}
	$srv_id->finish;
	# hlxce: read the global settings from the database!
	my $gsettings = &doQuery("SELECT keyname,value FROM hlstats_Options WHERE opttype <= 1");
	while ( my($p,$v) = $gsettings->fetchrow_array) {
		if ($g_debug > 1) {
			print "Config parameter '$p' = '$v'\n";
		}
		$tmp = "\$".$directives_mysql{$p}." = '$v'";
		#print " -> setting ".$tmp."\n";
		eval $tmp;
	}
	$gsettings->finish;
	# setting defaults

	&printEvent("DAEMON", "Proxy_Key DISABLED", 1) if ($proxy_key eq "");
	while (my($addr, $server) = each(%g_config_servers)) {
		
		if (!defined($g_config_servers{$addr}{"MinPlayers"})) {
			$g_config_servers{$addr}{"MinPlayers"}						= 6;
		}  
		if (!defined($g_config_servers{$addr}{"DisplayResultsInBrowser"})) {
			$g_config_servers{$addr}{"DisplayResultsInBrowser"}			= 0;
		}  
		if (!defined($g_config_servers{$addr}{"BroadCastEvents"})) {
			$g_config_servers{$addr}{"BroadCastEvents"}					= 0;
		}
		if (!defined($g_config_servers{$addr}{"BroadCastPlayerActions"})) {
			$g_config_servers{$addr}{"BroadCastPlayerActions"}			= 0;
		}
		if (!defined($g_config_servers{$addr}{"BroadCastEventsCommand"})) {
			$g_config_servers{$addr}{"BroadCastEventsCommand"}			= "say";
		}
		if (!defined($g_config_servers{$addr}{"BroadCastEventsCommandAnnounce"})) {
			$g_config_servers{$addr}{"BroadCastEventsCommandAnnounce"}	= "say";
		}
		if (!defined($g_config_servers{$addr}{"PlayerEvents"})) {
			$g_config_servers{$addr}{"PlayerEvents"}					= 1;
		}
		if (!defined($g_config_servers{$addr}{"PlayerEventsCommand"})) {
			$g_config_servers{$addr}{"PlayerEventsCommand"}				= "say";
		}
		if (!defined($g_config_servers{$addr}{"PlayerEventsCommandOSD"})) {
			$g_config_servers{$addr}{"PlayerEventsCommandOSD"}			= "";
		}
		if (!defined($g_config_servers{$addr}{"PlayerEventsCommandHint"})) {
			$g_config_servers{$addr}{"PlayerEventsCommandHint"}			= "";
		}
		if (!defined($g_config_servers{$addr}{"PlayerEventsAdminCommand"})) {
			$g_config_servers{$addr}{"PlayerEventsAdminCommand"}		= "";
		}
		if (!defined($g_config_servers{$addr}{"ShowStats"})) {
			$g_config_servers{$addr}{"ShowStats"}						= 1;
		}
		if (!defined($g_config_servers{$addr}{"AutoTeamBalance"})) {
			$g_config_servers{$addr}{"AutoTeamBalance"}					= 0;
		}
		if (!defined($g_config_servers{$addr}{"AutoBanRetry"})) {
			$g_config_servers{$addr}{"AutoBanRetry"}					= 0;
		}
		if (!defined($g_config_servers{$addr}{"TrackServerLoad"})) {
			$g_config_servers{$addr}{"TrackServerLoad"}					= 0;
		}
		if (!defined($g_config_servers{$addr}{"MinimumPlayersRank"})) {
			$g_config_servers{$addr}{"MinimumPlayersRank"}				= 0;
		}
		if (!defined($g_config_servers{$addr}{"Admins"})) {
			$g_config_servers{$addr}{"Admins"}							= "";
		}
		if (!defined($g_config_servers{$addr}{"SwitchAdmins"})) {
			$g_config_servers{$addr}{"SwitchAdmins"}					= 0;
		}
		if (!defined($g_config_servers{$addr}{"IgnoreBots"})) {
			$g_config_servers{$addr}{"IgnoreBots"}						= 1;
		}
		if (!defined($g_config_servers{$addr}{"SkillMode"})) {
			$g_config_servers{$addr}{"SkillMode"}						= 0;
		}
		if (!defined($g_config_servers{$addr}{"GameType"})) {
			$g_config_servers{$addr}{"GameType"}						= 0;
		}
		if (!defined($g_config_servers{$addr}{"BonusRoundTime"})) {
			$g_config_servers{$addr}{"BonusRoundTime"}					= 0;
		}
		if (!defined($g_config_servers{$addr}{"BonusRoundIgnore"})) {
			$g_config_servers{$addr}{"BonusRoundIgnore"}				= 0;
		}
		if (!defined($g_config_servers{$addr}{"Mod"})) {
			$g_config_servers{$addr}{"Mod"}								= "";
		}
		if (!defined($g_config_servers{$addr}{"EnablePublicCommands"})) {
			$g_config_servers{$addr}{"EnablePublicCommands"}			= 1;
		}
		if (!defined($g_config_servers{$addr}{"ConnectAnnounce"})) {
			# KTP policy: never inject rank/points connect messages into live
			# game chat. Missing per-server configuration must fail closed.
			$g_config_servers{$addr}{"ConnectAnnounce"}					= 0;
		}
		if (!defined($g_config_servers{$addr}{"UpdateHostname"})) {
			$g_config_servers{$addr}{"UpdateHostname"}					= 0;
		}
		if (!defined($g_config_servers{$addr}{"DefaultDisplayEvents"})) {
			$g_config_servers{$addr}{"DefaultDisplayEvents"}			= 1;
		}
	}

	&printEvent("CONFIG", "I have found the following server configs in database:", 1);
	while (my($addr, $server) = each(%g_config_servers)) {
		&printEvent("S_CONFIG", $addr, 1);
	}
	
	if ($g_geoip_binary > 0 && !defined($g_gi)) {
		my $geoipfile = "$opt_libdir/GeoLiteCity/GeoLite2-City.mmdb";
		if (-r $geoipfile) {
			eval "use GeoIP2::Database::Reader"; my $hasGeoIP = $@ ? 0 : 1;
			if ($hasGeoIP) {
				$g_gi = GeoIP2::Database::Reader->new(
						file    => $geoipfile,
						locales => [ 'en' ]
				);
			} else {
				&printEvent("ERROR", "GeoIP method set to binary file lookup but GeoIP2::Database::Reader module NOT FOUND", 1);
				$g_gi = undef;
			}
		} else {
			&printEvent("ERROR", "GeoIP method set to binary file lookup but $geoipfile NOT FOUND", 1);
			$g_gi = undef;
		}
	} elsif ($g_geoip_binary == 0 && defined($g_gi)) {
		$g_gi->close();
		$g_gi = undef;
	}
	&loadHostGroups();
}

# Read Config File

if ($opt_configfile && -r $opt_configfile) {
	$conf = ConfigReaderSimple->new($opt_configfile);
	$conf->parse();
	%directives = (
		"DBHost",					"db_host",
		"DBUsername",			"db_user",
		"DBPassword",			"db_pass",
		"DBName",					"db_name",
		"DBLowPriority",		"db_lowpriority",
		"BindIP",					"s_ip",
		"Port",						"s_port",
		"DebugLevel",			"g_debug",
		"CpanelHack",			"g_cpanelhack",
		"EventQueueSize",		"g_event_queue_size"
	);

	%directives_mysql = (
		"version",					"g_version",
		"MailTo",					"g_mailto",
		"MailPath",					"g_mailpath",
		"Mode",						"g_mode",
		"DeleteDays",				"g_deletedays",
		"UseTimestamp",				"g_timestamp",
		"DNSResolveIP",				"g_dns_resolveip",
		"DNSTimeout",				"g_dns_timeout",
		"RconIgnoreSelf",			"g_rcon_ignoreself",
		"Rcon",						"g_rcon",
		"RconRecord",				"g_rcon_record",
		"MinPlayers",				"g_minplayers",
		"SkillMaxChange",			"g_skill_maxchange",
		"SkillMinChange",			"g_skill_minchange",
		"PlayerMinKills",			"g_player_minkills",
		"AllowOnlyConfigServers",	"g_onlyconfig_servers",
		"TrackStatsTrend",			"g_track_stats_trend",
		"GlobalBanning",			"g_global_banning",
		"LogChat",					"g_log_chat",
		"LogChatAdmins",			"g_log_chat_admins",
		"GlobalChat",				"g_global_chat",
		"SkillRatioCap",			"g_skill_ratio_cap",
		"rankingtype",				"g_ranktype",
		"UseGeoIPBinary",			"g_geoip_binary",
		"Proxy_Key",				"proxy_key"
	);

#		"Servers",                "g_config_servers"
	&doConf($conf, %directives);

} else {
	print "-- Warning: unable to open configuration file '$opt_configfile'\n";
}

# Read Command Line Arguments

%copts = ();

GetOptions(
	"help|h"			=> \$copts{opt_help},
	"version|v"			=> \$copts{opt_version},
	"debug|d+"			=> \$copts{g_debug},
	"nodebug|n+"		=> \$copts{g_nodebug},
	"mode|m=s"			=> \$copts{g_mode},
	"configfile|c=s"	=> \$copts{configfile},
	"db-host=s"			=> \$copts{db_host},
	"db-name=s"			=> \$copts{db_name},
	"db-password=s"		=> \$copts{db_pass},
	"db-username=s"		=> \$copts{db_user},
	"dns-resolveip!"	=> \$copts{g_dns_resolveip},
	"dns-timeout=i"		=> \$copts{g_dns_timeout},
	"ip|i=s"			=> \$copts{s_ip},
	"port|p=i"			=> \$copts{s_port},
	"rcon!"				=> \$copts{g_rcon},
	"r"					=> \$copts{g_rcon},
	"stdin!"			=> \$copts{g_stdin},
	"s"					=> \$copts{g_stdin},
	"server-ip=s"		=> \$copts{g_server_ip},
	"server-port=i"		=> \$copts{g_server_port},
	"timestamp!"		=> \$copts{g_timestamp},
	"t"					=> \$copts{g_timestamp},
	"event-queue-size"  => \$copts{g_event_queue_size}
) or die($usage);


if ($configfile && -r $configfile) {
	$conf = '';
    $conf = ConfigReaderSimple->new($configfile);
    $conf->parse();
	&doConf($conf, %directives);
}

# these are set above, we then reload them to override values in the actual config
setOptionsConf(%copts);

if ($g_cpanelhack) {
	my $home_dir = $ENV{ HOME };
	my $base_module_dir = (-d "$home_dir/perl" ? "$home_dir/perl" : ( getpwuid($>) )[7] . '/perl/');
	unshift @INC, map { $base_module_dir . $_ } @INC;
}

eval {
  require Geo::IP::PurePerl;
};
import Geo::IP::PurePerl;

if ($opt_help) {
	print $usage;
	exit(0);
}

if ($opt_version) {
	&doConnect;
	my $result = &doQuery("
		SELECT
			value
		FROM
			hlstats_Options
		WHERE
			keyname='version'
	");

	if ($result->rows > 0) {
		$g_version = $result->fetchrow_array;
	}
	$result->finish;
	print "\nhlstats.pl (HLstatsX Community Edition) Version $g_version\n"
		. "Real-time player and clan rankings and statistics for Half-Life 2\n"
		. "Modified (C) 2008-20XX  Nicholas Hastings (nshastings@gmail.com)\n"
		. "Copyleft (L) 2007-2008  Malte Bayer\n"
		. "Modified (C) 2005-2007  Tobias Oetzel (Tobi@hlstatsx.com)\n"
		. "Original (C) 2001 by Simon Garner \n\n";
	
	print "Using ConfigReaderSimple module version $ConfigReaderSimple::VERSION\n";
	if ($g_rcon) {
		print "Using rcon module\n";
	}
	
	print "\nThis is free software; see the source for copying conditions.  There is NO\n"
		. "warranty; not even for MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.\n\n";
	exit(0);
}

# Connect to the database

&doConnect;
&readDatabaseConfig;
&buildEventInsertData;

if ($g_mode ne "Normal" && $g_mode ne "LAN" && $g_mode ne "NameTrack") {
	$g_mode = "Normal";
}

$g_debug -= $g_nodebug;
$g_debug = 0 if ($g_debug < 0);


# Init Timestamp
my ($sec,$min,$hour,$mday,$mon,$year) = localtime(time());
$ev_timestamp = sprintf("%04d-%02d-%02d %02d:%02d:%02d", $year+1900, $mon+1, $mday, $hour, $min, $sec);
$ev_unixtime  = time();
$ev_daemontime = $ev_unixtime;

# Startup

&printEvent("HLSTATSX", "HLstatsX:CE $g_version starting...", 1);

# Create the UDP & TCP socket

if ($g_stdin) {
	$g_rcon = 0;
	&printEvent("UDP", "UDP listen socket disabled, reading log data from STDIN.", 1);
	if (!$g_server_ip || !$g_server_port) {
		&printEvent("UDP", "ERROR: You must specify source of STDIN data using --server-ip and --server-port", 1);
		&printEvent("UDP", "Example: ./hlstats.pl --stdin --server-ip 12.34.56.78 --server-port 27015", 1);
		exit(255);
	} else {
		&printEvent("UDP", "All data from STDIN will be allocated to server '$g_server_ip:$g_server_port'.", 1);
		$s_peerhost = $g_server_ip;
		$s_peerport = $g_server_port;
		$s_addr = "$s_peerhost:$s_peerport";
	}
} else {
	if ($s_ip) { $ip = $s_ip . ":"; } else { $ip = "port "; }
	$s_socket = IO::Socket::INET->new(
		Proto=>"udp",
		LocalAddr=>"$s_ip",
		LocalPort=>"$s_port"
	) or die ("\nCan't setup UDP socket on $ip$s_port: $!\n");
	# Match net.core.rmem_max (25MB, 98-ktp-dataserver.conf); the ceiling grants nothing
	# by itself. 1MB buffered only a few thousand log lines, so any stall in this
	# single-threaded daemon (a slow MySQL write, a lock) dropped frags with no other symptom.
	my $want_rcvbuf = 26214400;
	$s_socket->sockopt(SO_RCVBUF, $want_rcvbuf);
	my $actual_rcvbuf = $s_socket->sockopt(SO_RCVBUF);
	$s_select = IO::Select->new($s_socket);

	&printEvent("UDP", "Opening UDP listen socket on $ip$s_port ... ok", 1);
	&printEvent("UDP", "Socket receive buffer: " . int($actual_rcvbuf / 1024) . "KB", 1);

	# Linux silently clamps the request to net.core.rmem_max and reports back double
	# what it granted. Asking for a buffer and not getting it is exactly the condition
	# that loses log lines under concurrent servers, and nothing else reports it.
	if (($actual_rcvbuf / 2) < $want_rcvbuf) {
		&printEvent("UDP",
			"WARNING: asked for " . int($want_rcvbuf / 1024) . "KB of receive buffer but " .
			"the kernel granted " . int($actual_rcvbuf / 2 / 1024) . "KB. Raise " .
			"net.core.rmem_max -- under load this drops log lines with no other symptom.", 1);
	}
}

if ($g_track_stats_trend > 0) {
	&printEvent("HLSTATSX", "Tracking Trend of the stats are enabled", 1);
}

if ($g_global_banning > 0) {
	&printEvent("HLSTATSX", "Global Banning on all servers is enabled", 1);
}

&printEvent("HLSTATSX", "Maximum Skill Change on all servers are ".$g_skill_maxchange." points", 1);
&printEvent("HLSTATSX", "Minimum Skill Change on all servers are ".$g_skill_minchange." points", 1);
&printEvent("HLSTATSX", "Minimum Players Kills on all servers are ".$g_player_minkills." kills", 1);

if ($g_log_chat > 0) {
	&printEvent("HLSTATSX", "Players chat logging is enabled", 1);
	if ($g_log_chat_admins > 0) {
		&printEvent("HLSTATSX", "Admins chat logging is enabled", 1);
	}
}

if ($g_global_chat == 1) {
	&printEvent("HLSTATSX", "Broadcasting public chat to all players is enabled", 1);
} elsif ($g_global_chat == 2) {
	&printEvent("HLSTATSX", "Broadcasting public chat to admins is enabled", 1);
} else {
	&printEvent("HLSTATSX", "Broadcasting public chat is disabled", 1);
}

&printEvent("HLSTATSX", "Event queue size is set to ".$g_event_queue_size, 1);


%g_servers = ();

# KTP: Match context tracking for KTP Match Handler integration
# Stores match_id per server address for tagging events
%g_ktpMatchContext = ();
# Receipt time of each server's last KTP_MATCH_END/KTP_HALF_END, and whether a
# server's context has had its one rebuild attempt since this process started.
%g_ktpLastBoundaryAt = ();
%g_ktpContextRebuildDone = ();
# Matches already reported as never aggregated, so each is reported once.
%g_ktpUnaggregatedReported = ();
$g_ktp_unaggregated_count = 0;
# Deferred one interval, so servers rebuild their contexts before the first scan.
$g_ktp_lastunaggregated = time();
# The last expired context per server, revived if its match is named again.
%g_ktpExpiredContext = ();
# The first scan after a start finds what the previous process already reported.
$g_ktpUnaggregatedSeeded = 0;

# KTP: Successful producer-time interval proofs are reusable. Damage is
# high-volume, so keep one bounded proof per exact server/match/half. Closed
# intervals prove their full range; open intervals prove only through DB NOW()
# and refresh on a later producer epoch. Failures are never cached.
%g_ktpProducerContextCache = ();
%g_ktpCaptureClockWarnings = ();
%g_ktpCaptureSequences = ();
%g_ktpAcceptedCaptureManifests = ();
%g_ktpPendingLife = ();
%g_ktpPendingDamage = ();

# KTP: actions seen in the log that resolve to no row in hlstats_Actions.
# {game/action} => count. Keyed so each distinct action warns once and then
# only tallies -- an objective-heavy map would otherwise flood the journal.
%g_ktpUnresolvedActions = ();

# KTP: write-path health, reported by the housekeeping loop. Retries that
# succeed are as interesting as failures: a rising retry count is the shape of
# a database connection dying under load, which otherwise looks like nothing.
$g_sql_error_count = 0;
$g_sql_retry_count = 0;
$g_ktp_lasthealth  = 0;
$g_ktp_last_health_line = "";

# KTP: the newest line seen per sequenced stream and server/match/half, for
# spotting a producer that restarted inside the half (its rows then collide
# with stored ones), and how often that happened per stream.
%g_ktpProducerSequenceHigh = ();
%g_ktpSequenceRestarts = (damage => 0, shot => 0, shot_miss => 0);

# KTP: In-memory accumulators for batching frag-related UPDATEs
# Flushed every 30s, on shutdown, and before match stats aggregation
%g_roles_accum = ();    # {game:code} => {kills => N, deaths => N}
%g_weapons_accum = ();  # {game:code} => {kills => N, headshots => N}
%g_maps_accum = ();     # {game:map}  => {kills => N, headshots => N}
%g_ktpScoreAccum = ();  # {match_id}{player_id}{half_num} => score total
$g_accum_lastflush = 0; # housekeeping-loop gate; see the flushAccumulators call site

# After the health counters are zeroed, so a failed read here is still counted.
&ktpCheckWrittenSchema();

&printEvent("HLSTATSX", "HLstatsX:CE is now running ($g_mode mode, debug level $g_debug)", 1);

$start_time    = time();
if ($g_stdin) {
  $g_timestamp       = 1;
  $start_parse_time  = time();
  $import_logs_count = 0;
  &printEvent("IMPORT", "Start importing logs. Every dot signs 500 parsed lines", 1, 1);
}

# Main data loop
$c = 0;

sub getLine
{
	if ($g_stdin) {
		return <STDIN>;
	} else {
		return 1;
	}
}


&execNonQuery("TRUNCATE TABLE hlstats_Livestats");
$timeout    = 0;
$s_output = "";
my ($proxy_s_peerhost, $proxy_s_peerport);
while ($loop = &getLine()) {

    my ($sec,$min,$hour,$mday,$mon,$year) = localtime(time());
    $ev_timestamp = sprintf("%04d-%02d-%02d %02d:%02d:%02d", $year+1900, $mon+1, $mday, $hour, $min, $sec);
	$ev_unixtime  = time();
	$ev_daemontime = $ev_unixtime; #time()

	if ($g_stdin) {
		$s_output = $loop;
		if (($import_logs_count > 0) && ($import_logs_count % 500 == 0)) {
			$parse_time = $ev_unixtime - $start_parse_time;
			if ($parse_time == 0) {
				$parse_time++;
			}
			print ". [".($parse_time)." sec (".sprintf("%.3f", (500 / $parse_time)).")]\n";
			$start_parse_time = $ev_unixtime;
		}
	} else {
		# UDP mode: drain-then-process architecture
		# Drain phase: read all available packets into queue
		@_pkt_queue = ();
		if ($s_select->can_read(2)) {  # 2 second timeout for first packet
			while (scalar(@_pkt_queue) < 500) {
				my ($pkt_data, $pkt_peer);
				$pkt_peer = recv($s_socket, $pkt_data, 4096, 0);
				last if (!defined($pkt_peer) || length($pkt_data) == 0);
				my ($pkt_port, $pkt_iaddr) = sockaddr_in($pkt_peer);
				push @_pkt_queue, [$pkt_data, inet_ntoa($pkt_iaddr), $pkt_port];
				last unless $s_select->can_read(0);  # non-blocking check for more
			}
			if (scalar(@_pkt_queue) >= 500) {
				&printEvent("UDP", "Drain cap reached: 500 packets in single cycle, possible burst", 1);
			}
			$timeout = 0;
		} else {
			$timeout++;
			if ($timeout % 60 == 0) {
				&printEvent("HLSTATSX", "No data since 120 seconds");
			}
		}
	}

	# Process phase: iterate drained packets (UDP) or single pass (STDIN)
	my $_pkt_count = $g_stdin ? 1 : scalar(@_pkt_queue);
	for (my $_pi = 0; $_pi < $_pkt_count; $_pi++) {
		# For UDP mode, set per-packet variables from drained queue
		if (!$g_stdin) {
			my $_pkt = $_pkt_queue[$_pi];
			$s_output = decode('utf8', $_pkt->[0]);
			$s_peerhost = $_pkt->[1];
			$s_peerport = $_pkt->[2];
			$s_addr = "$s_peerhost:$s_peerport";

			if (($s_output =~ /^.*PROXY Key=(.+?) (.*)PROXY.+/) && $proxy_key ne "") {
				$rproxy_key = $1;
				$s_addr = $2;

				if ($s_addr ne "") {
					($s_peerhost, $s_peerport) = split(/:/, $s_addr);
				}

				$proxy_s_peerhost = $_pkt->[1];
				$proxy_s_peerport = $_pkt->[2];
				&printEvent("PROXY", "Detected proxy call from $proxy_s_peerhost:$proxy_s_peerport") if ($g_debug > 2);

				if ($proxy_key eq $rproxy_key) {
					$s_output =~ s/PROXY.*PROXY //;
					if ($s_output =~ /^C;HEARTBEAT;/) {
						&printEvent("PROXY", "Heartbeat request from $proxy_s_peerhost:$proxy_s_peerport");
					} elsif ($s_output =~ /^C;RELOAD;/) {
						&printEvent("PROXY", "Reload request from $proxy_s_peerhost:$proxy_s_peerport");
					} elsif ($s_output =~ /^C;KILL;/) {
						&printEvent("PROXY", "Kill request from $proxy_s_peerhost:$proxy_s_peerport");
					} else {
						&printEvent("PROXY", $s_output);
					}
				} else {
					&printEvent("PROXY", "proxy_key mismatch, dropping package");
					&printEvent("PROXY", $s_output) if ($g_debug > 2);
					$s_output = "";
					next;
				}
			} else {
				# Reset the proxy stuff
				$rproxy_key = "";
				$proxy_s_peerhost = "";
				$proxy_s_peerport = "";
			}
		}

	if ($timeout == 0) {
		my ($address, $port);
		my @data = split ";", $s_output;
		$cmd = $data[0];
		if ($cmd eq "C" && ($s_peerhost eq "127.0.0.1" || (($proxy_key eq $rproxy_key) && $proxy_key ne ""))) {
			&printEvent("CONTROL", "Command received: ".$data[1], 1);
			if ($proxy_s_peerhost ne "" && $proxy_s_peerport ne "") {
				$address = $proxy_s_peerhost;
				$port = $proxy_s_peerport;
			} else {
				$address = $s_peerhost;
				$port = $s_peerport;
			}

			$s_addr = "$address:$port";

			my $dest = sockaddr_in($port, inet_aton($address));
			if ($data[1] eq "HEARTBEAT") {
				my $msg = "Heartbeat OK";
				$bytes = send($::s_socket, $msg, 0, $dest);
				&printEvent("CONTROL", "Send heartbeat status to frontend at '$address:$port'", 1);
			} else {
				my $msg = "OK, EXECUTING COMMAND: ".$data[1];
				$bytes = send($::s_socket, $msg, 0, $dest);
				&printEvent("CONTROL", "Sent $bytes bytes to frontend at '$address:$port'", 1);
			}

			if ($data[1] eq "RELOAD") {
				&printEvent("CONTROL", "Re-Reading Configuration by request from Frontend...", 1);
				&reloadConfiguration;
			} 

			if ($data[1] eq "KILL") {
				&printEvent("CONTROL", "SHUTTING DOWN SCRIPT", 1);
				&flushAll;
				die "Exit script by request";
			} 
			
			next;
		}  
		$s_output =~ s/[\r\n\0]//g;	# remove naughty characters
		$s_output =~ s/\[No.C-D\]//g;	# remove [No C-D] tag
		$s_output =~ s/\[OLD.C-D\]//g;	# remove [OLD C-D] tag
		$s_output =~ s/\[NOCL\]//g;	# remove [NOCL] tag

		# Get the server info, if we know the server, otherwise ignore the data
		if (!defined($g_servers{$s_addr})) {
			if (($g_onlyconfig_servers == 1) && (!defined($g_config_servers{$s_addr}))) {
				# HELLRAISER disabled this for testing
				&printEvent(997, "NOT ALLOWED SERVER: " . $s_output);
				next;
			} elsif (!defined($g_config_servers{$s_addr})) { # create std cfg.
				my %std_cfg;
				$std_cfg{"MinPlayers"}						= 6;
				$std_cfg{"HLStatsURL"}						= "";
				$std_cfg{"DisplayResultsInBrowser"}			= 0;
				$std_cfg{"BroadCastEvents"}					= 0;
				$std_cfg{"BroadCastPlayerActions"}			= 0;
				$std_cfg{"BroadCastEventsCommand"}			= "say";
				$std_cfg{"BroadCastEventsCommandAnnounce"}	= "say";
				$std_cfg{"PlayerEvents"}					= 1;
				$std_cfg{"PlayerEventsCommand"}				= "say";
				$std_cfg{"PlayerEventsCommandOSD"}			= "";
				$std_cfg{"PlayerEventsCommandHint"}			= "";
				$std_cfg{"PlayerEventsAdminCommand"}		= "";
				$std_cfg{"ShowStats"}						= 1;
				$std_cfg{"TKPenalty"}						= 50;
				$std_cfg{"SuicidePenalty"}					= 5;
				$std_cfg{"AutoTeamBalance"}					= 0;
				$std_cfg{"AutobanRetry"}					= 0;
				$std_cfg{"TrackServerLoad"}					= 0;
				$std_cfg{"MinimumPlayersRank"}				= 0;
				$std_cfg{"EnablePublicCommands"}			= 1;
				$std_cfg{"Admins"}							= "";
				$std_cfg{"SwitchAdmins"}					= 0;
				$std_cfg{"IgnoreBots"}						= 1;
				$std_cfg{"SkillMode"}						= 0;
				$std_cfg{"GameType"}						= 0;
				$std_cfg{"Mod"}								= "";
				$std_cfg{"BonusRoundIgnore"}				= 0;
				$std_cfg{"BonusRoundTime"}					= 20;
				$std_cfg{"UpdateHostname"}					= 0;
				# Unknown servers inherit the same no-chat-announcement policy.
				$std_cfg{"ConnectAnnounce"}					= 0;
				$std_cfg{"DefaultDisplayEvents"}			= 1;
				%{$g_config_servers{$s_addr}}				= %std_cfg;
				&printEvent("CFG", "Created default config for unknown server [$s_addr]");
				&printEvent("DETECT", "New server with game: " . &getServerMod($s_peerhost, $s_peerport));
			}
			
			if ($g_config_servers{$s_addr}) {
				my $tempsrv = &getServer($s_peerhost, $s_peerport);
				next if ($tempsrv == 0);
				$g_servers{$s_addr} = $tempsrv;
				my %s_cfg = %{$g_config_servers{$s_addr}};
				$g_servers{$s_addr}->set("minplayers", $s_cfg{"MinPlayers"});
				$g_servers{$s_addr}->set("hlstats_url", $s_cfg{"HLStatsURL"});
				if ($s_cfg{"DisplayResultsInBrowser"} > 0) {
					$g_servers{$s_addr}->set("use_browser",  1);
					&printEvent("SERVER", "Query results will displayed in valve browser", 1); 
				} else { 
					$g_servers{$s_addr}->set("use_browser",  0);
					&printEvent("SERVER", "Query results will not displayed in valve browser", 1); 
				}
				if ($s_cfg{"ShowStats"} == 1) {
					$g_servers{$s_addr}->set("show_stats",  1);
					&printEvent("SERVER", "Showing stats is enabled", 1); 
				} else {
					$g_servers{$s_addr}->set("show_stats",  0);
					&printEvent("SERVER", "Showing stats is disabled", 1); 
				}
				if ($s_cfg{"BroadCastEvents"} == 1) {  
					$g_servers{$s_addr}->set("broadcasting_events",  1);
					$g_servers{$s_addr}->set("broadcasting_player_actions",  $s_cfg{"BroadCastPlayerActions"});
					$g_servers{$s_addr}->set("broadcasting_command", $s_cfg{"BroadCastEventsCommand"});
					if ($s_cfg{"BroadCastEventsCommandAnnounce"} eq "ma_hlx_csay") {
						$s_cfg{"BroadCastEventsCommandAnnounce"} = $s_cfg{"BroadCastEventsCommandAnnounce"}." #all";
					}
					$g_servers{$s_addr}->set("broadcasting_command_announce", $s_cfg{"BroadCastEventsCommandAnnounce"});

					&printEvent("SERVER", "Broadcasting Live-Events with \"".$s_cfg{"BroadCastEventsCommand"}."\" is enabled", 1); 
					if ($s_cfg{"BroadCastEventsCommandAnnounce"} ne "") {
						&printEvent("SERVER", "Broadcasting Announcements with \"".$s_cfg{"BroadCastEventsCommandAnnounce"}."\" is enabled", 1); 
					}  
				} else {
					$g_servers{$s_addr}->set("broadcasting_events",               0);
					&printEvent("SERVER", "Broadcasting Live-Events is disabled", 1); 
				}
				if ($s_cfg{"PlayerEvents"} == 1) {
					$g_servers{$s_addr}->set("player_events",  1);
					$g_servers{$s_addr}->set("player_command", $s_cfg{"PlayerEventsCommand"});
					$g_servers{$s_addr}->set("player_command_osd", $s_cfg{"PlayerEventsCommandOSD"});
					$g_servers{$s_addr}->set("player_command_hint", $s_cfg{"PlayerEventsCommandHint"});
					$g_servers{$s_addr}->set("player_admin_command", $s_cfg{"PlayerEventsAdminCommand"});
					&printEvent("SERVER", "Player Event-Handler with \"".$s_cfg{"PlayerEventsCommand"}."\" is enabled", 1); 
					if ($s_cfg{"PlayerEventsCommandOSD"} ne "") {
						&printEvent("SERVER", "Displaying amx style menu with \"".$s_cfg{"PlayerEventsCommandOSD"}."\" is enabled", 1); 
					}
				} else {
					$g_servers{$s_addr}->set("player_events",                 0);
					&printEvent("SERVER", "Player Event-Handler is disabled", 1); 
				}
				if ($s_cfg{"DefaultDisplayEvents"} > 0) {
					$g_servers{$s_addr}->set("default_display_events", "1");
					&printEvent("SERVER", "New Players defaulting to show event messages", 1);
				} else {
					$g_servers{$s_addr}->set("default_display_events", "0");
					&printEvent("SERVER", "New Players defaulting to NOT show event messages", 1);
				}
				if ($s_cfg{"TrackServerLoad"} > 0) {
					$g_servers{$s_addr}->set("track_server_load", "1");
					&printEvent("SERVER", "Tracking server load is enabled", 1);
				} else {
					$g_servers{$s_addr}->set("track_server_load", "0");
					&printEvent("SERVER", "Tracking server load is disabled", 1);
				}

				if ($s_cfg{"TKPenalty"} > 0) {
					$g_servers{$s_addr}->set("tk_penalty", $s_cfg{"TKPenalty"});
					&printEvent("SERVER", "Penalty team kills with ".$s_cfg{"TKPenalty"}." points", 1);
				}  
				if ($s_cfg{"SuicidePenalty"} > 0) {
					$g_servers{$s_addr}->set("suicide_penalty", $s_cfg{"SuicidePenalty"});
					&printEvent("SERVER", "Penalty suicides with ".$s_cfg{"SuicidePenalty"}." points", 1);
				}  
				if ($s_cfg{"BonusRoundTime"} > 0) {
					$g_servers{$s_addr}->set("bonusroundtime", $s_cfg{"BonusRoundTime"});
					&printEvent("SERVER", "Bonus Round time set to: ".$s_cfg{"BonusRoundTime"}, 1);
				} 
				if ($s_cfg{"BonusRoundIgnore"} > 0) {
					$g_servers{$s_addr}->set("bonusroundignore", $s_cfg{"BonusRoundIgnore"});
					&printEvent("SERVER", "Bonus Round is being ignored. Length: (".$s_cfg{"BonusRoundTime"}.")", 1);
				}
				if ($s_cfg{"AutoTeamBalance"} > 0) {
					$g_servers{$s_addr}->set("ba_enabled", "1");
					&printEvent("TEAMS", "Auto-Team-Balancing is enabled", 1);
				} else {
					$g_servers{$s_addr}->set("ba_enabled", "0");
					&printEvent("TEAMS", "Auto-Team-Balancing is disabled", 1);
				}
				if ($s_cfg{"AutoBanRetry"} > 0) {
					$g_servers{$s_addr}->set("auto_ban", "1");
					&printEvent("TEAMS", "Auto-Retry-Banning is enabled", 1);
				} else {
					$g_servers{$s_addr}->set("auto_ban", "0");
					&printEvent("TEAMS", "Auto-Retry-Banning is disabled", 1);
				}
				
				if ($s_cfg{"MinimumPlayersRank"} > 0) {
					$g_servers{$s_addr}->set("min_players_rank", $s_cfg{"MinimumPlayersRank"});
					&printEvent("SERVER", "Requires minimum players rank is enabled [MinPos:".$s_cfg{"MinimumPlayersRank"}."]", 1);
				} else {
					$g_servers{$s_addr}->set("min_players_rank", "0");
					&printEvent("SERVER", "Requires minimum players rank is disabled", 1);
				}
				
				if ($s_cfg{"EnablePublicCommands"} > 0) {
					$g_servers{$s_addr}->set("public_commands", $s_cfg{"EnablePublicCommands"});
					&printEvent("SERVER", "Public chat commands are enabled", 1);
				} else {
					$g_servers{$s_addr}->set("public_commands", "0");
					&printEvent("SERVER", "Public chat commands are disabled", 1);
				}

				if ($s_cfg{"Admins"} ne "") {
					@{$g_servers{$s_addr}->{admins}} = split(/,/, $s_cfg{"Admins"});
					foreach(@{$g_servers{$s_addr}->{admins}})
					{
						$_ =~ s/^STEAM_[0-9]+?\://i;
					}
					&printEvent("SERVER", "Admins: ".$s_cfg{"Admins"}, 1);
				}

				if ($s_cfg{"SwitchAdmins"} > 0) {
					$g_servers{$s_addr}->set("switch_admins", "1");
					&printEvent("TEAMS", "Switching Admins on Auto-Team-Balance is enabled", 1);
				} else {
					$g_servers{$s_addr}->set("switch_admins", "0");
					&printEvent("TEAMS", "Switching Admins on Auto-Team-Balance is disabled", 1);
				}
				
				if ($s_cfg{"IgnoreBots"} > 0) {
					$g_servers{$s_addr}->set("ignore_bots", "1");
					&printEvent("SERVER", "Ignoring bots is enabled", 1);
				} else {
					$g_servers{$s_addr}->set("ignore_bots", "0");
					&printEvent("SERVER", "Ignoring bots is disabled", 1);
				}
				$g_servers{$s_addr}->set("skill_mode", $s_cfg{"SkillMode"});
				&printEvent("SERVER", "Using skill mode ".$s_cfg{"SkillMode"}, 1);
				
				if ($s_cfg{"GameType"} == 1) {
					$g_servers{$s_addr}->set("game_type", $s_cfg{"GameType"});
					&printEvent("SERVER", "Game type: Counter-Strike: Source - Deathmatch", 1);
				} else {
					$g_servers{$s_addr}->set("game_type", "0");
					&printEvent("SERVER", "Game type: Normal", 1);
				}

				$g_servers{$s_addr}->set("mod", $s_cfg{"Mod"});
				
				if ($s_cfg{"Mod"} ne "") {
					&printEvent("SERVER", "Using plugin ".$s_cfg{"Mod"}." for internal functions!", 1);
				}
				if ($s_cfg{"ConnectAnnounce"} == 1) {
					$g_servers{$s_addr}->set("connect_announce", $s_cfg{"ConnectAnnounce"});
					&printEvent("SERVER", "Connect Announce is enabled", 1);
				} else {
					$g_servers{$s_addr}->set("connect_announce", "0");
					&printEvent("SERVER", "Connect Announce is disabled", 1);
				}
				if ($s_cfg{"UpdateHostname"} == 1) {
					$g_servers{$s_addr}->set("update_hostname", $s_cfg{"UpdateHostname"});
					&printEvent("SERVER", "Auto-updating hostname is enabled", 1);
				} else {
					$g_servers{$s_addr}->set("update_hostname", "0");
					&printEvent("SERVER", "Auto-updating hostname is disabled", 1);
				}
				$g_servers{$s_addr}->get_game_mod_opts();
			}
		}

		if (!$g_servers{$s_addr}->{"srv_players"})
		{
			$g_servers{$s_addr}->{"srv_players"} = ();
			%g_players=();
		}
		else
		{	
			%g_players=%{$g_servers{$s_addr}->{"srv_players"}};
		}
		
		# Get the datestamp (or complain)
		#if ($s_output =~ s/^.*L (\d\d)\/(\d\d)\/(\d{4}) - (\d\d):(\d\d):(\d\d):\s*//)
		
		#$is_streamed = 0;
		#$test_for_date = 0;
		#$is_streamed = ($s_output !~ m/^L\s*/);

		#if ( !$is_streamed ) {
		# $test_for_date = ($s_output =~ s/^L (\d\d)\/(\d\d)\/(\d{4}) - (\d\d):(\d\d):(\d\d):\s*//);
		#} else {
		# $test_for_date = ($s_output =~ s/^\S*L (\d\d)\/(\d\d)\/(\d{4}) - (\d\d):(\d\d):(\d\d):\s*//);
		#}
		
		#if ($test_for_date)
		
		# EXPLOIT FIX
		
		if ($s_output =~ s/^(?:.*?)?L (\d\d)\/(\d\d)\/(\d{4}) - (\d\d):(\d\d):(\d\d):\s*//) {
			$ev_month = $1;
			$ev_day   = $2;
			$ev_year  = $3;
			$ev_hour  = $4;
			$ev_min   = $5;
			$ev_sec   = $6;
			$ev_time  = "$ev_hour:$ev_min:$ev_sec";
			$ev_remotetime  = timelocal($ev_sec,$ev_min,$ev_hour,$ev_day,$ev_month-1,$ev_year);
			
			if ($g_timestamp) {
				$ev_timestamp = "$ev_year-$ev_month-$ev_day $ev_time";
				$ev_unixtime  = $ev_remotetime;
				if ($g_stdin)
				{
					$ev_daemontime = $ev_unixtime;
				}
			}
		} else {
			&printEvent(998, "MALFORMED DATA: " . $s_output);
			next;
		}
		
		# Resent markers (gap repair): admit only while the gap is open.
		if ($s_output =~ /\(resent "1"\)/) {
			if (ktpResentLineIsRedundant($s_output)) {
				$g_ktpResendRedundant++;
				next;
			}
			$s_output =~ s/ ?\(resent "1"\)//;
		}

		# KTP DEBUG: Trace all lines containing KTP_MATCH
		if ($s_output =~ /KTP_MATCH/) {
			&printEvent("KTP_DEBUG", "RAW LINE RECEIVED: '$s_output'", 1);
		}

		if ($g_debug >= 4) {
			print $s_addr.": \"".$s_output."\"\n";
		}
		
		if (($g_stdin == 0) && ($g_servers{$s_addr}->{last_event} > 0) && ( ($ev_unixtime - $g_servers{$s_addr}->{last_event}) > 299) ) {
			$g_servers{$s_addr}->set("map", "");
			$g_servers{$s_addr}->get_map();
		}
		
		$g_servers{$s_addr}->set("last_event", $ev_unixtime);

		ktpTouchMatchContext($s_output, time());

		# Now we parse the events.
		
		my $ev_type   = 0;
		my $ev_status = "";
		my $ev_team   = "";
		my $ev_player = 0;
		my $ev_verb   = "";
		my $ev_obj_a  = "";
		my $ev_obj_b  = "";
		my $ev_obj_c  = "";
		my $ev_properties = "";
		my %ev_properties = ();
		my %ev_player = ();
	
		# pvkii parrot log lines also fit the death line parsing
		if ($g_servers{$s_addr}->{play_game} == PVKII()
			&& $s_output =~ /^
				"(.+?(?:<[^>]*>){3})"		# player string
				\s[a-z]{6}\s				# 'killed'
				"npc_parrot<.+?>"			# parrot string
				\s[a-z]{5}\s[a-z]{2}\s		# 'owned by'
				"(.+?(?:<[^>]*>){3})"		# owner string
				\s[a-z]{4}\s				# 'with'
				"([^"]*)"				#weapon
				(.*)					#properties
				/x)
		{
			$ev_player = $1; # player
			$ev_obj_b  = $2; # victim
			$ev_obj_c  = $3; # weapon
			$ev_properties = $4;
			%ev_properties_hash = &getProperties($ev_properties);
			
			my $playerinfo = &getPlayerInfo($ev_player, 1);
			my $victiminfo = &getPlayerInfo($ev_obj_b, 1);
			$ev_type = 10;

			if ($playerinfo) {
				if ($victiminfo) {
					$ev_status = &doEvent_PlayerPlayerAction(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$victiminfo->{"userid"},
						$victiminfo->{"uniqueid"},
						"killed_parrot",
						undef,
						undef,
						undef,
						undef,
						undef,
						undef,
						&getProperties($ev_properties)
					);
				}

				$ev_type = 11;
				
				$ev_status = &doEvent_PlayerAction(
					$playerinfo->{"userid"},
					$playerinfo->{"uniqueid"},
					"killed_parrot",
					undef,
					undef,
					undef,
					&getProperties($ev_properties)
				);
			}
		} elsif ($s_output =~ /^
				(?:\(DEATH\))?		# l4d prefix, such as (DEATH) or (INCAP)
				"(.+?(?:<.+?>)*?
				(?:<setpos_exact\s(-?\d+?\.\d\d)\s(-?\d+?\.\d\d)\s(-?\d+?\.\d\d);[^"]*)?
				)"						# player string with or without l4d-style location coords
				(?:\s\[(-?\d+)\s(-?\d+)\s(-?\d+)\])?
				\skilled\s			# verb (ex. attacked, killed, triggered)
				"(.+?(?:<.+?>)*?
				(?:<setpos_exact\s(-?\d+?\.\d\d)\s(-?\d+?\.\d\d)\s(-?\d+?\.\d\d);[^"]*)?
				)"						# player string as above or action name
				(?:\s\[(-?\d+)\s(-?\d+)\s(-?\d+)\])?
				\swith\s				# (ex. with, against)
				"([^"]*)"
				(.*)					#properties
				/x)
		{

			# Prototype: "player" verb "obj_a" ?... "obj_b"[properties]
			# Matches:
			#  8. Kills
			
			$ev_player = $1;
			$ev_Xcoord = $2; # attacker/player coords (L4D)
			$ev_Ycoord = $3;
			$ev_Zcoord = $4;
			if( !defined($ev_Xcoord) ) {
				# if we didn't get L4D style, overwrite with CSGO style (which we may still not have)
				$ev_Xcoord = $5;
				$ev_Ycoord = $6;
				$ev_Zcoord = $7;
			}
			$ev_obj_a  = $8; # victim
			$ev_XcoordKV = $9; # kill victim coords (L4D)
			$ev_YcoordKV = $10;
			$ev_ZcoordKV = $11;
			if( !defined($ev_XcoordKV) ) {
				$ev_XcoordKV = $12; # kill victim coords (CSGO)
				$ev_YcoordKV = $13;
				$ev_ZcoordKV = $14;
			}
			$ev_obj_b  = $15; # weapon
			$ev_properties = $16;
			%ev_properties_hash = &getProperties($ev_properties);
			
			my $killerinfo = &getPlayerInfo($ev_player, 1);
			my $victiminfo = &getPlayerInfo($ev_obj_a, 1);
			$ev_type = 8;
			
			$headshot = 0;
			if ($ev_properties =~ m/headshot/) {
				$headshot = 1;
			}
			
			if ($killerinfo && $victiminfo) {
				my $killerId       = $killerinfo->{"userid"};
				my $killerUniqueId = $killerinfo->{"uniqueid"};
				my $killer         = lookupPlayer($s_addr, $killerId, $killerUniqueId);
				
				# octo
				if($killer->{role} eq "scout") {
					$ev_status = &doEvent_PlayerAction(
						$killerinfo->{"userid"},
						$killerinfo->{"uniqueid"},
						"kill_as_scout",
						"kill_as_scout"
					);
				}
				if($killer->{role} eq "spy") {
					$ev_status = &doEvent_PlayerAction(
						$killerinfo->{"userid"},
						$killerinfo->{"uniqueid"},
						"kill_as_spy",
						"kill_as_spy"
					);
				}

				my $victimId       = $victiminfo->{"userid"};
				my $victimUniqueId = $victiminfo->{"uniqueid"};
				my $victim         = lookupPlayer($s_addr, $victimId, $victimUniqueId);

				my ($ktp_rebuilt, $ktp_conflict) = ($killer && $victim)
					? ktpConsumeRecoveredFrag($g_servers{$s_addr}->{'id'}, $killer->{playerid},
						$victim->{playerid}, $ev_remotetime)
					: (undef, undef);
				ktpNoteDeath($g_servers{$s_addr}->{'id'}, $victim->{playerid}, $ev_remotetime)
					if ($victim && !$ktp_rebuilt && !$ktp_conflict);
				if ($ktp_conflict) {
					$ev_status = "Kill line skipped, its death was rebuilt from a marker naming another killer: ".$killerUniqueId." -> ".$victimUniqueId." with ".$ev_obj_b;
					&printEvent("KTP_FRAG_RECOVERY_CONFLICT", "frag_context: kill line names killer=".$killer->{playerid}." for victim=".$victim->{playerid}." whose death at event_epoch=".$ktp_conflict->{epoch}." was rebuilt from a marker naming killer=".$ktp_conflict->{killer}."; kept the rebuilt kill, the line is not stored", 1, 1);
				} elsif ($ktp_rebuilt) {
					$ev_status = "Kill already stored from its frag_context marker: ".$killerUniqueId." -> ".$victimUniqueId." with ".$ev_obj_b;
					&printEvent("KTP_FRAG_RECOVERED", "frag_context: late kill line not counted again, its kill was rebuilt from the marker: killer=".$killer->{playerid}." victim=".$victim->{playerid}." weapon=$ev_obj_b event_epoch=".$ktp_rebuilt->{epoch}, 1, 1);
				} else {
					$ev_status = &doEvent_Frag(
						$killerinfo->{"userid"},
						$killerinfo->{"uniqueid"},
						$victiminfo->{"userid"},
						$victiminfo->{"uniqueid"},
						$ev_obj_b,
						$headshot,
						$ev_Xcoord,
						$ev_Ycoord,
						$ev_Zcoord,
						$ev_XcoordKV,
						$ev_YcoordKV,
						$ev_ZcoordKV,
						%ev_properties_hash
					);
				}
			} 
		} elsif ($g_servers{$s_addr}->{play_game} == L4D() && $s_output =~ /^
				\(INCAP\)		# l4d prefix, such as (DEATH) or (INCAP)
				"(.+?(?:<.+?>)*?
				<setpos_exact\s(-?\d+?\.\d\d)\s(-?\d+?\.\d\d)\s(-?\d+?\.\d\d);[^"]*
				)"						# player string with or without l4d-style location coords
				\swas\sincapped\sby\s			# verb (ex. attacked, killed, triggered)
				"(.+?(?:<.+?>)*?
				<setpos_exact\s(-?\d+?\.\d\d)\s(-?\d+?\.\d\d)\s(-?\d+?\.\d\d);[^"]*
				)"						# player string as above or action name
				\swith\s				# (ex. with, against)
				"([^"]*)"					# weapon name
				(.*)					#properties
				/x)
		{
			#  800. L4D Incapacitation
			
			$ev_player = $1;
			$ev_l4dXcoord = $2; # attacker/player coords (L4D)
			$ev_l4dYcoord = $3;
			$ev_l4dZcoord = $4;
			$ev_obj_a  = $5; # victim
			$ev_l4dXcoordKV = $6; # kill victim coords (L4D)
			$ev_l4dYcoordKV = $7;
			$ev_l4dZcoordKV = $8;
			$ev_obj_b  = $9; # weapon
			$ev_properties = $10;
			%ev_properties_hash = &getProperties($ev_properties);
			
			# reverse killer/victim (x was incapped by y = y killed x)
			my $killerinfo = &getPlayerInfo($ev_obj_a, 1);
			my $victiminfo = &getPlayerInfo($ev_player, 1);
			
			if ($victiminfo->{team} eq "Infected") {
				$victiminfo = undef;
			}
			$ev_type = 800;
							
			$headshot = 0;
			if ($ev_properties =~ m/headshot/) {
				$headshot = 1;
			}
			if ($killerinfo && $victiminfo) {
				my $killerId       = $killerinfo->{"userid"};
				my $killerUniqueId = $killerinfo->{"uniqueid"};
				my $killer         = lookupPlayer($s_addr, $killerId, $killerUniqueId);

				my $victimId       = $victiminfo->{"userid"};
				my $victimUniqueId = $victiminfo->{"uniqueid"};
				my $victim         = lookupPlayer($s_addr, $victimId, $victimUniqueId);

				$ev_status = &doEvent_Frag(
					$killerinfo->{"userid"},
					$killerinfo->{"uniqueid"},
					$victiminfo->{"userid"},
					$victiminfo->{"uniqueid"},
					$ev_obj_b,
					$headshot,
					$ev_l4dXcoord,
					$ev_l4dYcoord,
					$ev_l4dZcoord,
					$ev_l4dXcoordKV,
					$ev_l4dYcoordKV,
					$ev_l4dZcoordKV,
					&getProperties($ev_properties)
				);
			}
		} elsif ($g_servers{$s_addr}->{play_game} == L4D() && $s_output =~ /^\(TONGUE\)\sTongue\sgrab\sstarting\.\s+Smoker:"(.+?(?:<.+?>)*?(?:|<setpos_exact ((?:|-)\d+?\.\d\d) ((?:|-)\d+?\.\d\d) ((?:|-)\d+?\.\d\d);.*?))"\.\s+Victim:"(.+?(?:<.+?>)*?(?:|<setpos_exact ((?:|-)\d+?\.\d\d) ((?:|-)\d+?\.\d\d) ((?:|-)\d+?\.\d\d);.*?))".*/) {
			# Prototype: (TONGUE) Tongue grab starting.  Smoker:"player". Victim:"victim".
			# Matches:
			# 11. Player Action
			
			$ev_player = $1;
			$ev_l4dXcoord = $2;
			$ev_l4dYcoord = $3;
			$ev_l4dZcoord = $4;
			$ev_victim = $5;
			$ev_l4dXcoordV = $6;
			$ev_l4dYcoordV = $7;
			$ev_l4dZcoordV = $8;
			
			$playerinfo = &getPlayerInfo($ev_player, 1);
			$victiminfo = &getPlayerInfo($ev_victim, 1);

			$ev_type = 11;
				
			if ($playerinfo) {
				$ev_status = &doEvent_PlayerAction(
					$playerinfo->{"userid"},
					$playerinfo->{"uniqueid"},
					"tongue_grab"
				);
			}
			if ($playerinfo && $victiminfo) {
					$ev_status = &doEvent_PlayerPlayerAction(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$victiminfo->{"userid"},
						$victiminfo->{"uniqueid"},
						"tongue_grab",
						$ev_l4dXcoord,
						$ev_l4dYcoord,
						$ev_l4dZcoord,
						$ev_l4dXcoordV,
						$ev_l4dYcoordV,
						$ev_l4dZcoordV
					);
			}
		} elsif ($s_output =~ /^
				"(.+?(?:<.+?>)*?
				)"						# player string
				\s(triggered(?:\sa)?)\s			# verb (ex. attacked, killed, triggered)
				"(.+?(?:<.+?>)*?
				)"						# player string as above or action name
				\s[a-zA-Z]+\s				# (ex. with, against)
				"(.+?(?:<.+?>)*?
				)"						# player string as above or weapon name
				(?:\s[a-zA-Z]+\s"(.+?)")?	# weapon name on plyrplyr actions
				(.*)					#properties
				/x)
		{			
		
			# 10. Player-Player Actions
			
			# no l4d/2 actions are logged with the locations (in fact, very few are logged period) so the l4d/2 location parsing can be skipped
			
			$ev_player = $1;
			$ev_verb   = $2; # triggered or triggered a
			$ev_obj_a  = $3; # action
			$ev_obj_b  = $4; # victim
			$ev_obj_c  = $5; # weapon (optional)
			$ev_properties = $6;
			%ev_properties_hash = &getProperties($ev_properties);
			

			if ($ev_verb eq "triggered") {  # it's either 'triggered' or 'triggered a'
				if ($ev_obj_a =~ /^(assist|frag_context|damage)$/) {
					my %sequence_type = (assist => "assist", frag_context => "frag", damage => "damage");
					ktpObserveCaptureMarker($sequence_type{$ev_obj_a}, \%ev_properties_hash);
				}
				# KTP capture markers can sit in the AMXX/log buffers across a
				# reconnect. Resolve their stable player ids without getPlayerInfo(),
				# whose supposedly read-only mode can disconnect a newer userid.
				my ($ktp_actor_identity, $ktp_victim_identity,
					$ktp_actor_player_id, $ktp_victim_player_id);
				if ($ev_obj_a =~ /^(?:assist|frag_context|damage|headshot_kill)$/) {
					$ktp_actor_identity = &ktpParsePlayerIdentity($ev_player);
					$ktp_victim_identity = &ktpParsePlayerIdentity($ev_obj_b);
					$ktp_actor_player_id = &ktpResolvePlayerIdentity($ktp_actor_identity);
					$ktp_victim_player_id = &ktpResolvePlayerIdentity($ktp_victim_identity);
				}
				if ($ev_obj_a =~ /^(assist|frag_context|damage)$/ &&
					(!$ktp_actor_player_id || !$ktp_victim_player_id)) {
					my %sequence_type = (assist => "assist", frag_context => "frag", damage => "damage");
					if ($ev_obj_a eq "damage" && $ktp_actor_identity && $ktp_victim_identity) {
						ktpQueuePendingDamage($ktp_actor_identity, $ktp_victim_identity,
							$ev_obj_c || "", \%ev_properties_hash);
					} else {
						ktpRejectCaptureMarker($sequence_type{$ev_obj_a}, \%ev_properties_hash, 0,
							"identity unresolved: actor or victim");
					}
				}

				# Keep the existing generic assist action/rating-neutral path below,
				# and independently persist a canonical analytics row. Pure identity
				# parsing prevents a buffered marker from mutating reconnect state.
				if ($ev_obj_a eq "assist" &&
					defined($ev_properties_hash{"matchid"}) &&
					$ev_properties_hash{"matchid"} ne "-") {
					if ($ktp_actor_player_id && $ktp_victim_player_id) {
						my $ktp_assist_status = &doEvent_KTPAssist(
							$ktp_actor_player_id, $ktp_victim_player_id,
							$ev_properties_hash{"matchid"},
							$ev_properties_hash{"half"},
							$ev_properties_hash{"event_epoch"},
							$ev_properties_hash{"game_time"},
							$ev_properties_hash{"assister_position"},
							$ev_properties_hash{"victim_position"},
							$ev_properties_hash{"sequence"},
							$ev_properties_hash{"causal_parent_life"},
							$ev_properties_hash{"causal_parent_frag"});
						ktpRejectCaptureMarker("assist", \%ev_properties_hash, 0,
							$ktp_assist_status)
							if ($ktp_assist_status =~ /(?:dropped|failed)/i);
					}
				}

				if ($ev_obj_a eq "headshot_kill") {
					# KTP: Headshot kill marker from stats_logging.sma
					# Fired immediately after the engine's kill log line for headshot kills.
					# We flush the frag queue then UPDATE the most recent matching frag to headshot=1.
					# ev_obj_b = victim player string, ev_obj_c = weapon
					$ev_type = 900;  # KTP headshot marker

					if ($ktp_actor_player_id && $ktp_victim_player_id) {
							# Flush pending frags so the kill is in the DB
							flushEventTable("Frags");

							# Time-bounded like frag_context below (dropped UDP lines).
							# Must NOT set frag_context_recorded -- that flag means the
							# context columns are real, and this marker collects none.
							# headshot is the claim guard. The insert-time parser at :2650 also
							# writes it, on a substring match over the raw property tail; DoD kill
							# lines carry no such property, so it never fires here. If a future
							# build appends frag properties to the kill line, this guard mis-targets.
							# FIFO, not newest-first: the emitting build buffers this marker for seconds
							# while kill lines arrive immediately, so "newest unclaimed" is routinely a
							# later kill. Still approximate -- no producer clock reaches this branch.
							my $hs_weapon = $ev_obj_c || "";
							my $hs_rv = &execNonQuery("
								UPDATE hlstats_Events_Frags
								SET headshot = 1
								WHERE serverId = ".$g_servers{$s_addr}->{'id'}."
								AND killerId = ".int($ktp_actor_player_id)."
								AND victimId = ".int($ktp_victim_player_id)."
								
								AND weapon = '".quoteSQL($hs_weapon)."'
								AND headshot = 0
								AND frag_context_recorded = 0
								AND eventTime >= FROM_UNIXTIME(".($ev_unixtime - 10).")
								ORDER BY id ASC
								LIMIT 1
							");
							if (defined($hs_rv) && $hs_rv == 0) {
								&printEvent("KTP_NO_ROW_MATCHED", "headshot_kill: no uncontextualized frag within 10s for killer=".$ktp_actor_player_id." victim=".$ktp_victim_player_id." weapon=$hs_weapon", 1, 1);
							}
							$ev_status = "Headshot marked for ".$ktp_actor_identity->{"uniqueid"}." -> ".$ktp_victim_identity->{"uniqueid"}." with $hs_weapon";
					}
				} elsif ($ev_obj_a eq "frag_context") {
					# KTP: Frag context marker from ktp_stats_capture.inc, fired on
					# EVERY kill. It supersedes headshot_kill in the plugin SOURCE only --
					# instances still on the older stats_logging build emit headshot_kill
					# and never this, so the branch above is live, not dead code.
					# Same technique: flush the frag queue, then UPDATE the most
					# recent matching row. ev_obj_b = victim player string,
					# ev_obj_c = weapon, properties carry headshot/prone/scope/ammo.
					$ev_type = 901;  # KTP frag-context marker

					if ($ktp_actor_player_id && $ktp_victim_player_id) {
						$ev_status = ktpApplyFragContextMarker($ktp_actor_identity,
							$ktp_victim_identity, $ktp_actor_player_id, $ktp_victim_player_id,
							$ev_obj_c || "", { %ev_properties_hash }, "first");
					}
				} elsif ($ev_obj_a eq "damage") {
					# KTP: Per-hit damage ledger marker from ktp_stats_capture.inc,
					# fired on every client_damage hit -- enemy, team, and self
					# alike. Unlike headshot_kill/frag_context, this is not an
					# UPDATE onto an existing row (there is no independent "damage"
					# row from the stock daemon to update) -- it INSERTs directly
					# into ktp_damage_events, a standalone table, not one of the
					# generic recordEvent-batched hlstats_Events_* tables.
					# ev_obj_b = victim player string, ev_obj_c = weapon.
					$ev_type = 605;  # KTP damage-ledger marker

					if ($ktp_actor_player_id && $ktp_victim_player_id) {
							$ev_status = &doEvent_KTPDamage(
								$ktp_actor_player_id, $ktp_victim_player_id,
								$ev_obj_c || "",
								$ev_properties_hash{"damage"} // 0,
								$ev_properties_hash{"damage_capped"} // 0,
								$ev_properties_hash{"hitplace"} // 0,
								$ev_properties_hash{"game_time"} // 0,
								$ev_properties_hash{"event_epoch"},
								$ev_properties_hash{"matchid"},
								$ev_properties_hash{"half"},
								$ev_properties_hash{"sequence"},
								$ev_properties_hash{"health_before"},
								$ev_properties_hash{"health_after"},
								$ev_properties_hash{"damage_applied"}
							);
							ktpRejectCaptureMarker("damage", \%ev_properties_hash, 0, $ev_status)
								if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
					}
				} else {

				my ($playerinfo, $victiminfo);
				if ($ev_obj_a eq "assist") {
					# Reuse the pure parse and durable ids. The adapter selects an
					# exact currently-live tuple without altering reconnect state.
					$playerinfo = &ktpIdentityForGenericAction(
						$ktp_actor_identity, $ktp_actor_player_id);
					$victiminfo = &ktpIdentityForGenericAction(
						$ktp_victim_identity, $ktp_victim_player_id);
				} else {
					$playerinfo = &getPlayerInfo($ev_player, 1);
					$victiminfo = &getPlayerInfo($ev_obj_b, 1);
				}
				$ev_type = 10;

				if ($playerinfo) {
					if ($victiminfo) {
						$ev_status = &doEvent_PlayerPlayerAction(
							$playerinfo->{"userid"},
							$playerinfo->{"uniqueid"},
							$victiminfo->{"userid"},
							$victiminfo->{"uniqueid"},
							$ev_obj_a,
							undef,
							undef,
							undef,
							undef,
							undef,
							undef,
							&getProperties($ev_properties)
						);
					}

					$ev_type = 11;

					$ev_status = &doEvent_PlayerAction(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_obj_a,
						undef,
						undef,
						undef,
						&getProperties($ev_properties)
					);
				}
				} # end else (not headshot_kill)
			} else {
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				$ev_type = 11;
				
				if ($playerinfo) {
					$ev_status = &doEvent_PlayerAction(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_obj_a,
						undef,
						undef,
						undef,
				        &getProperties($ev_properties)
					);
				}
			}
		} elsif ($s_output =~ /^(?:\[STATSME\] )?"(.+?(?:<.+?>)*)" triggered "(weaponstats\d{0,1})"(.*)$/ ) {
			# Prototype: [STATSME] "player" triggered "weaponstats?"[properties]
			# Matches:
			# 501. Statsme weaponstats
			# 502. Statsme weaponstats2
	
			$ev_player = $1;
			$ev_verb   = $2; # weaponstats; weaponstats2
			$ev_properties = $3;
			%ev_properties = &getProperties($ev_properties);
	
			if (like($ev_verb, "weaponstats")) {
				$ev_type = 501;
				my $playerinfo = &getPlayerInfo($ev_player, 0);
				
				if ($playerinfo) {
					my $playerId = $playerinfo->{"userid"};
					my $playerUniqueId = $playerinfo->{"uniqueid"};
					my $ingame = 0;
					
					$ingame = 1 if (lookupPlayer($s_addr, $playerId, $playerUniqueId));
					
					if (!$ingame) {
						&getPlayerInfo($ev_player, 1);
					}
					
					$ev_status = &doEvent_Statsme(
						$playerId,
						$playerUniqueId,
						$ev_properties{"weapon"},
						$ev_properties{"shots"},
						$ev_properties{"hits"},
						$ev_properties{"headshots"},
						$ev_properties{"damage"},
						$ev_properties{"kills"},
						$ev_properties{"deaths"}
					);

					# KTP: Accumulate score for match stats (score comes from weaponstats)
					if (defined($g_ktpMatchContext{$s_addr}) &&
						$g_ktpMatchContext{$s_addr}{match_id} ne "") {
						my $score_val = $ev_properties{"score"} || 0;
						if ($score_val > 0) {
							my $mid = $g_ktpMatchContext{$s_addr}{match_id};
							my $hnum = $g_ktpMatchContext{$s_addr}{half_num} || 0;
							my $player = lookupPlayer($s_addr, $playerId, $playerUniqueId);
							if ($player) {
								$g_ktpScoreAccum{$mid}{$player->{playerid}}{$hnum} += $score_val;
							}
						}
					}

					if (!$ingame) {
						&doEvent_Disconnect(
							$playerId,
							$playerUniqueId,
							""
						);
					}
				}
			} elsif (like($ev_verb, "weaponstats2")) {
				$ev_type = 502;
				my $playerinfo = &getPlayerInfo($ev_player, 0);
				
				if ($playerinfo) {
					my $playerId = $playerinfo->{"userid"};
					my $playerUniqueId = $playerinfo->{"uniqueid"};
					my $ingame = 0;
					
					$ingame = 1 if (lookupPlayer($s_addr, $playerId, $playerUniqueId));
					
					if (!$ingame) {
						&getPlayerInfo($ev_player, 1);
					}
					
					$ev_status = &doEvent_Statsme2(
						$playerId,
						$playerUniqueId,
						$ev_properties{"weapon"},
						$ev_properties{"head"},
						$ev_properties{"chest"},
						$ev_properties{"stomach"},
						$ev_properties{"leftarm"},
						$ev_properties{"rightarm"},
						$ev_properties{"leftleg"},
						$ev_properties{"rightleg"}
					);
					
					if (!$ingame) {
						&doEvent_Disconnect(
							$playerId,
							$playerUniqueId,
							""
						);
					}
				}
			}
		} elsif ($s_output =~ /^(?:\[STATSME\] )?"(.+?(?:<.+?>)*)" triggered "(latency|time)"(.*)$/ ) {
			# Prototype: [STATSME] "player" triggered "latency|time"[properties]
			# Matches:
			# 503. Statsme latency
			# 504. Statsme time
	
			$ev_player = $1;
			$ev_verb   = $2; # latency; time
			$ev_properties = $3;
			%ev_properties = &getProperties($ev_properties);
	
			if ($ev_verb eq "time") {
				$ev_type = 504;
				my $playerinfo = &getPlayerInfo($ev_player, 0);
	
				if ($playerinfo) {
					my ($min, $sec) = split(/:/, $ev_properties{"time"});
					my $hour = sprintf("%d", $min / 60);
	
					if ($hour) {
						$min = $min % 60;
					}
	
					$ev_status = &doEvent_Statsme_Time(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						"$hour:$min:$sec"
					);
				}
			} else { # latency
				$ev_type = 503;
				my $playerinfo = &getPlayerInfo($ev_player, 0);
	
				if ($playerinfo) {
					$ev_status = &doEvent_Statsme_Latency(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_properties{"ping"}
					);
				}
			}
		} elsif ($s_output =~ /^"(.+?(?:<.+?>)*?)" triggered "clantag" \(value "(.+?)?"\)$/) {
			# L 08/14/2014 - 18:04:21: "Laam4<7><STEAM_1:0:106564><Unassigned>" triggered "clantag" (value "Kunіngas")
			$ev_player = $1;
			$ev_clantag = $2;
			
			if ($ev_clantag) {
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				
				$ev_type = 600;
				
				if ($playerinfo) {
					$ev_status = &doEvent_Clan(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_clantag
					);
				}
			}
		} elsif ($s_output =~ /^"(.+?(?:<.+?>)*?)" api_request "playerinfo" \(value "(.+?)?"\)$/) {

			$ev_player = $1;
			$ev_queryId = $2;
			
			if ($ev_queryId) {
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				
				if ($playerinfo) {
					$ev_type = 101;
					$ev_status = &doEvent_ApiReqestPlayerInfo($playerinfo->{"userid"}, $playerinfo->{"uniqueid"}, $ev_queryId);
				}
			}
		} elsif ($s_output =~ /^"(.+?(?:<.+?>)*?)"(?:\s\[(-?\d+)\s(-?\d+)\s(-?\d+)\]) ([a-zA-Z,_\s]+) "(.+?)"(.*)$/) {
			# 4. Suicide for CS:GO
			$ev_player = $1;
			$ev_Xcoord = $2;
			$ev_Ycoord = $3;
			$ev_Zcoord = $4;
			$ev_verb   = $5;
			$ev_obj_a  = $6;
			
			if ($ev_verb eq "committed suicide with") {
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				
				$ev_type = 4;
				
				if ($playerinfo) {
					my $ktp_suicide = lookupPlayer($s_addr, $playerinfo->{"userid"}, $playerinfo->{"uniqueid"});
					ktpNoteDeath($g_servers{$s_addr}->{'id'}, $ktp_suicide->{playerid}, $ev_remotetime)
						if ($ktp_suicide);
					$ev_status = &doEvent_Suicide(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_obj_a,
						$ev_Xcoord,
						$ev_Ycoord,
						$ev_Zcoord
					);
				}
			}
		} elsif ($s_output =~ /^"(.+?(?:<.+?>)*?)" triggered "(ktp_cap_score|ktp_cap_summary)"(.*)$/) {
			# KTPScoreTracker's per-player lines. ktp_score_events already holds every
			# capper's points, and the summary is their sum. As generic actions they
			# raise an unresolved-action alarm, and the summary lists players who may
			# have left, so it must not reach getPlayerInfo.
			$ev_obj_a = $2;
			%ev_properties = &getProperties($3);
			$ev_type = 624;  # KTPScoreTracker line consumed, not stored
			$ev_status = "ScoreTracker $ev_obj_a not stored (ktp_score_events has it): match="
				.($ev_properties{"matchid"} // "?");
		} elsif ($s_output =~ /^"(.+?(?:<.+?>)*?)" ([a-zA-Z,_\s]+) "(.+?)"(.*)$/) {
			# Prototype: "player" verb "obj_a"[properties]
			# Matches:
			#  1. Connection
			#  4. Suicides (Fixed above for CSGO)
			#  5. Team Selection
			#  6. Role Selection
			#  7. Change Name
			# 11. Player Objectives/Actions
			# 14. a) Chat; b) Team Chat
			
			$ev_player = $1;
			$ev_verb   = $2;
			$ev_obj_a  = $3;
			$ev_properties = $4;
			%ev_properties = &getProperties($ev_properties);
			
			if ($ev_verb eq "connected, address") {
				my $ipAddr = $ev_obj_a;
				my $playerinfo;
				
				if ($ipAddr =~ /([\d\.]+):(\d+)/) {
					$ipAddr = $1;
				}
				
				$playerinfo = &getPlayerInfo($ev_player, 1, $ipAddr);
				
				$ev_type = 1;
				
				if ($playerinfo) {
					if (($playerinfo->{"uniqueid"} =~ /UNKNOWN/) || ($playerinfo->{"uniqueid"} =~ /PENDING/) || ($playerinfo->{"uniqueid"} =~ /VALVE_ID_LAN/)) {
						$ev_status = "(DELAYING CONNECTION): $s_output";
	
	                    if ($g_mode ne "LAN")  {
							my $p_name   = $playerinfo->{"name"};
							my $p_userid = $playerinfo->{"userid"};
							&printEvent("SERVER", "LATE CONNECT [$p_name/$p_userid] - STEAM_ID_PENDING");
							$g_preconnect->{"$s_addr/$p_userid/$p_name"} = {
								ipaddress => $ipAddr,
								name => $p_name,
								server => $s_addr,
								timestamp => $ev_daemontime
							};
						}   
					} else {
						$ev_status = &doEvent_Connect(
							$playerinfo->{"userid"},
							$playerinfo->{"uniqueid"},
							$ipAddr
						);
					}
				}
			} elsif ($ev_verb eq "committed suicide with") {
				# GoldSrc suicides reach the daemon through this branch, not the
				# bracketed-coordinate one above: that branch requires a "[x y z]"
				# block DoD never emits, so doEvent_Suicide was unreachable for
				# this game and hlstats_Events_Suicides stayed empty fleet-wide
				# even though the handler, schema and aggregation were all correct.
				# No coordinates in this log format, hence undef (same as the
				# other coordinate-less branches here).
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				
				$ev_type = 4;
				
				if ($playerinfo) {
					my $ktp_suicide = lookupPlayer($s_addr, $playerinfo->{"userid"}, $playerinfo->{"uniqueid"});
					ktpNoteDeath($g_servers{$s_addr}->{'id'}, $ktp_suicide->{playerid}, $ev_remotetime)
						if ($ktp_suicide);
					$ev_status = &doEvent_Suicide(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_obj_a,
						undef,
						undef,
						undef
					);
				}
			} elsif ($ev_verb eq "joined team") {
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				
				$ev_type = 5;
				
				if ($playerinfo) {
					$ev_status = &doEvent_TeamSelection(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_obj_a
					);
				}
			} elsif ($ev_verb eq "changed role to") {
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				
				$ev_type = 6;
				
				if ($playerinfo) {
					$ev_status = &doEvent_RoleSelection(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_obj_a
					);
				}
			} elsif ($ev_verb eq "changed name to") {
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				
				$ev_type = 7;
				
				if ($playerinfo) {
					$ev_status = &doEvent_ChangeName(
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_obj_a
					);
				}
			} elsif ($ev_verb eq "triggered") {
				if ($ev_obj_a =~ /^(life_boundary|team_membership|cap_break|break_context|position_sample|shot|move_census|aim_vis|shot_miss)$/) {
					my %sequence_type = (life_boundary => "life", cap_break => "break",
						break_context => "break", position_sample => "position",
						team_membership => "team_membership", shot => "shot",
						move_census => "move", aim_vis => "aim_vis",
						shot_miss => "shot_miss");
					ktpObserveCaptureMarker($sequence_type{$ev_obj_a}, \%ev_properties);
				}

			    # in cs:s players dropp the bomb if they are the only ts
			    # and disconnect...the dropp the bomb after they disconnected :/
				my $ktp_buffered_player_id = 0;
				my $ktp_buffered_identity;
			    if ($ev_obj_a =~ /^(?:life_boundary|team_membership|cap_break|break_context|position_sample|shot|move_census|aim_vis|shot_miss)$/) {
				  # BEGIN KTP BUFFERED STANDALONE IDENTITY
				  # Every KSC-buffered standalone marker can arrive after a reconnect.
				  # Parse once and resolve durably without getPlayerInfo(). cap_break
				  # still uses the stock rating-neutral generic action handler, with a
				  # copied exact-live tuple selected by durable id.
				  $ktp_buffered_identity = &ktpParsePlayerIdentity($ev_player);
				  $ktp_buffered_player_id = &ktpResolvePlayerIdentity($ktp_buffered_identity);
				  $playerinfo = ($ev_obj_a eq "cap_break")
					? &ktpIdentityForGenericAction($ktp_buffered_identity, $ktp_buffered_player_id)
					: $ktp_buffered_identity;
				  # END KTP BUFFERED STANDALONE IDENTITY
			    } elsif ($ev_obj_a eq "Dropped_The_Bomb") {
				  $playerinfo = &getPlayerInfo($ev_player, 0);
			    } else {
				  $playerinfo = &getPlayerInfo($ev_player, 1);
				}
				# KTP life markers are their own durable event type even when the
				# player cannot be resolved. That leaves an explicit BAD DATA/drop
				# diagnostic instead of silently falling through as a stock action.
				$ev_type = 611 if ($ev_obj_a eq "life_boundary");
				$ev_type = 614 if ($ev_obj_a eq "team_membership");
				if ($ev_obj_a =~ /^(life_boundary|team_membership|cap_break|break_context|position_sample)$/ &&
					!$ktp_buffered_player_id) {
					my %sequence_type = (life_boundary => "life", cap_break => "break",
						break_context => "break", position_sample => "position",
						team_membership => "team_membership");
					if ($ev_obj_a eq "life_boundary" && $ktp_buffered_identity) {
						ktpQueuePendingLife($ktp_buffered_identity, \%ev_properties);
					} else {
						ktpRejectCaptureMarker($sequence_type{$ev_obj_a}, \%ev_properties, 0,
							"identity unresolved: no buffered player");
					}
				}
				if ($playerinfo) {
					if ($ev_obj_a eq "life_boundary") {
						# KTP: low-volume, durable life start/end marker from
						# ktp_stats_capture.inc. The marker carries an explicit match id
						# because daemon memory is intentionally not the sole source of
						# attribution after a daemon restart. doEvent_KTPLifeBoundary
						# validates the complete payload and proves the half context.
						my $lifePlayerId = $ktp_buffered_player_id;

						if ($lifePlayerId) {
							$ev_status = &doEvent_KTPLifeBoundary(
								$lifePlayerId,
								$playerinfo->{"userid"},
								$ev_properties{"matchid"},
								$ev_properties{"half"},
								$ev_properties{"kind"},
								$ev_properties{"reason"},
								$ev_properties{"team"},
								$ev_properties{"class"},
								$ev_properties{"slot"},
								$ev_properties{"round_live"},
								$ev_properties{"game_time"},
								$ev_properties{"event_epoch"},
								$ev_properties{"sequence"},
								$ev_properties{"shots"},
								$ev_properties{"shots_hitscan"},
								$ev_properties{"first_shot_delay"}
							);
							ktpRejectCaptureMarker("life", \%ev_properties, 0, $ev_status)
								if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
						} else {
							$ev_status = "Life boundary queued: unresolved player " .
								$playerinfo->{"uniqueid"};
						}
					} elsif ($ev_obj_a eq "team_membership") {
						# A team change is an authoritative producer transition, not a
						# mutable roster snapshot. Persist it only under the advertised
						# manifest and an event-time-proven match interval.
						if (!ktpCaptureManifestAuthorizes(\%ev_properties, "team_membership")) {
							$ev_status = "Team membership dropped: no accepted manifest";
							ktpRejectUnobservedCaptureMarker("team_membership", \%ev_properties, 0,
								$ev_status);
						} elsif ($ktp_buffered_player_id) {
							$ev_status = &doEvent_KTPTeamMembership(
								$ktp_buffered_player_id, $playerinfo->{"userid"},
								$ev_properties{"matchid"}, $ev_properties{"half"},
								$ev_properties{"team"}, $ev_properties{"old_team"},
								$ev_properties{"game_time"}, $ev_properties{"event_epoch"},
								$ev_properties{"sequence"});
							ktpRejectCaptureMarker("team_membership", \%ev_properties, 0, $ev_status)
								if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed|rejected)/i);
						}
					} elsif ($ev_obj_a eq "break_context") {
						# KTP: follow-up marker on cap_break from
						# ktp_stats_capture.inc, same technique frag_context uses
						# on Frags but UPDATEing the most recent matching
						# hlstats_Events_PlayerActions row instead (matched by
						# playerId + the cap_break actionId, looked up from the
						# in-memory actions table rather than a DB round-trip).
						$ev_type = 606;  # KTP break-context marker

						my $capBreakActionId = $g_games{$g_servers{$s_addr}->{game}}{actions}{"cap_break"}{id};

						if ($ktp_buffered_player_id && $capBreakActionId) {
							flushEventTable("PlayerActions");

							# Anything not matching the producer's own format is unknown, not zero.
							# A blank or malformed value must NOT numify to 0 -- that is the false
							# default that hid k_prone for nine seasons, and getProperties yields ""
							# rather than undef for an empty field. Bounds keep a bad value from
							# overflowing the column and aborting the whole UPDATE under strict mode.
							my $bc_raw_contesters = $ev_properties{"contester_count"};
							my $bc_raw_remaining  = $ev_properties{"time_remaining"};
							my $bc_raw_capout     = $ev_properties{"is_capout"};
							my $bc_contesters = (defined($bc_raw_contesters)
								&& $bc_raw_contesters =~ /^\d+$/ && $bc_raw_contesters <= 32767)
								? int($bc_raw_contesters) : "NULL";
							my $bc_remaining  = (defined($bc_raw_remaining)
								&& $bc_raw_remaining =~ /^\d+(?:\.\d+)?$/ && $bc_raw_remaining < 100000)
								? ($bc_raw_remaining + 0) : "NULL";
							my $bc_capout     = (defined($bc_raw_capout) && $bc_raw_capout =~ /^[01]$/)
								? ($bc_raw_capout + 0) : "NULL";
							my $bc_victim_identity = ktpParsePlayerIdentity($ev_properties{"victim"});
							my $bc_victim_id = ktpResolvePlayerIdentity($bc_victim_identity);
							my $bc_victim_sql = $bc_victim_id ? int($bc_victim_id) : "NULL";

							# A present-but-unparseable value is a producer/transport fault. Silence
							# here would store it as NULL and look identical to an absent marker.
							my @bc_bad = ();
							push(@bc_bad, "contester_count=".$bc_raw_contesters)
								if (defined($bc_raw_contesters) && $bc_contesters eq "NULL");
							push(@bc_bad, "time_remaining=".$bc_raw_remaining)
								if (defined($bc_raw_remaining) && $bc_remaining eq "NULL");
							push(@bc_bad, "is_capout=".$bc_raw_capout)
								if (defined($bc_raw_capout) && $bc_capout eq "NULL");
							if (@bc_bad) {
								&printEvent("KTP_BAD_PROPERTY", "break_context: unparseable, stored as unknown for player=".$ktp_buffered_player_id.": ".join(" ", @bc_bad), 1, 1);
							}

							# Time-bounded for the same reason as frag_context's UPDATE
							# above, but the window alone is not enough: a dropped cap_break
							# line whose context still arrives would silently rewrite the
							# player's PREVIOUS break with this break's numbers. The claim
							# column makes that a logged no-op instead. DESC, not frag's ASC:
							# frag narrows to the exact producer second, this has only the 60s
							# receipt window, so the newest unclaimed break is the better pair.
							my $bc_rv = &execNonQuery("
								UPDATE hlstats_Events_PlayerActions
								SET contester_count = ".$bc_contesters.",
									time_remaining = ".$bc_remaining.",
									is_capout = ".$bc_capout.",
									break_context_recorded = 1,
									producer_match_id = '".quoteSQL($ev_properties{"matchid"} // "")."',
									producer_half = ".int($ev_properties{"half"} // 0).",
									producer_sequence = ".int($ev_properties{"sequence"} // 0).",
									producer_event_epoch = ".int($ev_properties{"event_epoch"} // 0).",
									producer_game_time = ".($ev_properties{"game_time"} // 0).",
									flag_index = ".int($ev_properties{"flag_index"} // 0).",
									flag_name = '".quoteSQL($ev_properties{"flag"} // "")."',
									break_victim_id = $bc_victim_sql,
									break_incident_id = ".int($ev_properties{"sequence"} // 0)."
								WHERE serverId = ".$g_servers{$s_addr}->{'id'}."
								AND playerId = ".int($ktp_buffered_player_id)."
								AND actionId = ".int($capBreakActionId)."
								AND break_context_recorded = 0
								AND eventTime >= FROM_UNIXTIME(".($ev_unixtime - 60).")
								ORDER BY id DESC
								LIMIT 1
							");
							if (defined($bc_rv) && $bc_rv == 0) {
								ktpRejectCaptureMarker("break", \%ev_properties, 1,
									"break_context: no unclaimed cap_break within 60s");
								&printEvent("KTP_NO_ROW_MATCHED", "break_context: no unclaimed cap_break within 60s for player=".$ktp_buffered_player_id." -- likely a dropped UDP cap_break line", 1, 1);
							}
							ktpRejectCaptureMarker("break", \%ev_properties, 0,
								"break_context: SQL write returned no row")
								if (!defined($bc_rv));
							$ev_status = "Break context marked for ".$playerinfo->{"uniqueid"}.": contesters=$bc_contesters remaining=$bc_remaining capout=$bc_capout";
						} elsif ($ktp_buffered_player_id) {
							$ev_status = "Break context dropped: cap_break action is unavailable";
							ktpRejectCaptureMarker("break", \%ev_properties, 1, $ev_status);
						}
					} elsif ($ev_obj_a eq "position_sample") {
						# KTP: periodic roster-position sample from
						# ktp_stats_capture.inc's ksc_position_broadcast_task
						# (KSC_POSITION_BROADCAST_SECS, currently 2s). Raw facts
						# only -- no "is this holding forward territory" judgment
						# happens here, that's entirely query-layer, reading this
						# table plus ktp_flag_positions. Standalone table, batched
						# through @g_ktpPositionQueue (nothing in this daemon reads
						# ktp_position_samples back, so a queued row is only ever
						# read after its flush) -- not routed through recordEvent's
						# generic hlstats_Events_* batching.
						$ev_type = 608;  # KTP position-sample marker

						if (!ktpCaptureManifestAuthorizes(\%ev_properties, "position")) {
							$ev_status = "Position sample dropped: no accepted schema-23 manifest";
							ktpRejectCaptureMarker("position", \%ev_properties, 0, $ev_status);
						} elsif ($ktp_buffered_player_id) {
							$ev_status = &doEvent_KTPPosition(
								$ktp_buffered_player_id,
								$ev_properties{"team"} // 0,
								$ev_properties{"position"} // "",
								$ev_properties{"alive"},
								$ev_properties{"spectator"},
								$ev_properties{"map_revision"},
								$ev_properties{"game_time"} // 0,
								$ev_properties{"event_epoch"},
								$ev_properties{"matchid"},
								$ev_properties{"half"},
								$ev_properties{"sequence"}
							);
							ktpRejectCaptureMarker("position", \%ev_properties, 0, $ev_status)
								if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
						}
					} elsif ($ev_obj_a eq "shot") {
						# KTP: shot-context stream from ktp_stats_capture.inc's
						# dod_client_weapon_fire handler (wave 0,
						# ENGINE_STATS_EXPANSION_PLAN_20260909.md). Same manifest
						# gate and buffered-identity resolution as position_sample;
						# batched into ktp_shot_events via flushShotEvents rather
						# than one INSERT per row -- see doEvent_KTPShot.
						$ev_type = 615;  # KTP shot-context marker

						if (!ktpCaptureManifestAuthorizes(\%ev_properties, "shot")) {
							$ev_status = "Shot dropped: no accepted schema-24+ manifest";
							ktpRejectCaptureMarker("shot", \%ev_properties, 0, $ev_status);
						} elsif ($ktp_buffered_player_id) {
							$ev_status = &doEvent_KTPShot(
								$ktp_buffered_player_id,
								$ev_properties{"weapon_id"},
								$ev_properties{"position"} // "",
								$ev_properties{"yaw"} // 0,
								$ev_properties{"pitch"} // 0,
								$ev_properties{"prone"},
								$ev_properties{"map"},
								$ev_properties{"game_time"} // 0,
								$ev_properties{"event_epoch"},
								$ev_properties{"matchid"},
								$ev_properties{"half"},
								$ev_properties{"sequence"},
								$ev_properties{"tgt_userid"},
								$ev_properties{"tgt_health"},
								$ev_properties{"tgt_dead"},
								$ev_properties{"tgt_team"},
								$ev_properties{"shooter_team"},
								$ev_properties{"shot_ping"},
								$ev_properties{"shot_loss"},
								$ev_properties{"cmd_traces"},
								$ev_properties{"trace_frac"},
								$ev_properties{"trace_flags"},
								$ev_properties{"trace_start_off"},
								$ev_properties{"cmd_all_traces"},
								$ev_properties{"net_lerp"},
								$ev_properties{"net_dropped"},
								$ev_properties{"net_backup"},
								$ev_properties{"net_cmds"},
								$ev_properties{"shooter_flags"},
								$ev_properties{"shooter_punch_pitch"},
								$ev_properties{"shooter_punch_yaw"},
								$ev_properties{"shooter_speed"},
								$ev_properties{"shooter_stamina"},
								$ev_properties{"hitgroup"},
								$ev_properties{"rw_flags"},
								$ev_properties{"rw_depth"},
								$ev_properties{"rw_want"},
								$ev_properties{"tgt_shift"},
								$ev_properties{"frame_gap"}
							);
							ktpRejectCaptureMarker("shot", \%ev_properties, 0, $ev_status)
								if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
						}
					} elsif ($ev_obj_a eq "move_census") {
						# KTP: crouch-input and footstep-emission census from
						# ktp_stats_capture.inc's ksc_move_flush_task. Same manifest gate
						# and buffered-identity resolution as shot, but one row per
						# player-window rather than per event, so it is not batched --
						# its ceiling is roughly one row per second across a full server.
						#
						# No schema ordinal of its own: the capability bit is the gate,
						# so a producer without it is refused here rather than having its
						# whole manifest rejected upstream.
						#
						# MEASURE-ONLY. Nothing here or downstream thresholds any of it;
						# the stream exists so the question can be asked of real data
						# instead of guessed at.
						$ev_type = 620;  # KTP move-census marker

						# The one capture marker admitted WITHOUT a manifest: an untracked
						# window. This loosens "a valid manifest is the only allocator" for
						# rows, not for state -- see ktpIsUntrackedMoveCensus.
						my $ktp_move_untracked = ktpIsUntrackedMoveCensus(\%ev_properties);
						if (!$ktp_move_untracked &&
							!ktpCaptureManifestAuthorizes(\%ev_properties, "move")) {
							$ev_status = "Move census dropped: manifest does not carry the move capability";
							ktpRejectCaptureMarker("move", \%ev_properties, 0, $ev_status);
						} elsif ($ktp_buffered_player_id) {
							$ev_status = &doEvent_KTPMove($ktp_buffered_player_id, \%ev_properties,
								$ktp_move_untracked);
							ktpRejectCaptureMarker("move", \%ev_properties, 0, $ev_status)
								if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
						}
					} elsif ($ev_obj_a eq "aim_vis") {
						# KTP: aim-vs-transmission census (tier 2.7). One row per
						# player per producer interval, same manifest gate and buffered
						# identity as move_census, and not batched for the same reason.
						#
						# No schema ordinal of its own: the capability bit is the gate,
						# so a producer without it is refused here rather than having
						# its whole manifest rejected upstream.
						#
						# MEASURE-ONLY, and asymmetric. "Not packed inside the window"
						# says the client was sent nothing to draw. "Packed" says
						# nothing at all -- PVS is leaf-based and entities stay packed
						# behind walls. Nothing here or downstream thresholds any of
						# it, and the consumer that would hold a cut point is private.
						$ev_type = 621;  # KTP aim-vis marker

						if (!ktpCaptureManifestAuthorizes(\%ev_properties, "aim_vis")) {
							$ev_status = "Aim vis dropped: manifest does not carry the aim_vis capability";
							ktpRejectCaptureMarker("aim_vis", \%ev_properties, 0, $ev_status);
						} elsif ($ktp_buffered_player_id) {
							$ev_status = &doEvent_KTPAimVis($ktp_buffered_player_id, \%ev_properties);
							ktpRejectCaptureMarker("aim_vis", \%ev_properties, 0, $ev_status)
								if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
						}
					} elsif ($ev_obj_a eq "shot_miss") {
						# KTP: the shot row's miss sibling, from the same
						# dod_client_weapon_fire handler. The shot row's whole
						# diagnostic group is stamped inside the player-hit filter,
						# so a shot that hit nobody carries sentinels across all of
						# it and its ray is lost with them; dodx_get_shot_miss and
						# dodx_get_shot_traces are the only record such a shot
						# leaves, and nothing consumed either until this stream.
						#
						# A separate marker rather than more fields on the shot row:
						# that line's worst case sits inside fifty bytes of the
						# ceiling where ReHLDS truncates it, and the ray is three
						# coordinate triples. Joined back by shot_sequence.
						#
						# No schema ordinal of its own, like move_census and
						# aim_vis: the capability bit is the gate, so a producer
						# without it is refused here rather than having its whole
						# manifest rejected upstream.
						#
						# MEASURE-ONLY. A ray says where a bullet went, never
						# whether the shooter should have hit -- the counterfactual
						# that would say so is not implemented and this stream
						# applies no threshold, ratio or conclusion.
						$ev_type = 622;  # KTP shot-miss marker

						if (!ktpCaptureManifestAuthorizes(\%ev_properties, "shot_miss")) {
							$ev_status = "Shot miss dropped: manifest does not carry the shot_miss capability";
							ktpRejectCaptureMarker("shot_miss", \%ev_properties, 0, $ev_status);
						} elsif ($ktp_buffered_player_id) {
							$ev_status = &doEvent_KTPShotMiss($ktp_buffered_player_id, \%ev_properties);
							ktpRejectCaptureMarker("shot_miss", \%ev_properties, 0, $ev_status)
								if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
						}
					} elsif ($ev_obj_a eq "player_changeclass" && defined($ev_properties{newclass})) {

						$ev_type = 6;

						$ev_status = &doEvent_RoleSelection(
							$playerinfo->{"userid"},
							$playerinfo->{"uniqueid"},
							$ev_properties{newclass}
						);
					} else {
						if ($g_servers{$s_addr}->{play_game} == TFC())
						{
							if ($ev_obj_a eq "Sentry_Destroyed")
							{
								$ev_obj_a = "Sentry_Dismantle";
							}
							elsif ($ev_obj_a eq "Dispenser_Destroyed")
							{
								$ev_obj_a = "Dispenser_Dismantle";
							}
							elsif ($ev_obj_a eq "Teleporter_Entrance_Destroyed")
							{
								$ev_obj_a = "Teleporter_Entrance_Dismantle"
							}
							elsif ($ev_obj_a eq "Teleporter_Exit_Destroyed")
							{
								$ev_obj_a = "Teleporter_Exit_Dismantle"
							}
						}
						
						$ev_type = 11;
				
						$ev_status = &doEvent_PlayerAction(
							$playerinfo->{"userid"},
							$playerinfo->{"uniqueid"},
							$ev_obj_a,
							undef,
							undef,
							undef,
							%ev_properties
						);
					}
				}
			} elsif ($ev_verb eq "triggered a") {
				my $playerinfo = &getPlayerInfo($ev_player, 1);

				# BEGIN KTP CAPTURE DISPATCH
				if ($playerinfo && $ev_obj_a eq "dod_capture_area") {
					# KTP: DoD 1.3 (GoldSrc) flag-capture completion --
					#     "Player<uid><steamid><Team>" triggered a "dod_capture_area" - "POINT_NAME"
					# One line per capping player (DoD 1.3's multi-capper mechanic:
					# some points need two players standing on them simultaneously,
					# some need one), plus a redundant "Team X triggered a
					# dod_capture_area - POINT_NAME" line carrying no information
					# the per-player rows don't already have (team is on every
					# player row) -- that one hits the generic Team "..." branch
					# above, isn't seeded in hlstats_Actions, and is left
					# discarded on purpose rather than double-recorded here.
					#
					# The trailing "- \"POINT_NAME\"" is a bare dash-suffixed
					# string, not the parenthesized (key "val") shape
					# getProperties() expects -- that function's own DoD-specific
					# $dods_flag/flagindex handling is for DoD:Source's different
					# log format and never matches these GoldSrc 1.3 lines, so
					# the point name is parsed directly here instead.
					$ev_type = 609;  # KTP flag-capture marker

					my ($flagname) = ($ev_properties =~ /-\s*"(.+?)"\s*$/);

					my $capperId = lookupPlayer($s_addr, $playerinfo->{"userid"}, $playerinfo->{"uniqueid"});

					if ($capperId) {
						$ev_status = &doEvent_KTPFlagCapture(
							$capperId->{playerid},
							$playerinfo->{"team"},
							$flagname // ""
						);
					}
				} else {
					$ev_type = 11;

					if ($playerinfo)
					{
						# KTP: dod_control_point is the OTHER DoD 1.3 capture-completion
						# line. Same shape as dod_capture_area above --
						#   "Player<uid><steamid><Team>" triggered a
						#   "dod_control_point" - "POINT_NAME"
						# -- and it is what single-capper points emit, where
						# dod_capture_area is what multi-capper areas emit. Only the
						# latter had a handler, so ktp_flag_captures held captures for
						# whichever flags a map happens to author as areas and nothing
						# for the rest: on dod_harrington the HUD recorded 960 captures
						# across five flags in six matches while we recorded one flag.
						#
						# Deliberately additive: the generic PlayerAction row below is
						# still written. `caps` is sourced from hlstats_Events_PlayerActions
						# code dod_control_point today, and diverting this line the way
						# dod_capture_area was diverted on 2026-08-14 would silence that
						# consumer without warning -- the same failure, twice.
						if ($ev_obj_a eq "dod_control_point") {
							my ($cp_flagname) = ($ev_properties =~ /-\s*"(.+?)"\s*$/);
							my $cp_capper = lookupPlayer($s_addr, $playerinfo->{"userid"}, $playerinfo->{"uniqueid"});
							if ($cp_capper) {
								&doEvent_KTPFlagCapture(
									$cp_capper->{playerid},
									$playerinfo->{"team"},
									$cp_flagname // ""
								);
							}
						}

						$ev_status = &doEvent_PlayerAction(
							$playerinfo->{"userid"},
							$playerinfo->{"uniqueid"},
							$ev_obj_a,
							undef,
							undef,
							undef,
							%ev_properties
						);
					}
				}
				# END KTP CAPTURE DISPATCH
			} elsif ($ev_verb eq "say" || $ev_verb eq "say_team" || $ev_verb eq "say_squad") {
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				
				$ev_type = 14;
				
				if ($playerinfo) {
					$ev_status = &doEvent_Chat(
						$ev_verb,
						$playerinfo->{"userid"},
						$playerinfo->{"uniqueid"},
						$ev_obj_a
					);
				}
			}
		} elsif ($s_output =~ /^(?:Kick: )?"(.+?(?:<.+?>)*)" ([^\(]+)(.*)$/) {
			# Prototype: "player" verb[properties]
			# Matches:
			#	 1. Connection (CS:GO only)
			#  2. Enter Game
			#  3. Disconnection
			
			$ev_player = $1;
			$ev_verb   = $2;
			$ev_properties = $3;
			%ev_properties = &getProperties($ev_properties);
			
			if (like($ev_verb, "entered the game")) {
				my $playerinfo = &getPlayerInfo($ev_player, 1);
				
				if ($playerinfo) {
					$ev_type = 2;
					$ev_status = &doEvent_EnterGame($playerinfo->{"userid"}, $playerinfo->{"uniqueid"}, $ev_obj_a);
				}
			} elsif (like($ev_verb, "disconnected") || like($ev_verb, "was kicked")) {
				my $playerinfo = &getPlayerInfo($ev_player, 0);
				
				if ($playerinfo) {
					$ev_type = 3;
	
					$userid   = $playerinfo->{userid};
					$uniqueid = $playerinfo->{uniqueid};
	
					$ev_status = &doEvent_Disconnect(
						$playerinfo->{userid},
						$playerinfo->{uniqueid},
						$ev_properties
					);
				}
			}
			elsif (like($ev_verb, "STEAM USERID validated") || like($ev_verb, "VALVE USERID validated")) {               
				
				my $isCSGO = ($g_servers{$s_addr}->{play_game} == CSGO());
				my $playerinfo = &getPlayerInfo($ev_player, $isCSGO ? 1 : 0);
	
				if ($playerinfo) {                       
					
					$ev_type = 1;
					
					if ($isCSGO) {
						$ev_status = &doEvent_Connect($playerinfo->{userid}, $playerinfo->{uniqueid}, $playerinfo->{address});
					}	
				}
			}
		} elsif ($s_output =~ /^Team "(.+?)" ([^"\(]+) "([^"]+)"(.*)$/) {
			# Prototype: Team "team" verb "obj_a"[properties]
			# Matches:
			# 12. Team Objectives/Actions
			# 1200. Team Objective With Players involved
			# 15. Team Alliances
			
			$ev_team   = $1;
			$ev_verb   = $2;
			$ev_obj_a  = $3;
			$ev_properties = $4;
			%ev_properties_hash = &getProperties($ev_properties);
			
			if ($ev_obj_a eq "pointcaptured") {
				$numcappers = $ev_properties_hash{numcappers};
				if ($g_debug > 1) {
					print "NumCappers = ".$numcappers."\n";
				}
				foreach ($i = 1; $i <= $numcappers; $i++) {
					# reward each player involved in capturing
					$player = $ev_properties_hash{"player".$i};
					if ($g_debug > 1) {
						print $i." -> ".$player."\n";
					}
					#$position = $ev_properties_hash{"position".$i};
					my $playerinfo = &getPlayerInfo($player, 1);
					if ($playerinfo) {
						$ev_status = &doEvent_PlayerAction(
							$playerinfo->{"userid"},
							$playerinfo->{"uniqueid"},
							$ev_obj_a,
							"",
							"",
							"",
							&getProperties($ev_properties)
						);
					}
				}
			}
 			if ($ev_obj_a eq "captured_loc") {
			#	$flag_name = $ev_properties_hash{flagname};
				$player_a  = $ev_properties_hash{player_a};
				$player_b  = $ev_properties_hash{player_b};
  			  
				my $playerinfo_a = &getPlayerInfo($player_a, 1);
				if ($playerinfo_a) {
					$ev_status = &doEvent_PlayerAction(
						$playerinfo_a->{"userid"},
						$playerinfo_a->{"uniqueid"},
						$ev_obj_a,
						"",
						"",
						"",
						&getProperties($ev_properties)
					);
				}

				my $playerinfo_b = &getPlayerInfo($player_b, 1);
				if ($playerinfo_b) {
					$ev_status = &doEvent_PlayerAction(
						$playerinfo_b->{"userid"},
						$playerinfo_b->{"uniqueid"},
						$ev_obj_a,
						"",
						"",
						"",
						&getProperties($ev_properties)
					);
				}
			}  
			
			if (like($ev_verb, "triggered")) {
				if ($ev_obj_a ne "captured_loc") {
					$ev_type = 12;
					$ev_status = &doEvent_TeamAction(
						$ev_team,
						$ev_obj_a,
						&getProperties($ev_properties)
					);
				}
			} elsif (like($ev_verb, "triggered a")) {
				$ev_type = 12;
				$ev_status = &doEvent_TeamAction(
					$ev_team,
					$ev_obj_a
				);
			}
		} elsif ($s_output =~ /^(Rcon|Bad Rcon): "rcon [^"]+"([^"]+)"\s+(.+)" from "([0-9\.]+?):(\d+?)"(.*)$/) {
			# Prototype: verb: "rcon ?..."obj_a" obj_b" from "obj_c"[properties]
			# Matches:
		    # 20. HL1 a) Rcon; b) Bad Rcon
			
			$ev_verb   = $1;
			$ev_obj_a  = $2; # password
			$ev_obj_b  = $3; # command
			$ev_obj_c  = $4; # ip
			$ev_obj_d  = $5; # port
			$ev_properties = $6;
			%ev_properties = &getProperties($ev_properties);
			if ($g_rcon_ignoreself == 0 || $ev_obj_c ne $s_ip) {
				$ev_obj_b = substr($ev_obj_b, 0, 255);
				if (like($ev_verb, "Rcon")) {
					$ev_type = 20;
					$ev_status = &doEvent_Rcon(
						"OK",
						$ev_obj_b,
						"",
						$ev_obj_c
					);
				} elsif (like($ev_verb, "Bad Rcon")) {
					$ev_type = 20;
					$ev_status = &doEvent_Rcon(
						"BAD",
						$ev_obj_b,
						$ev_obj_a,
						$ev_obj_c
					);
				}
			} else {
				$ev_status = "(IGNORED) Rcon from \"$ev_obj_a:$ev_obj_b\": \"$ev_obj_c\"";
			}
		} elsif ($s_output =~ /^rcon from "(.+?):(.+?)": (?:command "(.*)".*|(Bad) Password)$/) {
			# Prototype: verb: "rcon ?..."obj_a" obj_b" from "obj_c"[properties]
			# Matches:
		    # 20. a) Rcon;
			
			$ev_obj_a  = $1; # ip
			$ev_obj_b  = $2; # port
			$ev_obj_c  = $3; # command
			$ev_isbad  = $4; # if bad, "Bad"
			if ($g_rcon_ignoreself == 0 || $ev_obj_a ne $s_ip) {
				if ($ev_isbad ne "Bad") {
					$ev_type = 20;
					@cmds = split(/;/,$ev_obj_c);
					foreach(@cmds)
					{
						$ev_status = &doEvent_Rcon(
							"OK",
							substr($_, 0, 255),
							"",
							$ev_obj_a
						);
					}
				} else {
					$ev_type = 20;
					$ev_status = &doEvent_Rcon(
						"BAD",
						"",
						"",
						$ev_obj_a
					);
				}
			} else {
				$ev_status = "(IGNORED) Rcon from \"$ev_obj_a:$ev_obj_b\": \"$ev_obj_c\"";
			}
		} elsif ($s_output =~ /^\[(.+)\.(smx|amxx)\]\s*(.+)$/i) {
			# Prototype: Cmd:[SM] obj_a
			# Matches:
		    # Admin Mod messages

			my $ev_plugin = $1;
			my $ev_adminmod = $2;
			$ev_obj_a  = $3;

			# KTP: match boundaries from KTPMatchHandler arrive in both shapes; one
			# dispatcher serves both so the two cannot drift apart.
			if ($ev_obj_a =~ /^(KTP_MATCH_START|KTP_MATCH_END|KTP_HALF_END)\s+(.*)$/) {
				my $ktp_boundary = $1;
				$ev_properties = $2;
				%ev_properties = &getProperties($ev_properties);
				($ev_type, $ev_status) = ktpDispatchMatchBoundary($ktp_boundary, \%ev_properties);
			} else {
				# Default: Treat as admin message
				$ev_type = 500;
				$ev_status = &doEvent_Admin(
					(($ev_adminmod eq "smx")?"Sourcemod":"AMXX")." ($ev_plugin)",
					substr($ev_obj_a, 0, 255)
				);
			}
		} elsif ($s_output =~ /^([^"\(]+) "([^"]+)"(.*)$/) {
			# Prototype: verb "obj_a"[properties]
			# Matches:
			# 13. World Objectives/Actions
			# 19. a) Loading map; b) Started map
			# 21. Server Name
			
			$ev_verb   = $1;
			$ev_obj_a  = $2;
			$ev_properties = $3;
			%ev_properties = &getProperties($ev_properties);
			
			if (like($ev_verb, "World triggered")) {
				$ev_type = 13;
				if ($ev_obj_a eq "killlocation") {
					$ev_status = &doEvent_Kill_Loc(
						%ev_properties
					);
				} else {
					$ev_status = &doEvent_WorldAction(
						$ev_obj_a
					);
					if ($ev_obj_a eq "Round_Win" || $ev_obj_a eq "Mini_Round_Win") {
						$ev_team = $ev_properties{"winner"};
						$ev_status = &doEvent_TeamAction(
						$ev_team,
						$ev_obj_a
						);
					}
				}
			} elsif (like($ev_verb, "Loading map")) {
				$ev_type = 19;
				$ev_status = &doEvent_ChangeMap(
					"loading",
					$ev_obj_a
				);
			} elsif (like($ev_verb, "Started map")) {
				$ev_type = 19;
				$ev_status = &doEvent_ChangeMap(
					"started",
					$ev_obj_a
				);
			}
		} elsif ($s_output =~ /^(KTP_MATCH_START|KTP_MATCH_END|KTP_HALF_END)\s+(.*)$/) {
			my $ktp_boundary = $1;
			$ev_properties = $2;
			%ev_properties = &getProperties($ev_properties);
			($ev_type, $ev_status) = ktpDispatchMatchBoundary($ktp_boundary, \%ev_properties);
		} elsif ($s_output =~ /^KTP_ROUND_FREEZE\s+(.*)$/) {
			# KTP: Round freeze event - pause match_id tagging
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 603;  # KTP event type
			if (defined($g_ktpMatchContext{$s_addr})) {
				$g_ktpMatchContext{$s_addr}{round_live} = 0;
				ktpNoteRoundMark($s_addr, $g_ktpMatchContext{$s_addr}, $ev_remotetime, 0);
				&printEvent("KTP_DEBUG", "KTP_ROUND_FREEZE: match=$g_ktpMatchContext{$s_addr}{match_id}", 1);
			}
		} elsif ($s_output =~ /^KTP_ROUND_LIVE\s+(.*)$/) {
			# KTP: Round live event - resume match_id tagging
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 604;  # KTP event type
			if (defined($g_ktpMatchContext{$s_addr})) {
				$g_ktpMatchContext{$s_addr}{round_live} = 1;
				ktpNoteRoundMark($s_addr, $g_ktpMatchContext{$s_addr}, $ev_remotetime, 1);
				&printEvent("KTP_DEBUG", "KTP_ROUND_LIVE: match=$g_ktpMatchContext{$s_addr}{match_id}", 1);
			}
		} elsif ($s_output =~ /^KTP_CAPTURE_MANIFEST\s+(.*)$/) {
			$ev_properties = $1;
			$ev_type = 612;
			my ($manifest, $envelope_error) =
				ktpParseCaptureMarkerEnvelope("manifest", $ev_properties);
			if ($envelope_error ne "") {
				$ev_status = "Capture manifest dropped: $envelope_error";
			} else {
				%ev_properties = %{$manifest};
				# A replacement contract cannot inherit the previous contract's
				# authority while it is being validated or persisted. Exact accepted
				# replay is the sole exception and is identified canonically rather
				# than by receipt-time or producer sequence alone.
				ktpRevokeReplacedCaptureManifest(\%ev_properties);
				$ev_status = &doEvent_KTPCaptureManifest(\%ev_properties);
				if (defined($ev_status) && $ev_status =~ /recorded/i &&
					ktpAuthorizeCaptureManifest(\%ev_properties)) {
					ktpObserveCaptureMarker("manifest", \%ev_properties);
				}
			}
		} elsif ($s_output =~ /^KTP_CAPTURE_HEALTH\s+(.*)$/) {
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 613;
			ktpObserveCaptureMarker("health", \%ev_properties);
			$ev_status = &doEvent_KTPCaptureHealth(\%ev_properties);
			# KTP: health fires once per event type at every half boundary --
			# a convenient, guaranteed-to-occur point to flush any partial
			# batch rather than let it wait on the size threshold alone.
			flushShotEvents();
			flushShotMissEvents();
			flushPositionEvents();
		} elsif ($s_output =~ /^KTP_OBJECTIVE_ATTEMPT\s+(.*)$/) {
			# Bare producer marker, although its delivery may have been delayed by
			# the AMXX buffer. Attribution therefore uses only producer clocks and
			# the persisted match interval, never daemon receipt-time context.
			$ev_properties = $1;
			$ev_type = 614;
			my ($objective, $envelope_error) =
				ktpParseCaptureMarkerEnvelope("objective_attempt", $ev_properties);
			if ($envelope_error ne "") {
				$ev_status = "Objective attempt dropped: $envelope_error";
			} else {
				%ev_properties = %{$objective};
				my $payload_error = ktpValidateObjectiveAttemptPayload(\%ev_properties);
				if ($payload_error ne "") {
					$ev_status = "Objective attempt dropped: $payload_error";
					ktpRejectUnobservedCaptureMarker(
						"objective_attempt", \%ev_properties, 0, $ev_status)
						if (ktpCaptureManifestAuthorizes(
							\%ev_properties, "objective_attempt"));
				} elsif (!ktpCaptureManifestAuthorizes(
						\%ev_properties, "objective_attempt")) {
					$ev_status = "Objective attempt dropped: no accepted schema-22+ manifest";
				} else {
					ktpObserveCaptureMarker("objective_attempt", \%ev_properties);
					$ev_status = &doEvent_KTPObjectiveAttempt(\%ev_properties);
					ktpRejectCaptureMarker(
						"objective_attempt", \%ev_properties,
						$ev_properties{"_ktp_correlation_failure"} ? 1 : 0,
						$ev_status)
						if (!defined($ev_status) ||
							$ev_status =~ /(?:dropped|failed|rejected)/i);
				}
			}
		} elsif ($s_output =~ /^KTP_GRENADE_ENTITY\s+(.*)$/) {
			# This is an entity lifecycle marker. "removed" is intentionally not
			# called detonation/explosion: the producer has no honest removal cause.
			$ev_properties = $1;
			$ev_type = 615;
			my ($grenade, $envelope_error) =
				ktpParseCaptureMarkerEnvelope("grenade_entity", $ev_properties);
			if ($envelope_error ne "") {
				$ev_status = "Grenade entity dropped: $envelope_error";
			} else {
				%ev_properties = %{$grenade};
				my $payload_error = ktpValidateGrenadeEntityPayload(\%ev_properties);
				if ($payload_error ne "") {
					$ev_status = "Grenade entity dropped: $payload_error";
					ktpRejectUnobservedCaptureMarker(
						"grenade_entity", \%ev_properties, 0, $ev_status)
						if (ktpCaptureManifestAuthorizes(
							\%ev_properties, "grenade_entity"));
				} elsif (!ktpCaptureManifestAuthorizes(
						\%ev_properties, "grenade_entity")) {
					$ev_status = "Grenade entity dropped: no accepted schema-22+ manifest";
				} else {
					# Full marker validation and manifest authorization deliberately
					# precede durable owner lookup. Only a valid producer fact can
					# become an identity-correlation failure in capture health.
					ktpObserveCaptureMarker("grenade_entity", \%ev_properties);
					my $owner_identity =
						ktpParsePlayerIdentity($ev_properties{"owner"});
					my $owner_player_id =
						ktpResolvePlayerIdentity($owner_identity);
					if (!$owner_identity || !$owner_player_id) {
						$ev_status = "Grenade entity dropped: owner identity unresolved";
						&printEvent("KTP_GRENADE_ENTITY_DROP", $ev_status, 1, 1);
						ktpRejectCaptureMarker("grenade_entity", \%ev_properties, 1, $ev_status);
					} else {
						$ev_status = &doEvent_KTPGrenadeEntity(
							\%ev_properties, $owner_player_id,
							$owner_identity->{"userid"});
						ktpRejectCaptureMarker(
							"grenade_entity", \%ev_properties,
							$ev_properties{"_ktp_correlation_failure"} ? 1 : 0,
							$ev_status)
							if (!defined($ev_status) ||
								$ev_status =~ /(?:dropped|failed|rejected)/i);
					}
				}
			}
		} elsif ($s_output =~ /^KTP_FLAG_POSITION\s+(.*)$/) {
			# KTP: static per-flag position from ktp_stats_capture.inc,
			# fired once per map load (controlpoints_init) -- a bare marker,
			# no player string, same shape as KTP_MATCH_START.
			# Prototype: KTP_FLAG_POSITION (map "xxx") (flag_index "0")
			#   (flag_name "xxx") (x "1234") (y "-567")
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 607;  # KTP event type
			ktpObserveCaptureMarker("flag_position", \%ev_properties);
			$ev_status = &doEvent_KTPFlagPosition(
				$ev_properties{"map"},
				$ev_properties{"flag_index"},
				$ev_properties{"flag_name"},
				$ev_properties{"x"},
				$ev_properties{"y"},
				$ev_properties{"matchid"},
				$ev_properties{"half"},
				$ev_properties{"sequence"},
				$ev_properties{"event_epoch"},
				$ev_properties{"default_owner"},
				$ev_properties{"points_for_cap"},
				$ev_properties{"team_points"},
				$ev_properties{"timetocap"},
				$ev_properties{"identity_resolved"}
			);
			ktpRejectCaptureMarker("flag_position", \%ev_properties, 0, $ev_status)
				if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
		} elsif ($s_output =~ /^KTP_FLAG_STATE\s+(.*)$/) {
			# KTP: compact objective-ownership timeline. The plugin emits one
			# baseline per flag when match context becomes available, then only
			# owner changes. Positions are joined to the resulting intervals by
			# the analytics layer; no per-player data is present in this marker.
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 610;  # KTP flag-state marker
			ktpObserveCaptureMarker("flag_state", \%ev_properties);
			$ev_status = &doEvent_KTPFlagState(
				$ev_properties{"map"},
				$ev_properties{"flag_index"},
				$ev_properties{"flag_name"},
				$ev_properties{"owner"},
				$ev_properties{"initial"},
				$ev_properties{"game_time"},
				$ev_properties{"matchid"},
				$ev_properties{"half"},
				$ev_properties{"sequence"},
				$ev_properties{"event_epoch"},
				$ev_properties{"round_time_left"}
			);
			ktpRejectCaptureMarker("flag_state", \%ev_properties, 0, $ev_status)
				if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
		} elsif ($s_output =~ /^KTP_SCORE_EVENT\s+(.*)$/) {
			# KTP wave 2 (§3.2): the engine's own score attribution per player,
			# with the control point that triggered it when the producer could
			# resolve DLL index space (flag_index -1 otherwise, dll_index kept).
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 616;  # KTP score-event marker
			ktpObserveCaptureMarker("score", \%ev_properties);
			$ev_status = &doEvent_KTPScoreEvent(\%ev_properties);
			ktpRejectCaptureMarker("score", \%ev_properties,
				$ev_properties{"_ktp_correlation_failure"} ? 1 : 0, $ev_status)
				if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
		} elsif ($s_output =~ /^KTP_PLAYER_STATE\s+(.*)$/) {
			# KTP wave 2 (§3.7): prone/unprone from the module forward and
			# deploy/undeploy edges from the producer's 0.5s poll.
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 617;  # KTP player-state marker
			ktpObserveCaptureMarker("player_state", \%ev_properties);
			$ev_status = &doEvent_KTPPlayerState(\%ev_properties);
			ktpRejectCaptureMarker("player_state", \%ev_properties,
				$ev_properties{"_ktp_correlation_failure"} ? 1 : 0, $ev_status)
				if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
		} elsif ($s_output =~ /^KTP_GRENADE_THROW\s+(.*)$/) {
			# KTP: the throw. The lifecycle tracker's "tracked" row is already the
			# burst (Detonate's own TraceLine), so throw -> tracked is flight time.
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 619;  # KTP grenade-throw marker
			ktpObserveCaptureMarker("grenade_throw", \%ev_properties);
			$ev_status = &doEvent_KTPGrenadeThrow(\%ev_properties);
			ktpRejectCaptureMarker("grenade_throw", \%ev_properties,
				$ev_properties{"_ktp_correlation_failure"} ? 1 : 0, $ev_status)
				if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
		} elsif ($s_output =~ /^KTP_DUEL\s+(.*)$/) {
			# KTP wave 2 (§3.5): per-(attacker, victim) dodx vstats delta for one
			# half, emitted in a burst at half close. No game_time on the wire.
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 618;  # KTP duel marker
			ktpObserveCaptureMarker("duel", \%ev_properties);
			$ev_status = &doEvent_KTPDuel(\%ev_properties);
			ktpRejectCaptureMarker("duel", \%ev_properties,
				$ev_properties{"_ktp_correlation_failure"} ? 1 : 0, $ev_status)
				if (!defined($ev_status) || $ev_status =~ /(?:dropped|failed)/i);
		} elsif ($s_output =~ /^KTP_CAPOUT_RECOVERY(_FAILED)?\s+(.*)$/) {
			my $outcome = defined($1) ? "failed" : "awarded";
			$ev_properties = $2;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 623;  # KTPScoreTracker capout recovery
			$ev_status = &doEvent_KTPCapoutRecovery($outcome, \%ev_properties);
		} elsif ($s_output =~ /^KTP_CP_CAPTURED\s+(.*)$/) {
			# KTPScoreTracker's ownership change. KTP_FLAG_STATE already stores every
			# change with the producer's clock, so a second copy would only disagree.
			$ev_properties = $1;
			%ev_properties = &getProperties($ev_properties);
			$ev_type = 624;  # KTPScoreTracker line consumed, not stored
			$ev_status = "ScoreTracker CP capture not stored (ktp_flag_state_events has it): cp="
				.($ev_properties{"cp"} // "?")." owner=".($ev_properties{"old_owner"} // "?")
				."->".($ev_properties{"new_owner"} // "?");
		} elsif ($s_output =~ /^\[MANI_ADMIN_PLUGIN\]\s*(.+)$/) {
			# Prototype: [MANI_ADMIN_PLUGIN] obj_a
			# Matches:
		    # Mani-Admin-Plugin messages

			$ev_obj_a  = $1;
			$ev_type = 500;
			$ev_status = &doEvent_Admin(
				"Mani Admin Plugin",
				substr($ev_obj_a, 0, 255)
			);
		} elsif ($s_output =~ /^\[BeetlesMod\]\s*(.+)$/) {
			# Prototype: Cmd:[BeetlesMod] obj_a
			# Matches:
		    # Beetles Mod messages
			
			$ev_obj_a  = $1;
			$ev_type = 500;
			$ev_status = &doEvent_Admin(
				"Beetles Mod",
				substr($ev_obj_a, 0, 255)
			);
		} elsif ($s_output =~ /^\[ADMIN:(.+)\] ADMIN Command: \1 used command (.+)$/) {
			# Prototype: [ADMIN] obj_a
			# Matches:
		    # Admin Mod messages
			
			$ev_obj_a  = $1;
			$ev_obj_b  = $2;
			$ev_type = 500;
			$ev_status = &doEvent_Admin(
				"Admin Mod",
				substr($ev_obj_b, 0, 255),
				$ev_obj_a
			);
		} elsif ($g_servers{$s_addr}->{play_game} == DYSTOPIA()) {
				if ($s_output =~ /^weapon \{ steam_id: 'STEAM_\d+:(.+?)', weapon_id: (\d+), class: \d+, team: \d+, shots: \((\d+),(\d+)\), hits: \((\d+),(\d+)\), damage: \((\d+),(\d+)\), headshots: \((\d+),(\d+)\), kills: \(\d+,\d+\) \}$/ && $g_mode eq "Normal") {
			
				# Prototype: weapon { steam_id: 'STEAMID', weapon_id: X, class: X, team: X, shots: (X,X), hits: (X,X), damage: (X,X), headshots: (X,X), kills: (X,X) }
				# Matches:
				# 501. Statsme weaponstats (Dystopia)
		
				my $steamid = $1;
				my $weapon = $2;
				my $shots = $3 + $4;
				my $hits = $5 + $6;
				my $damage = $7 + $8;
				my $headshots = $9 + $10;
				my $kills = $11 + $12;
				
				$ev_type = 501;
				
				my $weapcode = $dysweaponcodes{$weapon};
				
				foreach $player (values(%g_players)) {
					if ($player->{uniqueid} eq $steamid) {
						$ev_status = &doEvent_Statsme(
							$player->{"userid"},
							$steamid,
							$weapcode,
							$shots,
							$hits,
							$headshots,
							$damage,
							$kills,
							0
						);
						last;
					}
				}
			} elsif ($s_output =~ /^(?:join|change)_class \{ steam_id: 'STEAM_\d+:(.+?)', .* (?:new_|)class: (\d+), .* \}$/ && $g_mode eq "Normal") {
				# Prototype: join_class { steam_id: 'STEAMID', team: X, class: Y, time: ZZZZZZZZZ }
				# Matches:
				#  6. Role Selection (Dystopia)
				
				my $steamid = $1;
				my $role = $2;
				$ev_type = 6;
				
				foreach $player (values(%g_players)) {
					if ($player->{uniqueid} eq $steamid) {
						$ev_status = &doEvent_RoleSelection(
							$player->{"userid"},
							$steamid,
							$role
						);
						last;
					}
				}
			} elsif ($s_output =~ /^objective \{ steam_id: 'STEAM_\d+:(.+?)', class: \d+, team: \d+, objective: '(.+?)', time: \d+ \}$/ && $g_mode eq "Normal") {
				# Prototype: objective { steam_id: 'STEAMID', class: X, team: X, objective: 'TEXT', time: X }
				# Matches:
				# 11. Player Action (Dystopia Objectives)
				
				my $steamid = $1;
				my $action = $2;
				foreach $player (values(%g_players)) {
					if ($player->{uniqueid} eq $steamid) {
						$ev_status = &doEvent_PlayerAction(
							$player->{"userid"},
							$steamid,
							$action
						);
						last;
					}
				}
			}
		}

		if ($ev_type) {
			if ($g_debug > 2) {
				print <<EOT
					type   = "$ev_type"
					team   = "$ev_team"
					player = "$ev_player"
					verb   = "$ev_verb"
					obj_a  = "$ev_obj_a"
					obj_b  = "$ev_obj_b"
					obj_c  = "$ev_obj_c"
					properties = "$ev_properties"
EOT
;
				while (my($key, $value) = each(%ev_properties)) {
					print "property: \"$key\" = \"$value\"\n";
				}
				
				while (my($key, $value) = each(%ev_player)) {
					print "player $key = \"$value\"\n";
				}
			}
			
			if ($ev_status ne "") {
				&printEvent($ev_type, $ev_status);
			} else {
				&printEvent($ev_type, "BAD DATA: $s_output");
			}
		} elsif (($s_output =~ /^Banid: "(.+?(?:<.+?>)*)" was (?:kicked and )?banned "for ([0-9]+).00 minutes" by "Console"$/) ||
				($s_output =~ /^Banid: "(.+?(?:<.+?>)*)" was (?:kicked and )?banned "(permanently)" by "Console"$/)) {
			
			# Prototype: "player" verb[properties]
    		# Banid: huaaa<1804><STEAM_0:1:10769><>" was kicked and banned "permanently" by "Console"
			
			$ev_player  = $1;
			$ev_bantime = $2;
			my $playerinfo = &getPlayerInfo($ev_player, 1);

			if ($ev_bantime eq "5") {
				&printEvent("BAN", "Auto Ban - ignored");
			} elsif ($playerinfo) {
				if (($g_global_banning > 0) && ($g_servers{$s_addr}->{ignore_nextban}->{$playerinfo->{"uniqueid"}} == 1)) {
					delete($g_servers{$s_addr}->{ignore_nextban}->{$playerinfo->{"uniqueid"}});
					&printEvent("BAN", "Global Ban - ignored");
				} elsif (!$g_servers{$s_addr}->{ignore_nextban}->{$playerinfo->{"uniqueid"}}) {
					my $p_steamid  = $playerinfo->{"uniqueid"};
					my $player_obj = lookupPlayer($s_addr, $playerId, $p_steamid);
					&printEvent("BAN", "Steamid: ".$p_steamid);

					if ($player_obj) {
						$player_obj->{"is_banned"} = 1;
					}  
					if (($p_steamid ne "") && ($playerinfo->{"is_bot"} == 0) && ($playerinfo->{"userid"} > 0)) {
						if ($g_global_banning > 0) {
							if ($ev_bantime eq "permanently") {
								&printEvent("BAN", "Hide player!");
								&execNonQuery("UPDATE hlstats_Players SET hideranking=2 WHERE playerId IN (SELECT playerId FROM hlstats_PlayerUniqueIds WHERE uniqueId='".&quoteSQL($p_steamid)."')");
								$ev_bantime = 0;
							}
							my $pl_steamid  = $playerinfo->{"plain_uniqueid"};
							while (my($addr, $server) = each(%g_servers)) {
								if ($addr ne $s_addr) {
									&printEvent("BAN", "Global banning on ".$addr);
									$server->{ignore_nextban}->{$p_steamid} = 1;
									$server->dorcon("banid ".$ev_bantime." $pl_steamid");
									$server->dorcon("writeid");
								}  
							}
						} 
					}  
				}  
			} else {
				&printEvent("BAN", "No playerinfo");
			}
			&printEvent("BAN", $s_output);
		} else {
			# Unrecognized event
			# HELLRAISER
			if ($g_debug > 1) {
				&printEvent(999, "UNRECOGNIZED: " . $s_output);
			}
		}
		
		if (!$g_stdin && defined($g_servers{$s_addr}) && $ev_daemontime > $g_servers{$s_addr}->{next_plyr_flush}) {
			&printEvent("MYSQL", "Flushing player updates to database...",1);
			if ($g_servers{$s_addr}->{"srv_players"}) {
				while ( my($pl, $player) = each(%{$g_servers{$s_addr}->{"srv_players"}}) ) {
					if ($player->{needsupdate}) {
						$player->flushDB();
					}
				}
			}
			&printEvent("MYSQL", "Flushing player updates to database is complete.",1);
			
			$g_servers{$s_addr}->{next_plyr_flush} = $ev_daemontime + 15+int(rand(15));
		}

		if (($g_stdin == 0) && defined($g_servers{$s_addr})) {
			$s_lines = $g_servers{$s_addr}->{lines};
			# get ping from players
			if ($s_lines % 1000 == 0) {
				$g_servers{$s_addr}->update_players_pings();
			}

			if ($g_servers{$s_addr}->{show_stats} == 1) {
				# show stats
				if ($s_lines % 2500 == 40) {
					$g_servers{$s_addr}->dostats();
				}
			}
		
			if ($s_lines > 500000)	{
				$g_servers{$s_addr}->set("lines", 0);	
			}  else	{
				$g_servers{$s_addr}->increment("lines");	
			} 
		}
	} else {
		$s_addr = "";
	}
	} # end per-packet for loop

	ktpFlushResendRequests() if (!$g_stdin);
	ktpRetryPendingFragMarkers(time()) if (!$g_stdin);

	while( my($server) = each(%g_servers))
	{	
		if($g_servers{$server}->{next_timeout}<$ev_daemontime)
		{
			#print "checking $ev_unixtime\n";
			# Clean up
			# look
			if($g_servers{$server}->{"srv_players"})
			{
				my %players_temp=%{$g_servers{$server}->{"srv_players"}};
				while ( my($pl, $player) = each(%players_temp) ) {
					my $timeout = 250; # 250;
					if ($g_mode eq "LAN")  {
						$timeout = $timeout * 2;
					}
					my $userid = $player->{userid};
					my $uniqueid = $player->{uniqueid};
					if ( ($ev_daemontime - $player->{timestamp}) > $timeout ) {
						#printf("%s - %s %s\n",$server, $player->{userid}, $player->{uniqueid});
						# we delete any player who is inactive for over $timeout sec
						# - they probably disconnected silently somehow.
						if (($player->{is_bot} == 0) || ($g_stdin)) {
							&printEvent(400, "Auto-disconnecting " . $player->getInfoString() ." for idling (" . ($ev_daemontime - $player->{timestamp}) . " sec) on server (".$server.")");
							removePlayer($server, $userid, $uniqueid);
						}
					}
				}
			}
			$g_servers{$server}->{next_timeout}=$ev_daemontime+30+rand(30);
		}
		
		if ($ev_daemontime > $g_servers{$server}->{next_flush}
			&& $g_servers{$server}->{needsupdate}
			)
		{
			$g_servers{$server}->flushDB();
			$g_servers{$server}->{next_flush} = $ev_daemontime + 20;
		}
	}

	while ( my($pl, $player) = each(%g_preconnect) ) {
		my $timeout = 600;
		if ( ($ev_daemontime - $player->{"timestamp"}) > $timeout ) {
			&printEvent(401, "Clearing pre-connect entry with key ".$pl);
			delete($g_preconnect{$pl});
		}
	}
	
	if ($g_stdin == 0) {
		# Track the Trend
		if ($g_track_stats_trend > 0) {
			track_hlstats_trend();
		}  
		while (my($addr, $server) = each(%g_servers)) {
			if (defined($server)) {
				$server->track_server_load();
			}
		}
		
		while( my($table) = each(%g_eventtable_data))
		{
			if ($g_eventtable_data{$table}{lastflush} + 30 < $ev_daemontime)
			{
				flushEventTable($table);
			}
		}

		# Same 30s gate as the event tables above. Ungated, this pass runs on
		# nearly every outer-loop iteration during a live match, which is the
		# per-frag UPDATE pattern the accumulators exist to batch away.
		# Shutdown and pre-aggregation call flushAccumulators() directly and
		# must stay ungated.
		if ($g_accum_lastflush + 30 < $ev_daemontime)
		{
			flushAccumulators();
			$g_accum_lastflush = $ev_daemontime;
			ktpExpireIdleMatchContexts(time());
		}

		if ($g_ktp_lastunaggregated + $KTP_UNAGGREGATED_CHECK_INTERVAL < $ev_daemontime)
		{
			$g_ktp_lastunaggregated = $ev_daemontime;
			ktpReportUnaggregatedMatches();
		}

		# Write-path health, checked every 5 minutes and printed only when a
		# counter moved: the counters never fall, so printing while non-zero
		# would repeat one old failure for the life of the process.
		if ($g_ktp_lasthealth + 300 < $ev_daemontime)
		{
			$g_ktp_lasthealth = $ev_daemontime;
			my $unresolved = scalar(keys %g_ktpUnresolvedActions);
			my $restarts = 0;
			$restarts += $_ for (values %g_ktpSequenceRestarts);
			my $health = "sql_failed=$g_sql_error_count sql_retried=$g_sql_retry_count " .
				"unresolved_actions=$unresolved " .
				"unaggregated_matches=$g_ktp_unaggregated_count " .
				"damage_seq_restarts=".($g_ktpSequenceRestarts{damage} || 0)." " .
				"shot_seq_restarts=".($g_ktpSequenceRestarts{shot} || 0)." " .
				"shot_miss_seq_restarts=".($g_ktpSequenceRestarts{shot_miss} || 0);
			if (($g_sql_error_count || $g_sql_retry_count || $unresolved ||
				$g_ktp_unaggregated_count || $restarts) &&
				$health ne $g_ktp_last_health_line)
			{
				$g_ktp_last_health_line = $health;
				&printEvent("KTP_HEALTH", $health, 1);
			}
		}

		if ($timeout > 0 && $timeout % 60 == 0) {
			while (my($map_addr, $map_server) = each(%g_servers)) {
				if (defined($map_server) && $map_server->{map} eq "") {
					$map_server->get_map();
				}
			}
		}
	}  
	
	$c++;
	$c = 1 if ($c > 500000);
	$import_logs_count++ if ($g_stdin);
}

$end_time = time();
if ($g_stdin) {
	if ($import_logs_count > 0) {
		print "\n";
	}
	
	&flushAll(1);
	&execNonQuery("UPDATE hlstats_Players SET last_event=UNIX_TIMESTAMP();");
	&printEvent("IMPORT", "Import of log file complete. Scanned ".$import_logs_count." lines in ".($end_time-$start_time)." seconds", 1, 1);
}

#
# KTP: Map a KTPMatchHandler half string to the half column's numbering.
# "1st"/"1st half" -> 1, "2nd" -> 2, "OTn" -> 2+n. Both KTP_MATCH_START and
# KTP_HALF_END parse the same field, and this used to be copy-pasted in each —
# nothing kept the two copies in step if the numbering ever changed.
#
sub parseHalfNumber
{
	my ($half) = @_;

	return 1 if (!defined($half));
	return 1 if ($half =~ /^1/);
	return 2 if ($half =~ /^2/);
	return 2 + $1 if ($half =~ /^OT(\d+)/);
	return 1;
}

#
# KTP: Report an action the log carried but hlstats_Actions cannot resolve.
#
# The upstream handler skips such an event with no error, no counter and no log
# line. At the Philly 2026 LAN the actions table was never seeded, so every
# dod_control_point and dod_capture_area of the weekend was parsed, dropped, and
# never missed until the objective columns turned up empty afterwards.
#
# Warn on the first sighting of each distinct action and tally the rest, so a
# misconfiguration is loud once rather than either silent or unreadable.
#
sub ktpWarnUnresolvedAction
{
	my ($game, $action) = @_;
	return unless (defined($action) && $action ne "");
	$game = "?" unless defined($game);

	my $key = "$game/$action";
	if (!$g_ktpUnresolvedActions{$key}++) {
		# Deduped to one line per game/action for the process lifetime, so
		# being unconditional costs nothing, and every objective event for
		# this action is being discarded until someone sees it.
		&printAlarm("SQL_ERROR",
			"Unresolved action '$action' (game '$game') is NOT in hlstats_Actions -- " .
			"this event is being DISCARDED and will never reach the database. " .
			"Seed the actions table for this game.");
	}
}

#
# KTP: Warn if hlstats_Actions is empty for a game we are about to serve.
#
# Cheap to check once per game at discovery, and it turns a whole weekend of
# silently dropped objectives into one line at startup.
#
sub ktpAssertActionsSeeded
{
	my ($game) = @_;
	return unless defined($game);

	my $result = &doQuery("
		SELECT COUNT(*) FROM hlstats_Actions WHERE game = '" . &quoteSQL($game) . "'
	");
	if (!$result) {
		&printEvent("SQL_ERROR", "Could not check hlstats_Actions for game '$game'", 1);
		return;
	}
	my ($count) = $result->fetchrow_array;
	$result->finish;

	if (!$count) {
		# Once per game at discovery, and it is the only warning before a
		# season's objectives are parsed and silently thrown away.
		&printAlarm("SQL_ERROR",
			"hlstats_Actions has NO rows for game '$game'. Every objective event for " .
			"this game will be parsed and then discarded. Seed the actions table " .
			"before running a match.");
	} else {
		&printEvent("HLSTATSX", "Actions loaded for game '$game': $count", 1);
	}
}

# KTP: Columns the KTP write paths name, by table. The daemon builds its writes
# as strings, so a column the database lacks fails inside MySQL and the event is
# gone; a database built from sql/ktp_schema.sql still needs every migration.
# scripts/selftest-schema-columns.pl holds this list to the INSERTs and UPDATEs.
sub ktpWrittenSchemaColumns
{
	my %tables = (
		hlstats_Events_Frags => [qw(
			headshot k_prone v_prone k_scope v_scope k_clip k_ammo v_clip v_ammo
			is_last_flag_defense k_yaw k_pitch v_yaw v_pitch frag_context_recorded
			frag_context_certified causal_parent_life_sequence game_time event_epoch
			producer_match_id producer_half producer_sequence
		)],
		hlstats_Events_PlayerActions => [qw(
			contester_count time_remaining is_capout break_context_recorded
			producer_match_id producer_half producer_sequence producer_event_epoch
			producer_game_time flag_index flag_name break_victim_id
			break_incident_id
		)],
		ktp_aim_vis => [qw(
			server_id match_id half player_id map_name interval_ms samples_known
			samples_unpacked samples_unknown window_ms_sum window_ms_max
			recorder_live game_time event_epoch producer_sequence event_time
		)],
		ktp_assist_events => [qw(
			server_id match_id half map_name assister_id victim_id assister_pos_x
			assister_pos_y assister_pos_z victim_pos_x victim_pos_y victim_pos_z
			game_time event_epoch producer_sequence event_time
			causal_parent_life_sequence causal_parent_frag_sequence
		)],
		ktp_capout_recoveries => [qw(
			server_id match_id half half_source outcome team bonus old_score
			new_score cps elapsed map_name event_time
		)],
		ktp_capture_health => [qw(
			server_id match_id half event_type attempted enqueued dropped emitted
			daemon_received daemon_accepted daemon_rejected
			correlation_failure_count sequence_first sequence_last
			daemon_sequence_first daemon_sequence_last sequence_gap_count
			duplicate_or_reordered_count repaired_count rejection_reasons
			producer_sequence event_epoch event_time
		)],
		ktp_capture_manifests => [qw(
			server_id match_id half map_name producer producer_version
			schema_version capabilities position_interval buffer_entries
			life_buffer_entries map_revision_algorithm map_revision_sha256
			sv_maxunlag producer_sequence event_epoch event_time
		)],
		ktp_damage_events => [qw(
			server_id match_id half attacker_id victim_id weapon damage
			damage_capped hitplace health_before health_after damage_applied
			producer_match_id producer_half producer_sequence game_time event_epoch
			event_time
		)],
		ktp_duel_stats => [qw(
			server_id match_id half map_name attacker_id attacker_userid victim_id
			victim_userid kills deaths headshots teamkills shots hits damage
			bh_generic bh_head bh_chest bh_stomach bh_leftarm bh_rightarm bh_leftleg
			bh_rightleg event_epoch producer_sequence event_time
		)],
		ktp_flag_captures => [qw(
			server_id match_id half player_id team flag_name event_time
		)],
		ktp_flag_positions => [qw(
			server_id map_name flag_index flag_name origin_x origin_y default_owner
			points_for_cap team_points timetocap identity_resolved last_match_id
			last_half last_producer_sequence last_event_epoch
		)],
		ktp_flag_state_events => [qw(
			server_id match_id half map_name flag_index flag_name owner_team
			is_initial game_time round_time_left producer_sequence event_epoch
			event_time
		)],
		ktp_grenade_entity_events => [qw(
			server_id match_id half map_name entity_kind lifecycle_slot entindex
			serial weapon_id weapon_type owner_player_id owner_engine_userid pos_x
			pos_y pos_z game_time event_epoch producer_sequence event_time
		)],
		ktp_grenade_throw_events => [qw(
			server_id match_id half map_name player_id engine_userid weapon_id
			weapon_type pos_x pos_y pos_z yaw pitch game_time event_epoch
			producer_sequence event_time
		)],
		ktp_life_events => [qw(
			server_id match_id half map_name player_id player_slot engine_userid
			boundary_kind reason team player_class round_live shots shots_hitscan
			first_shot_delay game_time event_epoch producer_sequence event_time
		)],
		ktp_match_players => [qw(
			match_id player_id steam_id player_name team joined_at
		)],
		ktp_match_stats => [qw(
			match_id player_id half score kills deaths headshots team_kills suicides
			damage
		)],
		ktp_matches => [qw(
			match_id server_id map_name half match_type start_time end_time
			end_status
		)],
		ktp_move_census => [qw(
			server_id match_id half player_id map_name window_ms buckets
			bucket_width taps taps_ground taps_air ground_ms_standing
			ground_ms_ducked air_ms_ducked stam_tap_sum stam_tap_min steps_ground
			steps_ladder sounds_water pmove_sounds step_timer_fires steps_ducked
			ground_ms_ducked_silent air_ms_standing game_time event_epoch
			producer_sequence event_time
		)],
		ktp_objective_attempt_events => [qw(
			server_id match_id half map_name attempt_id event_kind lifecycle_slot
			flag_index flag_name capturing_team owner_before allies_in_zone
			axis_in_zone stop_reason progress peak_progress timetocap
			round_time_left game_time event_epoch producer_sequence event_time
		)],
		ktp_player_state_events => [qw(
			server_id match_id half map_name player_id engine_userid kind
			player_class pos_x pos_y pos_z yaw game_time event_epoch
			producer_sequence event_time
		)],
		ktp_position_samples => [qw(
			server_id match_id half player_id team pos_x pos_y pos_z is_alive
			is_spectator map_revision_sha256 game_time producer_sequence event_epoch
			event_time
		)],
		ktp_score_events => [qw(
			server_id match_id half map_name player_id engine_userid delta total
			flag_index dll_index flag_name identity_resolved round_time_left
			game_time event_epoch producer_sequence event_time
		)],
		ktp_shot_events => [qw(
			server_id match_id half player_id weapon_id pos_x pos_y pos_z yaw pitch
			prone map_name game_time event_epoch producer_sequence event_time
			tgt_player_id tgt_health tgt_dead tgt_team shooter_team shot_ping
			shot_loss cmd_traces trace_frac trace_flags trace_start_off
			cmd_all_traces net_lerp net_dropped net_backup net_cmds shooter_flags
			shooter_punch_pitch shooter_punch_yaw shooter_speed shooter_stamina
			hitgroup rw_flags rw_depth rw_want tgt_shift frame_gap
		)],
		ktp_shot_miss_events => [qw(
			server_id match_id half player_id weapon_id shot_sequence cmd_traces_any
			trace_frac trace_flags trace_ent trace_weapon_id ray_start_x ray_start_y
			ray_start_z ray_aim_x ray_aim_y ray_aim_z ray_end_x ray_end_y ray_end_z
			game_time event_epoch producer_sequence event_time
		)],
		ktp_team_membership_events => [qw(
			server_id match_id half map_name player_id engine_userid team old_team
			game_time event_epoch producer_sequence event_time
		)],
	);
	for my $table (keys %g_eventTables) {
		push @{$tables{"hlstats_Events_$table"}},
			qw(eventTime serverId map match_id), @{$g_eventTables{$table}};
	}
	return \%tables;
}

# KTP: One read at startup, one alarm per missing column (or per missing table).
# It never stops the daemon: an older HLstats.plib dies on a failed read, hence
# the eval, and a schema gap is a reason to look, not a reason to drop all ingest.
sub ktpCheckWrittenSchema
{
	my $expected = ktpWrittenSchemaColumns();
	my $in = join(", ", map { "'".&quoteSQL($_)."'" } sort keys %{$expected});
	my $result = eval {
		&doQuery("
			SELECT /*+ MAX_EXECUTION_TIME(10000) */ TABLE_NAME, COLUMN_NAME
			FROM information_schema.COLUMNS
			WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME IN ($in)
		");
	};
	if (!$result) {
		# A library that dies on a failed read never reached its own counter.
		$g_sql_error_count++ if ($@);
		&printAlarm("KTP_SCHEMA_UNCHECKED",
			"could not read the column list, so this build's writes were not checked against "
			."the schema".($@ ? ": $@" : ""));
		return -1;
	}
	my %have;
	while (my ($table, $column) = $result->fetchrow_array) {
		$have{lc($table)}{lc($column)} = 1;
	}
	$result->finish;
	if (!%have) {
		&printAlarm("KTP_SCHEMA_UNCHECKED",
			"information_schema shows none of the ".scalar(keys %{$expected})." tables this "
			."build writes; wrong database, or the account cannot see them");
		return -1;
	}
	my $missing = 0;
	for my $table (sort keys %{$expected}) {
		my @cols = do { my %seen; grep { !$seen{$_}++ } @{$expected->{$table}} };
		if (!$have{lc($table)}) {
			$missing += scalar(@cols);
			&printAlarm("KTP_SCHEMA_MISSING",
				"table $table does not exist; every write to it (".scalar(@cols)
				." columns) will fail and the events are lost. Apply its migration.");
			next;
		}
		for my $column (@cols) {
			next if ($have{lc($table)}{lc($column)});
			$missing++;
			&printAlarm("KTP_SCHEMA_MISSING",
				"column $table.$column does not exist; writes naming it will fail and the "
				."events are lost. Apply the migration that adds it.");
		}
	}
	&printEvent("HLSTATSX", "Schema check: ".scalar(keys %{$expected})." tables, "
		.($missing ? "$missing column(s) missing" : "every written column present"), 1);
	return $missing;
}

# BEGIN KTP SIDE-EFFECT-FREE PLAYER IDENTITY
# Buffered control-plane markers may arrive after a reconnect reused the same
# Steam id with a new engine userid. getPlayerInfo(create=0) is not read-only:
# it disconnects that newer object when userids differ. Parse and resolve these
# identities without touching the live player hash.
sub ktpParsePlayerIdentity
{
	my ($player) = @_;
	return undef
		if (!defined($player) ||
			$player !~ /^(.*?)<(\d+)><([^<>]*)><([^<>]*)>(?:<([^<>]*)>)?.*$/);

	my ($name, $userid, $uniqueid, $team, $role) = ($1, $2, $3, $4, $5);
	return undef if ($uniqueid eq "Console" && $team eq "Console");

	$uniqueid =~ s!\[U:1:(\d+)\]!'STEAM_0:'.($1 % 2).':'.int($1 / 2)!eg;
	$uniqueid =~ s/^STEAM_[0-9]+?\://;
	my $bot = botidcheck($uniqueid);

	if ($g_mode eq "NameTrack") {
		$uniqueid = $name;
	} elsif ($bot) {
		my $md5 = Digest::MD5->new;
		$md5->add($name);
		$md5->add($s_addr);
		$uniqueid = "BOT:" . $md5->hexdigest;
	} elsif ($g_mode eq "LAN") {
		# Normal getPlayerInfo recovers a LAN identity through mutable connection
		# state/IP caches. A delayed marker must not consult or modify those caches.
		return undef;
	}

	return undef
		if ($uniqueid eq "" || $uniqueid eq "UNKNOWN" ||
			$uniqueid eq "STEAM_ID_PENDING" || $uniqueid eq "STEAM_ID_LAN" ||
			$uniqueid eq "VALVE_ID_PENDING" || $uniqueid eq "VALVE_ID_LAN");

	return {
		name => $name,
		userid => $userid,
		uniqueid => $uniqueid,
		team => $team,
		role => $role,
		is_bot => $bot,
	};
}

sub ktpResolvePlayerIdentity
{
	my ($identity) = @_;
	return 0 if (!defined($identity));

	# Exact userid+uniqueid is safe. A different current userid for the same
	# uniqueid is deliberately ignored and the durable DB mapping is read.
	my $live = lookupPlayer($s_addr, $identity->{userid}, $identity->{uniqueid});
	return $live->{playerid} if ($live && $live->{playerid});
	return &getPlayerId($identity->{uniqueid});
}

sub ktpResolveShotTargetPlayerId
{
	# The shot stream carries its target as an engine userid. lookupPlayer
	# cannot be used: it keys on "$userid/$uniqueid" and the producer has no
	# uniqueid for a player who is not the actor. Scan the live set instead,
	# read-only, the same way ktpIdentityForGenericAction does.
	#
	# A userid is unique per connection, but a reconnect can briefly leave two
	# live objects carrying the same one. Refuse to guess in that case and
	# return undef: the column is NULLABLE, and a NULL is an honest "unknown
	# target" while a wrong player id silently credits one player's damage to
	# another and corrupts exactly the join this column exists to enable.
	my ($userid) = @_;
	return undef if (!defined($userid) || $userid !~ /^\d+$/ || int($userid) <= 0);

	my $players = $g_servers{$s_addr}->{srv_players};
	return undef if (!defined($players));

	my $found;
	foreach my $key (keys %{$players}) {
		my $live = $players->{$key};
		next if (!defined($live) || !defined($live->{playerid}) ||
			!defined($live->{userid}));
		next if (int($live->{userid}) != int($userid));
		return undef if (defined($found) && int($found) != int($live->{playerid}));
		$found = $live->{playerid};
	}

	return (defined($found) && int($found) > 0) ? int($found) : undef;
}

sub ktpIdentityForGenericAction
{
	my ($identity, $player_id) = @_;
	return undef if (!defined($identity) || !defined($player_id) || $player_id < 1);

	# Generic action handlers still accept engine userid + stable identity.  If
	# this buffered marker predates a reconnect, select the current tuple only
	# when both stable identity and durable player id agree.  Return a copy so
	# neither parsing nor dispatch can mutate the live reconnect object.
	my $players = $g_servers{$s_addr}->{srv_players};
	if (defined($players)) {
		foreach my $key (keys %{$players}) {
			my $live = $players->{$key};
			next if (!defined($live) || !defined($live->{playerid}) ||
				!defined($live->{uniqueid}) || !defined($live->{userid}));
			next if (int($live->{playerid}) != int($player_id) ||
				$live->{uniqueid} ne $identity->{uniqueid});
			my %resolved = %{$identity};
			$resolved{userid} = $live->{userid};
			return \%resolved;
		}
	}

	return { %{$identity} };
}
# END KTP SIDE-EFFECT-FREE PLAYER IDENTITY

# A buffered life marker can overtake the ordinary connect/kill line that
# creates its durable player row. Retain only the parsed immutable identity and
# producer payload, then retry before health reconciliation. Never call
# getPlayerInfo here: reconnect state must remain side-effect-free.
sub ktpQueuePendingLife
{
	my ($identity, $properties) = @_;
	return 0 if (!defined($identity) || !defined($properties));
	my $matchid = $properties->{matchid};
	my $half = $properties->{half};
	return 0 if (!defined($matchid) || !defined($half));
	my $key = join("\x1e", $s_addr, $matchid, int($half));
	my $total = 0;
	$total += scalar(@{$g_ktpPendingLife{$_}}) for keys %g_ktpPendingLife;
	if ($total >= 1024) {
		ktpRejectCaptureMarker("life", $properties, 0,
			"life retry queue full");
		&printEvent("KTP_LIFE_DROP", "Life retry queue full; match=$matchid half=$half", 1, 1);
		return 0;
	}
	push @{$g_ktpPendingLife{$key}}, {
		identity => { %{$identity} }, properties => { %{$properties} }
	};
	return 1;
}

sub ktpDrainPendingLife
{
	my ($matchid, $half, $final) = @_;
	my $key = join("\x1e", $s_addr, $matchid, int($half));
	return 0 if (!defined($g_ktpPendingLife{$key}));
	my @remaining;
	my $accepted = 0;
	for my $pending (@{$g_ktpPendingLife{$key}}) {
		my $identity = $pending->{identity};
		my $p = $pending->{properties};
		my $player_id = ktpResolvePlayerIdentity($identity);
		if ($player_id) {
			my $status = doEvent_KTPLifeBoundary(
				$player_id, $identity->{userid}, $p->{matchid}, $p->{half},
				$p->{kind}, $p->{reason}, $p->{team}, $p->{class}, $p->{slot},
				$p->{round_live}, $p->{game_time}, $p->{event_epoch}, $p->{sequence},
				$p->{shots}, $p->{shots_hitscan}, $p->{first_shot_delay});
			if (!defined($status) || $status =~ /(?:dropped|failed)/i) {
				ktpRejectCaptureMarker("life", $p, 0, $status);
			} else {
				$accepted++;
			}
		} elsif ($final) {
			ktpRejectCaptureMarker("life", $p, 0,
				"life boundary unresolved at health finalization");
			&printEvent("KTP_LIFE_DROP",
				"Life boundary unresolved at health finalization: ".$identity->{uniqueid},
				1, 1);
		} else {
			push @remaining, $pending;
		}
	}
	if (@remaining) {
		$g_ktpPendingLife{$key} = \@remaining;
	} else {
		delete $g_ktpPendingLife{$key};
	}
	return $accepted;
}

# Damage can race the ordinary identity-creation log in exactly the same way as
# a context-live life baseline. Keep immutable parsed identities and payloads,
# then retry at end-of-half health reconciliation without mutating reconnect
# state. The queue is bounded independently because damage is higher volume.
sub ktpQueuePendingDamage
{
	my ($attacker, $victim, $weapon, $properties) = @_;
	return 0 if (!defined($attacker) || !defined($victim) || !defined($properties));
	my ($matchid, $half) = ($properties->{matchid}, $properties->{half});
	return 0 if (!defined($matchid) || !defined($half));
	my $key = join("\x1e", $s_addr, $matchid, int($half));
	my $total = 0;
	$total += scalar(@{$g_ktpPendingDamage{$_}}) for keys %g_ktpPendingDamage;
	if ($total >= 4096) {
		ktpRejectCaptureMarker("damage", $properties, 0,
			"damage retry queue full");
		&printEvent("KTP_DAMAGE_DROP", "Damage retry queue full; match=$matchid half=$half", 1, 1);
		return 0;
	}
	push @{$g_ktpPendingDamage{$key}}, {
		attacker => { %{$attacker} }, victim => { %{$victim} },
		weapon => $weapon, properties => { %{$properties} }
	};
	return 1;
}

sub ktpDrainPendingDamage
{
	my ($matchid, $half) = @_;
	my $key = join("\x1e", $s_addr, $matchid, int($half));
	return 0 if (!defined($g_ktpPendingDamage{$key}));
	my $accepted = 0;
	for my $pending (@{$g_ktpPendingDamage{$key}}) {
		my $p = $pending->{properties};
		my $attacker_id = ktpResolvePlayerIdentity($pending->{attacker});
		my $victim_id = ktpResolvePlayerIdentity($pending->{victim});
		if ($attacker_id && $victim_id) {
			my $status = doEvent_KTPDamage(
				$attacker_id, $victim_id, $pending->{weapon},
				$p->{damage} // 0, $p->{damage_capped} // 0, $p->{hitplace} // 0,
				$p->{game_time} // 0, $p->{event_epoch}, $p->{matchid}, $p->{half},
				$p->{sequence}, $p->{health_before}, $p->{health_after}, $p->{damage_applied});
			if (!defined($status) || $status =~ /(?:dropped|failed)/i) {
				ktpRejectCaptureMarker("damage", $p, 0, $status);
			} else {
				$accepted++;
			}
		} else {
			ktpRejectCaptureMarker("damage", $p, 0,
				"damage identities unresolved at health finalization");
			&printEvent("KTP_DAMAGE_DROP", "Damage identities unresolved at health finalization", 1, 1);
		}
	}
	delete $g_ktpPendingDamage{$key};
	return $accepted;
}

# BEGIN KTP LIFE BOUNDARY VALIDATION
# Keep this validation pure: scripts/selftest-life-boundary.pl extracts and
# executes the shipped implementation directly, so the test cannot drift into
# a second, more-permissive copy of the contract.
sub ktpValidateLifeBoundaryPayload
{
	my ($matchid, $producer_half, $kind, $reason, $team, $player_class, $player_slot,
		$round_live, $game_time, $event_epoch) = @_;

	return "missing matchid"
		if (!defined($matchid) || $matchid eq "");
	return "invalid matchid"
		if (length($matchid) > 64 ||
			$matchid !~ /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$/);
	return "invalid producer half"
		if (!defined($producer_half) || $producer_half !~ /^\d+$/ ||
			$producer_half < 1 || $producer_half > 255);

	return "invalid boundary kind"
		if (!defined($kind) || $kind !~ /^(?:start|end)$/);
	return "invalid boundary reason"
		if (!defined($reason) || $reason !~ /^(?:spawn|context_live|death|disconnect)$/);
	return "invalid kind/reason pair"
		if (($kind eq "start" && $reason !~ /^(?:spawn|context_live)$/) ||
			($kind eq "end" && $reason !~ /^(?:death|disconnect)$/));

	return "invalid team"
		if (!defined($team) || $team !~ /^[0-2]$/);
	return "invalid round_live"
		if (defined($round_live) && $round_live ne "" && $round_live !~ /^[01]$/);
	return "invalid game_time"
		if (!defined($game_time) ||
			$game_time !~ /^(?:0|[1-9]\d{0,7})(?:\.\d{1,2})?$/);
	return "invalid event_epoch"
		if (!defined($event_epoch) || $event_epoch !~ /^[1-9]\d{0,18}$/);

	# Class and slot are useful correlation context, but nullable by schema so
	# a future/older emitter can omit them without losing the durable boundary.
	# If present, however, malformed values reject the whole marker rather than
	# being silently coerced into a plausible player state.
	return "invalid player class"
		if (defined($player_class) && $player_class ne "" &&
			($player_class !~ /^\d+$/ || $player_class > 255));
	return "invalid player slot"
		if (defined($player_slot) && $player_slot ne "" &&
			($player_slot !~ /^\d+$/ || $player_slot < 1 || $player_slot > 32));

	return "";
}

sub ktpValidateProducerEventClock
{
	my ($matchid, $producer_half, $game_time, $event_epoch) = @_;
	return "invalid matchid"
		if (!defined($matchid) || length($matchid) > 64 ||
			$matchid !~ /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$/);
	return "invalid producer half"
		if (!defined($producer_half) || $producer_half !~ /^\d+$/ ||
			$producer_half < 1 || $producer_half > 255);
	return "invalid game_time"
		if (!defined($game_time) ||
			$game_time !~ /^(?:0|[1-9]\d{0,7})(?:\.\d{1,2})?$/);
	return "invalid event_epoch"
		if (!defined($event_epoch) || $event_epoch !~ /^[1-9]\d{0,18}$/);
	return "";
}
# END KTP LIFE BOUNDARY VALIDATION

# BEGIN KTP LIFE BOUNDARY CONTEXT
sub ktpResolveProducerEventContext
{
	my ($explicit_matchid, $explicit_half, $event_epoch) = @_;

	return (undef, undef, "server context unavailable", undef)
		if (!defined($g_servers{$s_addr}) ||
			!defined($g_servers{$s_addr}->{'id'}));
	return (undef, undef, "invalid producer context key", undef)
		if (!defined($explicit_matchid) || length($explicit_matchid) > 64 ||
			$explicit_matchid !~ /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$/ ||
			!defined($explicit_half) || $explicit_half !~ /^\d+$/ ||
			$explicit_half < 1 || $explicit_half > 255 ||
			!defined($event_epoch) || $event_epoch !~ /^[1-9]\d{0,18}$/);

	# Receipt-time daemon memory is deliberately irrelevant: buffered UDP lines
	# can arrive in a later half. Resolve the producer's exact match+half+clock
	# against the persisted interval that contained the event. The DB collation
	# is case-insensitive, so compare returned ids byte-for-byte in Perl.
	my $server_id = $g_servers{$s_addr}->{'id'};
	my $cache_key = join("\x1e", int($server_id), $explicit_matchid,
		int($explicit_half));
	if (defined($g_ktpProducerContextCache{$cache_key})) {
		my $cached = $g_ktpProducerContextCache{$cache_key};
		my $upper_epoch = defined($cached->{end_epoch})
			? $cached->{end_epoch} : $cached->{proof_epoch};
		if ($event_epoch >= $cached->{start_epoch} &&
			$event_epoch <= $upper_epoch) {
			return ($cached->{half}, $cached->{map}, "", "event-time-interval-cache");
		}
	}
	my $result = &doQuery("
		SELECT match_id, half, map_name,
		       UNIX_TIMESTAMP(start_time) AS start_epoch,
		       UNIX_TIMESTAMP(end_time) AS end_epoch,
		       UNIX_TIMESTAMP() AS proof_epoch
		FROM ktp_matches
		WHERE server_id = ".int($server_id)."
		  AND match_id = '".&quoteSQL($explicit_matchid)."'
		  AND start_time <= FROM_UNIXTIME(".int($event_epoch).")
		  AND (end_time IS NULL OR end_time >= FROM_UNIXTIME(".int($event_epoch)."))
		ORDER BY half
	");
	return (undef, undef, "event-time interval lookup failed", undef) if (!$result);

	my @intervals = ();
	while (my $row = $result->fetchrow_hashref()) {
		push @intervals, $row;
	}
	$result->finish();

	foreach my $row (@intervals) {
		return (undef, undef, "matchid case mismatch", undef)
			if (!defined($row->{match_id}) || $row->{match_id} ne $explicit_matchid);
	}
	return (undef, undef,
		"found ".scalar(@intervals)." event-time match intervals", undef)
		if (scalar(@intervals) != 1);

	my $row = $intervals[0];
	return (undef, undef, "event-time row has invalid half", undef)
		if (!defined($row->{half}) || $row->{half} !~ /^\d+$/ ||
			$row->{half} < 1 || $row->{half} > 255);
	return (undef, undef, "producer half disagrees with event-time interval", undef)
		if (int($row->{half}) != int($explicit_half));
	return (undef, undef, "event-time row has invalid map", undef)
		if (!defined($row->{map_name}) || $row->{map_name} eq "" ||
			length($row->{map_name}) > 32);
	return (undef, undef, "event-time row has invalid interval clock", undef)
		if (!defined($row->{start_epoch}) || $row->{start_epoch} !~ /^\d+$/ ||
			!defined($row->{proof_epoch}) || $row->{proof_epoch} !~ /^\d+$/ ||
			(defined($row->{end_epoch}) && $row->{end_epoch} !~ /^\d+$/) ||
			$row->{start_epoch} > $row->{proof_epoch} ||
			(defined($row->{end_epoch}) &&
				($row->{end_epoch} < $row->{start_epoch} ||
				 $row->{end_epoch} > $row->{proof_epoch})));
	# An open interval proves membership only through the database's own NOW().
	# Do not accept clock skew or a forged future epoch on the query miss that
	# creates the cache entry; cache hits enforce the identical proof horizon.
	return (undef, undef, "producer epoch exceeds open-interval proof horizon", undef)
		if (!defined($row->{end_epoch}) && $event_epoch > $row->{proof_epoch});

	# Bound process-lifetime memory without weakening the proof: only successful
	# interval tuples are cached, and clearing simply causes another DB proof.
	%g_ktpProducerContextCache = ()
		if (scalar(keys %g_ktpProducerContextCache) >= 512 &&
			!defined($g_ktpProducerContextCache{$cache_key}));
	$g_ktpProducerContextCache{$cache_key} = {
		half => int($row->{half}), map => $row->{map_name},
		start_epoch => int($row->{start_epoch}),
		end_epoch => defined($row->{end_epoch}) ? int($row->{end_epoch}) : undef,
		proof_epoch => int($row->{proof_epoch})
	};
	return (int($row->{half}), $row->{map_name}, "", "event-time-interval");
}

sub ktpResolveValidatedProducerEventContext
{
	my ($matchid, $producer_half, $game_time, $event_epoch) = @_;
	my $validation_error = ktpValidateProducerEventClock(
		$matchid, $producer_half, $game_time, $event_epoch);
	return (undef, undef, $validation_error, undef)
		if ($validation_error ne "");
	return ktpResolveProducerEventContext($matchid, $producer_half, $event_epoch);
}

sub ktpHasExplicitProducerContext
{
	my ($matchid) = @_;
	return defined($matchid) && $matchid ne "" && $matchid ne "-";
}

sub ktpWarnProducerClock
{
	my ($marker, $error) = @_;
	my $key = join("\x1e", $s_addr, $marker, $error);
	my $count = ++$g_ktpCaptureClockWarnings{$key};
	# First occurrence is immediately visible; thereafter aggregate one journal
	# line per 1000 failures instead of one per damage hit. So a line count is a
	# floor, never a refused-row count, and a restart resets $count.
	return if ($count != 1 && ($count % 1000) != 0);
	&printEvent("KTP_".uc($marker)."_CLOCK_DROP",
		"$marker authoritative clocks suppressed ($count occurrences): $error; preserving legacy facts",
		1, 1);
}

# BEGIN KTP RECENT FRAGS
# eventTime is when the daemon read the kill, not when it was logged, so keep the
# logged second beside the row's second for the frag_context join.
sub ktpNoteRecordedFrag
{
	my ($server_id, $killer_id, $victim_id, $weapon, $logged_at, $row_at) = @_;
	my $by_pair = ($g_ktpRecentFrags{$server_id} ||= {});
	my $horizon = $row_at - 60;
	if (($g_ktpRecentFragsSwept{$server_id} || 0) < $horizon) {
		foreach my $pair (keys %{$by_pair}) {
			@{$by_pair->{$pair}} = grep { $_->{row_at} >= $horizon } @{$by_pair->{$pair}};
			delete $by_pair->{$pair} if (!@{$by_pair->{$pair}});
		}
		$g_ktpRecentFragsSwept{$server_id} = $row_at;
	}
	push(@{$by_pair->{int($killer_id)." ".int($victim_id)}}, {
		weapon => $weapon, logged_at => $logged_at, row_at => $row_at, claimed => 0 });
}

# Returns (frag, how many earlier unclaimed frags of the pair share its row second),
# a bare "ambiguous" when two kills sit equally near the epoch, or () when unseen.
# An empty weapon list accepts any weapon, as the UPDATE does.
sub ktpFindRecordedFrag
{
	my ($server_id, $killer_id, $victim_id, $weapons, $epoch) = @_;
	my $frags = $g_ktpRecentFrags{$server_id}{int($killer_id)." ".int($victim_id)};
	return () if (!$frags);
	my %accept = map { $_ => 1 } @{$weapons};
	my @eligible = grep { !$_->{claimed} && (!@{$weapons} || $accept{$_->{weapon}}) } @{$frags};
	my ($best, $best_gap, $tied);
	foreach my $frag (@eligible) {
		my $gap = abs($frag->{logged_at} - $epoch);
		next if ($gap > 1);
		if (!defined($best) || $gap < $best_gap) {
			($best, $best_gap, $tied) = ($frag, $gap, 0);
		} elsif ($gap == $best_gap) {
			$tied = 1;
		}
	}
	return () if (!defined($best));
	return ("ambiguous") if ($tied);
	my $offset = 0;
	foreach my $frag (@eligible) {
		last if ($frag == $best);
		$offset++ if ($frag->{row_at} == $best->{row_at});
	}
	return ($best, $offset);
}

# An untracked kill's event_epoch has no match to bound it, so trust it only
# while it agrees with our own clock; past that the receipt window is no worse
# and the index has swept the kill anyway.
sub ktpUntrackedProducerSecond
{
	my ($epoch, $now) = @_;
	return undef if (!defined($epoch) || $epoch !~ /^[1-9]\d{0,18}$/);
	return undef if (abs($epoch - $now) > 60);
	return int($epoch);
}
# END KTP RECENT FRAGS

# BEGIN KTP FRAG CONTEXT MARKER
# $attempt is "first" for a marker read off the wire, "retry" when a deferred one
# comes due, and "recovered" once its kill has been rebuilt from the marker.
sub ktpApplyFragContextMarker
{
	my ($ktp_actor_identity, $ktp_victim_identity, $ktp_actor_player_id,
		$ktp_victim_player_id, $ev_obj_c, $marker, $attempt) = @_;
	local %ev_properties_hash = %{$marker};

	# Flush pending frags so the kill is in the DB
	flushEventTable("Frags");

	my $fc_weapon   = $ev_obj_c || "";
	# BEGIN KTP FRAG WEAPON CLAUSE
	# DODX reports the precise alternate-fire weapon while the
	# stock DoD log records the owning/base weapon.  Keep the
	# association exact on server, actors and producer second,
	# but accept only these documented one-way aliases.  A broad
	# weapon fallback could steal an unrelated frag after loss.
	my %fc_stock_weapon_alias = (
		"brit_knife"     => "amerknife",
		"garandbutt"     => "garand",
		"bayonet"        => "kar",
		"fcarbine"       => "m1carbine",
		"scoped_fg42"    => "fg42",
		"k43butt"        => "k43",
		"scoped_enfield" => "enfield",
		"enf_bayonet"    => "enfield",
	);
	# "mortar" is not a weapon here, it is DODX's unresolved slot.
	# weaponData[0] in dodx/Utils.cpp is labelled "mortar" (the real
	# mortar is DODW_MORTAR=40, labelled "mortar" a second time), and
	# both death paths in dodx/usermsg.cpp leave the weapon index at 0
	# when they cannot resolve one -- the Damage hook reads the
	# attacker's CURRENTLY HELD weapon (0 before the first CurWeapon
	# message, or when the grenade lookup misses) and the DeathMsg path
	# falls back to 0 on an unknown weapon name. So the marker says
	# "mortar" while the stock DoD log records the real weapon:
	# hlstats_Events_Frags has never held one weapon='mortar' row in
	# its history, against 122 such markers in five days. The weapon
	# clause can only fail on these, so drop it and rely on server,
	# both actors and the producer window -- a victim cannot die twice
	# inside it, so killer+victim already identifies the kill.
	my $fc_weapon_where = "";
	my @fc_weapon_candidates;
	if ($fc_weapon ne "mortar") {
		@fc_weapon_candidates = ($fc_weapon);
		push @fc_weapon_candidates, $fc_stock_weapon_alias{$fc_weapon}
			if exists $fc_stock_weapon_alias{$fc_weapon};
		$fc_weapon_where = "AND weapon IN (".join(", ", map {
			"'".quoteSQL($_)."'"
		} @fc_weapon_candidates).") ";
	}
	# END KTP FRAG WEAPON CLAUSE
	# The claim guard cannot also vouch for what was claimed: getProperties yields
	# "" for an empty field, which Perl numifies into a measured-looking 0. Bounds
	# are the narrower of column and producer, so a bad value cannot abort the UPDATE.
	# BEGIN KTP FRAG CONTEXT PAYLOAD
	my @fc_context_spec = (
		["headshot",              0,  0,     1],
		["k_prone",               0, -128, 127],
		["v_prone",               0, -128, 127],
		["k_scope",               0,  0,     1],
		["v_scope",               0,  0,     1],
		["k_clip",               -1, -1, 32767],
		["k_ammo",               -1, -1, 32767],
		["v_clip",               -1, -1, 32767],
		["v_ammo",               -1, -1, 32767],
		["is_last_flag_defense",  0,  0,     1],
	);
	my (%fc_context, @fc_unusable);
	foreach my $fc_field (@fc_context_spec) {
		my ($fc_name, $fc_unknown, $fc_min, $fc_max) = @{$fc_field};
		my $fc_raw = $ev_properties_hash{$fc_name};
		if (defined($fc_raw) && $fc_raw =~ /^-?\d+\z/
			&& $fc_raw >= $fc_min && $fc_raw <= $fc_max) {
			$fc_context{$fc_name} = int($fc_raw);
		} else {
			$fc_context{$fc_name} = $fc_unknown;
			push(@fc_unusable, $fc_name."=".
				(defined($fc_raw) ? "'".$fc_raw."'" : "<absent>"));
		}
	}
	# A partial payload still carries a real headshot, which feeds the ladder, so
	# the row is written and claimed either way -- only the certification is held.
	my $fc_certified = @fc_unusable ? 0 : 1;
	if (@fc_unusable) {
		&printEvent("KTP_BAD_PROPERTY", "frag_context: context not certified for killer=".$ktp_actor_player_id." victim=".$ktp_victim_player_id.", unusable: ".join(" ", @fc_unusable), 1, 1);
	}
	# END KTP FRAG CONTEXT PAYLOAD
	my ($fc_half, $fc_map, $fc_context_source);
	my $fc_context_error = "legacy producer context absent";
	my $fc_has_explicit_context =
		ktpHasExplicitProducerContext($ev_properties_hash{"matchid"});
	if ($fc_has_explicit_context) {
		($fc_half, $fc_map, $fc_context_error, $fc_context_source) =
			ktpResolveValidatedProducerEventContext(
				$ev_properties_hash{"matchid"},
				$ev_properties_hash{"half"},
				$ev_properties_hash{"game_time"},
				$ev_properties_hash{"event_epoch"});
	}
	my $fc_clock_sql = "";
	if ($fc_context_error eq "") {
		$fc_clock_sql = ", game_time = ".($ev_properties_hash{"game_time"} + 0).
			", event_epoch = ".int($ev_properties_hash{"event_epoch"}).
			", producer_match_id = '".quoteSQL($ev_properties_hash{"matchid"})."'".
			", producer_half = ".int($fc_half).
			", producer_sequence = ".int($ev_properties_hash{"sequence"} // 0);
	} elsif ($fc_has_explicit_context) {
		ktpWarnProducerClock("frag_context", $fc_context_error);
	}
	my ($fc_time_where, $fc_match_description, $fc_order_by,
		$fc_seen, $fc_seen_offset);
	# eventTime is daemon receipt time (no --timestamp on the
	# production cmdline), so UDP transit plus sub-second host
	# clock offset pushes 15-45% of kills into the neighboring
	# second and the exact-second join drops them (28.4% of
	# corpus frags untagged; FRAG_CONTEXT_COVERAGE_TRIAGE
	# 20260906). Widen to [epoch-2, epoch+2) and pick the row
	# closest to the producer epoch.
	#
	# The first cut of this used [epoch-1, epoch+2): one second of
	# headroom below the producer epoch, two above. Measured drift on
	# rows that DID match (in-match, 2026-09-20 on) is almost entirely
	# negative -- delta -1: 7,107, 0: 30,108, +1: 269 -- so 19% sat
	# against the tight edge while the wide edge went nearly unused,
	# and the residual misses pile up just below it. Symmetric at 2s.
	# BEGIN KTP FRAG TIME CLAUSE
	# ksc_emit_frag_context stamps event_epoch before it looks up the
	# match, so an untracked kill carries the kill's own second too --
	# correlating on it keeps the clock columns above match-gated while
	# the join stops depending on when we happened to read the marker.
	my $fc_event_epoch = ($fc_context_error eq "")
		? int($ev_properties_hash{"event_epoch"})
		: ktpUntrackedProducerSecond(
			$ev_properties_hash{"event_epoch"}, $ev_unixtime);
	if (defined($fc_event_epoch)) {
		$fc_time_where =
			"AND eventTime >= FROM_UNIXTIME(".($fc_event_epoch - 2).") ".
			"AND eventTime < FROM_UNIXTIME(".($fc_event_epoch + 2).")";
		$fc_match_description = ($fc_context_error eq "")
			? "producer second (+/-2s)" : "untracked producer second (+/-2s)";
		$fc_order_by =
			"ABS(UNIX_TIMESTAMP(eventTime) - ".$fc_event_epoch.") ASC, id ASC";
		# A backlogged daemon stamps the row seconds after the kill was
		# logged, so join on the kill's own log second when we saw it.
		($fc_seen, $fc_seen_offset) = ktpFindRecordedFrag(
			$g_servers{$s_addr}->{'id'}, int($ktp_actor_player_id),
			int($ktp_victim_player_id), \@fc_weapon_candidates, $fc_event_epoch);
		if (defined($fc_seen) && !ref($fc_seen)) {
			$fc_time_where = "AND 1 = 0";
			$fc_match_description = "unambiguous logged-second";
		} elsif (defined($fc_seen)) {
			$fc_time_where = "AND eventTime = FROM_UNIXTIME(".int($fc_seen->{row_at}).")";
			$fc_match_description = "logged-second";
			$fc_order_by = "id ASC";
			if ($fc_seen_offset > 0) {
				# An earlier same-pair kill read in the same second is still
				# unclaimed, so ORDER BY id alone would hand us its row.
				my $fc_skip = &doQuery("
					SELECT id FROM hlstats_Events_Frags
					WHERE serverId = ".$g_servers{$s_addr}->{'id'}."
					AND killerId = ".int($ktp_actor_player_id)."
					AND victimId = ".int($ktp_victim_player_id)."
					$fc_weapon_where
					AND frag_context_recorded = 0
					$fc_time_where
					ORDER BY id ASC
					LIMIT ".int($fc_seen_offset).", 1
				");
				my $fc_seen_id;
				if ($fc_skip) {
					($fc_seen_id) = $fc_skip->fetchrow_array();
					$fc_skip->finish();
				}
				$fc_time_where = defined($fc_seen_id)
					? "AND id = ".int($fc_seen_id)
					: "AND 1 = 0";
			}
		}
	} else {
		$fc_time_where =
			"AND eventTime >= FROM_UNIXTIME(".($ev_unixtime - 10).")";
		$fc_match_description = "legacy receipt window";
		$fc_order_by = "id ASC";
	}
	# END KTP FRAG TIME CLAUSE

	# k_position/v_position are "x y z" (ksc_origin_str's format,
	# same as assist/break positions) -- present only when the
	# plugin-side origin read succeeded; Phase 5's positions
	# guard (never fabricate 0 0 0) applies here too.
	# Not part of certification: nullable, so NULL already says unknown.
	my $fc_pos_sql = "";
	if (defined($ev_properties_hash{"k_position"}) && $ev_properties_hash{"k_position"} =~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/) {
		$fc_pos_sql .= ", pos_x = $1, pos_y = $2, pos_z = $3";
	}
	if (defined($ev_properties_hash{"v_position"}) && $ev_properties_hash{"v_position"} =~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/) {
		$fc_pos_sql .= ", pos_victim_x = $1, pos_victim_y = $2, pos_victim_z = $3";
	}

	# Authoritative producer clocks join only inside the narrow
	# producer window above, ordered nearest-epoch-first, so a
	# lost marker can shift a later clock only when the same
	# killer/victim/weapon repeats within ~2s -- accepted for the
	# 28.4% coverage recovery. Old/sentinel emitters retain the
	# preexisting receipt-window tactical update, but those rows
	# receive no producer clocks.
	my $fc_rv = &execNonQuery("
		UPDATE hlstats_Events_Frags
		SET headshot = ".$fc_context{'headshot'}.",
			k_prone = ".$fc_context{'k_prone'}.",
			v_prone = ".$fc_context{'v_prone'}.",
			k_scope = ".$fc_context{'k_scope'}.",
			v_scope = ".$fc_context{'v_scope'}.",
			k_clip = ".$fc_context{'k_clip'}.",
			k_ammo = ".$fc_context{'k_ammo'}.",
			v_clip = ".$fc_context{'v_clip'}.",
			v_ammo = ".$fc_context{'v_ammo'}.",
			is_last_flag_defense = ".$fc_context{'is_last_flag_defense'}.",
			k_yaw = ".ktpAngleOrNull($ev_properties_hash{'k_yaw'}).",
			k_pitch = ".ktpAngleOrNull($ev_properties_hash{'k_pitch'}).",
			v_yaw = ".ktpAngleOrNull($ev_properties_hash{'v_yaw'}).",
			v_pitch = ".ktpAngleOrNull($ev_properties_hash{'v_pitch'}).",
			frag_context_recorded = 1,
			frag_context_certified = ".$fc_certified.",
			causal_parent_life_sequence = ".ktpLinkSeqOrNull($ev_properties_hash{'causal_parent_life'})."
			$fc_pos_sql
			$fc_clock_sql
		WHERE serverId = ".$g_servers{$s_addr}->{'id'}."
		AND killerId = ".int($ktp_actor_player_id)."
		AND victimId = ".int($ktp_victim_player_id)."
		$fc_weapon_where
		AND frag_context_recorded = 0
		$fc_time_where
		ORDER BY $fc_order_by
		LIMIT 1
	");
	if (defined($fc_rv) && $fc_rv == 0) {
		my $fc_marker_status = "Frag context for ".$ktp_actor_identity->{"uniqueid"}." -> ".$ktp_victim_identity->{"uniqueid"}." with $fc_weapon";
		# The kill line has no sequence, so the producer cannot re-send a lost one.
		if ($attempt eq "first" && $fc_context_error eq "" &&
			ktpDeferFragContextMarker($ktp_actor_identity, $ktp_victim_identity,
				$ktp_actor_player_id, $ktp_victim_player_id, $fc_weapon,
				\%ev_properties_hash)) {
			return ktpFragContextResult("$fc_marker_status deferred: no frag row yet", "deferred");
		}
		my $fc_unrecovered = "";
		if ($attempt eq "retry" && $fc_context_error eq "") {
			$fc_unrecovered = ktpRecoverLostFrag($ktp_actor_identity, $ktp_victim_identity,
				$ktp_actor_player_id, $ktp_victim_player_id, \@fc_weapon_candidates,
				$fc_half, \%ev_properties_hash);
			return ktpApplyFragContextMarker($ktp_actor_identity, $ktp_victim_identity,
				$ktp_actor_player_id, $ktp_victim_player_id, $fc_weapon,
				{ %ev_properties_hash }, "recovered")
				if ($fc_unrecovered eq "");
		}
		ktpRejectCaptureMarker("frag", \%ev_properties_hash, 1,
			"frag_context: no matching frag row in the window");
		&printEvent("KTP_NO_ROW_MATCHED", "frag_context: no $fc_match_description frag for killer=".$ktp_actor_player_id." victim=".$ktp_victim_player_id." weapon=$fc_weapon -- the frag line never arrived, or it landed outside the window (both happen, roughly half each)".($fc_unrecovered ne "" ? "; not rebuilt: $fc_unrecovered" : ""), 1, 1);
		return ktpFragContextResult("$fc_marker_status: no frag row", "rejected");
	}
	ktpRejectCaptureMarker("frag", \%ev_properties_hash, 0,
		"frag_context: SQL write returned no row")
		if (!defined($fc_rv));
	$fc_seen->{claimed} = 1
		if (defined($fc_rv) && $fc_rv > 0 && ref($fc_seen));
	if (defined($fc_rv) && $fc_rv > 0 &&
		!defined($g_ktpMatchContext{$s_addr}) &&
		ktpBoundaryIsRecent($s_addr, time())) {
		ktpRefreshLateHeadshots(
			$g_servers{$s_addr}->{'id'}, $ktp_actor_player_id);
	}
	return ktpFragContextResult("Frag context marked for ".$ktp_actor_identity->{"uniqueid"}." -> ".$ktp_victim_identity->{"uniqueid"}." with $fc_weapon", "claimed");
}
# END KTP FRAG CONTEXT MARKER

# BEGIN KTP FRAG RECOVERY
# A frag_context marker that finds no row is held for $KTP_FRAG_RECOVERY_DELAY
# seconds so a late kill line can still claim it. If none does, the kill is
# rebuilt from the marker and run through doEvent_Frag, the same handler the
# kill line uses, so skill, streaks, counters and match tagging all apply.
our @g_ktpPendingFragMarkers;
our %g_ktpRecoveredFrags;      # serverId -> [ { killer, victim, epoch, line } ]
our %g_ktpRecoveredFragKeys;   # serverId/match/half/sequence -> 1
our %g_ktpRoundMarks;          # addr/match/half -> [ { at, live } ] in host-clock order
our %g_ktpRecentDeaths;        # serverId -> victim playerId -> [ logged second ]
our %g_ktpRecentDeathsSwept;   # serverId -> newest second swept against

sub ktpFragContextResult
{
	my ($status, $outcome) = @_;
	return wantarray ? ($status, $outcome) : $status;
}

sub ktpDeferFragContextMarker
{
	my ($actor_identity, $victim_identity, $actor_id, $victim_id, $weapon, $props) = @_;
	return 0 if ($g_stdin);
	return 0 if (!defined($props->{sequence}) || $props->{sequence} !~ /^[1-9]\d{0,9}$/);
	return 0 if (scalar(@g_ktpPendingFragMarkers) >= $KTP_FRAG_RECOVERY_MAX_PENDING);
	push @g_ktpPendingFragMarkers, {
		addr => $s_addr, due => time() + $KTP_FRAG_RECOVERY_DELAY,
		actor_identity => { %{$actor_identity} }, victim_identity => { %{$victim_identity} },
		actor_id => $actor_id, victim_id => $victim_id, weapon => $weapon,
		properties => { %{$props} },
	};
	return 1;
}

# Runs every due marker, or with $force_addr every marker of that server's
# match (and half, when given) at once, so a half's health row and the match
# aggregation never run ahead of a kill still waiting here.
sub ktpRetryPendingFragMarkers
{
	my ($now, $force_addr, $force_matchid, $force_half) = @_;
	return 0 if (!@g_ktpPendingFragMarkers);
	my (@keep, @due);
	foreach my $pending (@g_ktpPendingFragMarkers) {
		my $p = $pending->{properties};
		my $forced = defined($force_addr) && $pending->{addr} eq $force_addr &&
			$p->{matchid} eq $force_matchid &&
			(!defined($force_half) || int($p->{half}) == int($force_half));
		if ($forced || $pending->{due} <= $now) {
			push @due, $pending;
		} else {
			push @keep, $pending;
		}
	}
	@g_ktpPendingFragMarkers = @keep;
	foreach my $pending (@due) {
		local $s_addr = $pending->{addr};
		if (!defined($g_servers{$s_addr})) {
			ktpRejectCaptureMarker("frag", $pending->{properties}, 1,
				"frag_context: no matching frag row in the window");
			&printEvent("KTP_NO_ROW_MATCHED", "frag_context: held marker dropped, its server is gone", 1, 1);
			next;
		}
		ktpApplyFragContextMarker($pending->{actor_identity}, $pending->{victim_identity},
			$pending->{actor_id}, $pending->{victim_id}, $pending->{weapon},
			$pending->{properties}, "retry");
	}
	return scalar(@due);
}

sub ktpNoteRoundMark
{
	my ($addr, $context, $at, $live) = @_;
	return if (!defined($context) || !defined($context->{match_id}) ||
		!defined($at) || $at !~ /^\d+$/);
	my $key = join("\x1e", $addr, $context->{match_id}, int($context->{half_num} || 0));
	%g_ktpRoundMarks = ()
		if (scalar(keys %g_ktpRoundMarks) >= 256 && !defined($g_ktpRoundMarks{$key}));
	my $marks = ($g_ktpRoundMarks{$key} ||= []);
	push @{$marks}, { at => int($at), live => ($live ? 1 : 0) };
	shift @{$marks} while (scalar(@{$marks}) > 64);
}

# The round state the kill line would have been tagged under. A mark in the
# kill's own second does not count: the log carries no finer order than that.
sub ktpRoundLiveAt
{
	my ($addr, $matchid, $half, $epoch) = @_;
	my $live = 1;
	foreach my $mark (@{$g_ktpRoundMarks{join("\x1e", $addr, $matchid, int($half))} || []}) {
		last if ($mark->{at} >= $epoch);
		$live = $mark->{live};
	}
	return $live;
}

# Every death a line reported, whoever it credits: DODX and the engine can name
# different killers for one death, so the victim alone decides it already died.
sub ktpNoteDeath
{
	my ($server_id, $victim_id, $logged_at) = @_;
	return if (!$server_id || !$victim_id || !defined($logged_at) || $logged_at !~ /^\d+$/);
	my $by_victim = ($g_ktpRecentDeaths{$server_id} ||= {});
	# Kept as long as a rebuilt kill blocks its late line, since a resent marker can come that late.
	my $horizon = $logged_at - $KTP_FRAG_RECOVERY_GUARD_TTL;
	if (($g_ktpRecentDeathsSwept{$server_id} || 0) < $horizon) {
		foreach my $victim (keys %{$by_victim}) {
			@{$by_victim->{$victim}} = grep { $_ >= $horizon } @{$by_victim->{$victim}};
			delete $by_victim->{$victim} if (!@{$by_victim->{$victim}});
		}
		$g_ktpRecentDeathsSwept{$server_id} = $horizon;
	}
	push @{$by_victim->{int($victim_id)}}, int($logged_at);
}

sub ktpVictimDiedNear
{
	my ($server_id, $victim_id, $epoch) = @_;
	foreach my $at (@{($g_ktpRecentDeaths{$server_id} || {})->{int($victim_id)} || []}) {
		return 1 if (abs($at - $epoch) <= $KTP_FRAG_RECOVERY_LINE_SLACK);
	}
	return 0;
}

# A half whose KTP_MATCH_END already ran is aggregated, so a kill tagged into it
# now would miss its totals. Ask per server: a match moved between halves has
# ended, and has a total, on the first server while the second still plays it.
sub ktpHalfHasEnded
{
	my ($matchid, $server_id, $half) = @_;
	my $result = &doQuery("
		SELECT COALESCE(end_status, '') AS end_status FROM ktp_matches
		WHERE match_id = '".quoteSQL($matchid)."'
		AND server_id = ".int($server_id)."
		AND half = ".int($half)."
		LIMIT 1
	");
	return 1 if (!$result);
	my ($status) = $result->fetchrow_array();
	$result->finish();
	# 'expired' is this daemon's own guess that the end was lost, not an end.
	return (defined($status) && ($status eq "" || $status eq "expired")) ? 0 : 1;
}

# Returns "" once the kill is stored, else why it was not.
sub ktpRecoverLostFrag
{
	my ($actor_identity, $victim_identity, $actor_id, $victim_id, $weapons, $half, $props) = @_;
	my $server_id = $g_servers{$s_addr}->{'id'};
	my $matchid = $props->{matchid};
	my $sequence = int($props->{sequence} // 0);
	my $epoch = int($props->{event_epoch});
	return "no producer sequence" if ($sequence < 1);
	# The marker's "mortar" is DODX's unresolved weapon slot, not a weapon.
	return "the marker does not name the weapon" if (!@{$weapons});
	my $weapon = $weapons->[-1];

	my $key = join("\x1e", $server_id, $matchid, int($half), $sequence);
	return "already rebuilt" if ($g_ktpRecoveredFragKeys{$key});
	return "the kill is older than the death memory"
		if ($epoch - $KTP_FRAG_RECOVERY_LINE_SLACK < ($g_ktpRecentDeathsSwept{$server_id} || 0));
	return "the victim already has a death logged within ".$KTP_FRAG_RECOVERY_LINE_SLACK." s"
		if (ktpVictimDiedNear($server_id, $victim_id, $epoch));
	# A duplicate of a marker that already claimed its row finds nothing to claim either.
	my $stored = &doQuery("
		SELECT id FROM hlstats_Events_Frags
		WHERE producer_match_id = '".quoteSQL($matchid)."'
		AND producer_half = ".int($half)."
		AND event_epoch = ".$epoch."
		AND producer_sequence = ".$sequence."
		AND serverId = ".int($server_id)."
		LIMIT 1
	");
	return "producer sequence lookup failed" if (!$stored);
	my ($stored_id) = $stored->fetchrow_array();
	$stored->finish();
	return "producer sequence already stored" if (defined($stored_id));

	my $killer = lookupPlayer($s_addr, $actor_identity->{userid}, $actor_identity->{uniqueid});
	my $victim = lookupPlayer($s_addr, $victim_identity->{userid}, $victim_identity->{uniqueid});
	return "killer or victim has left the server" if (!$killer || !$victim);
	return "killer or victim resolves to another player"
		if ($killer->{playerid} != $actor_id || $victim->{playerid} != $victim_id);
	return "killer and victim are now on one team" if (&sameTeam($killer->{team}, $victim->{team}));

	my %frag_properties;
	foreach my $pair (["attacker_position", "k_position"], ["victim_position", "v_position"]) {
		my $position = $props->{$pair->[1]};
		$frag_properties{$pair->[0]} = $position
			if (defined($position) && $position =~ /^-?\d+ -?\d+ -?\d+$/);
	}
	my $live = ktpRoundLiveAt($s_addr, $matchid, $half, $epoch);
	my $ended = ktpHalfHasEnded($matchid, $server_id, $half);
	my $current = $g_ktpMatchContext{$s_addr};
	my %context = (defined($current) && $current->{match_id} eq $matchid)
		? %{$current} : (match_id => $matchid, players_tracked => {});
	@context{qw(half half_num round_live)} = (int($half), int($half), $live);
	my $desc;
	{
		local $ev_unixtime = $epoch;
		local $ev_remotetime = $epoch;
		local $g_ktpMatchContext{$s_addr} = $ended ? undef : \%context;
		my $server = $g_servers{$s_addr};
		local @{$server}{qw(nextkillx nextkilly nextkillz nextkillvicx nextkillvicy nextkillvicz)} =
			("", "", "", "", "", "");
		local $server->{nextkillheadshot} = 0;
		# headshot 0, as on the kill line: the context UPDATE sets it afterwards.
		$desc = &doEvent_Frag($actor_identity->{userid}, $actor_identity->{uniqueid},
			$victim_identity->{userid}, $victim_identity->{uniqueid}, $weapon, 0,
			"", "", "", "", "", "", %frag_properties);
	}
	my $queued = grep { $_->{logged_at} == $epoch && !$_->{claimed} && $_->{weapon} eq $weapon }
		@{$g_ktpRecentFrags{$server_id}{int($actor_id)." ".int($victim_id)} || []};
	return "the kill handler did not store it: $desc" if (!$queued);

	%g_ktpRecoveredFragKeys = () if (scalar(keys %g_ktpRecoveredFragKeys) >= 4096);
	$g_ktpRecoveredFragKeys{$key} = 1;
	push @{$g_ktpRecoveredFrags{$server_id}}, {
		killer => int($actor_id), victim => int($victim_id), epoch => $epoch,
	};
	ktpNoteDeath($server_id, $victim_id, $epoch);
	&printEvent("KTP_FRAG_RECOVERED", "frag_context: kill line never arrived, stored the kill from its marker: match=$matchid half=".int($half)." sequence=$sequence killer=".int($actor_id)." victim=".int($victim_id)." weapon=$weapon event_epoch=$epoch round_live=$live".($ended ? " untagged: the match already ended" : ""), 1, 1);
	return "";
}

# A victim cannot die twice inside the slack, so victim and log second name a rebuilt
# kill; the weapon is left out because the marker can spell it differently.
# The entry outlives its late line, so a second UDP copy of that line is caught too.
sub ktpConsumeRecoveredFrag
{
	my ($server_id, $killer_id, $victim_id, $logged_at) = @_;
	my $list = $g_ktpRecoveredFrags{$server_id};
	return (undef, undef) if (!$list || !defined($logged_at));
	@{$list} = grep { $_->{epoch} >= $logged_at - $KTP_FRAG_RECOVERY_GUARD_TTL } @{$list};
	my $line = int($killer_id)." ".int($logged_at);
	my ($found, $conflict);
	foreach my $r (@{$list}) {
		next if ($r->{victim} != int($victim_id) ||
			abs($logged_at - $r->{epoch}) > $KTP_FRAG_RECOVERY_LINE_SLACK);
		next if (defined($r->{line}) && $r->{line} ne $line);
		if ($r->{killer} == int($killer_id)) {
			$found = $r;
			last;
		}
		$conflict = $r if (!defined($conflict));
	}
	my $claimed = $found // $conflict;
	$claimed->{line} = $line if (defined($claimed));
	delete $g_ktpRecoveredFrags{$server_id} if (!@{$list});
	return ($found, defined($found) ? undef : $conflict);
}
# END KTP FRAG RECOVERY


# BEGIN KTP CAPTURE AUTHORIZATION
# Parse the bare schema-21/22/23 marker shapes with a bounded, exact grammar.
# getProperties() is intentionally not used here: it is a permissive generic
# legacy parser, whereas these markers are an authorization boundary.
sub ktpParseCaptureMarkerEnvelope
{
	my ($marker, $raw) = @_;
	return (undef, "missing marker payload") if (!defined($raw));
	return (undef, "marker payload exceeds 1024 bytes") if (length($raw) > 1024);

	my %expected = (
		manifest => [qw(matchid half map producer producer_version schema
			capabilities position_interval buffer_entries life_buffer_entries
			map_revision_algorithm map_revision sequence event_epoch)],
		objective_attempt => [qw(kind matchid half map attempt_id flag_index
			flag_name capturing_team owner_before allies_in_zone axis_in_zone
			stop_reason game_time event_epoch sequence)],
		grenade_entity => [qw(kind matchid half map entindex serial weapon_id
			weapon_type owner position game_time event_epoch sequence)],
	);
	return (undef, "unknown marker envelope") if (!defined($expected{$marker}));

	my (@keys, %properties);
	pos($raw) = 0;
	while ($raw =~ /\G\s*\(([a-z][a-z0-9_]*) "([^"\r\n]*)"\)/gc) {
		my ($key, $value) = ($1, $2);
		return (undef, "duplicate marker field $key")
			if (exists($properties{$key}));
		push @keys, $key;
		$properties{$key} = $value;
	}
	my $parsed_to = pos($raw) // 0;
	return (undef, "invalid marker grammar")
		if (substr($raw, $parsed_to) !~ /^\s*$/);
	my @legacy_manifest = qw(matchid half map producer producer_version schema
		capabilities position_interval buffer_entries life_buffer_entries
		sequence event_epoch);
	# Wave 1 (KTPAMXX 1.21.0, migration 032) widened the attempt marker by four
	# fields after stop_reason. Both shapes are exact and both are accepted;
	# a shape is a producer version, not a free-form key set. The first full
	# Lane B on the merged heads (run 35182281925) dropped every attempt
	# because only the pre-wave-1 shape was listed here.
	# Schema 26 adds the sv_maxunlag in force, after the revision pair.
	my @schema26_manifest = qw(matchid half map producer producer_version schema
		capabilities position_interval buffer_entries life_buffer_entries
		map_revision_algorithm map_revision sv_maxunlag sequence event_epoch);
	my @wave1_attempt = qw(kind matchid half map attempt_id flag_index
		flag_name capturing_team owner_before allies_in_zone axis_in_zone
		stop_reason progress peak_progress timetocap round_time_left game_time
		event_epoch sequence);
	my $key_shape = join("\x1f", @keys);
	my $shape_ok = $key_shape eq join("\x1f", @{$expected{$marker}});
	$shape_ok = 1 if ($marker eq "manifest" &&
		$key_shape eq join("\x1f", @legacy_manifest));
	$shape_ok = 1 if ($marker eq "manifest" &&
		$key_shape eq join("\x1f", @schema26_manifest));
	$shape_ok = 1 if ($marker eq "objective_attempt" &&
		$key_shape eq join("\x1f", @wave1_attempt));
	return (undef, "marker field order/schema mismatch") if (!$shape_ok);
	return (\%properties, "");
}

sub ktpCaptureContextKey
{
	my ($p) = @_;
	return undef if (!defined($p) || ref($p) ne "HASH" ||
		!defined($p->{matchid}) || !defined($p->{half}) ||
		$p->{matchid} !~ /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$/ ||
		$p->{half} !~ /^\d+$/ || $p->{half} < 1 || $p->{half} > 255);
	return join("\x1e", $s_addr, $p->{matchid}, int($p->{half}));
}

sub ktpCaptureManifestFingerprint
{
	my ($p) = @_;
	return undef if (!defined($p) || ref($p) ne "HASH");
	my @fields = qw(matchid half map producer producer_version schema
		capabilities position_interval buffer_entries life_buffer_entries
		sequence event_epoch);
	splice(@fields, -2, 0, qw(map_revision_algorithm map_revision))
		if (defined($p->{schema}) && int($p->{schema}) == 23);
	my $fingerprint = "";
	for my $field (@fields) {
		return undef if (!defined($p->{$field}));
		# Length-prefixing is unambiguous even if a future permitted value uses
		# punctuation also present in another field.
		$fingerprint .= length($p->{$field}).":".$p->{$field}.";";
	}
	return $fingerprint;
}

sub ktpRevokeReplacedCaptureManifest
{
	my ($p) = @_;
	my $key = ktpCaptureContextKey($p);
	my $fingerprint = ktpCaptureManifestFingerprint($p);
	return 0 if (!defined($key) || !defined($fingerprint) ||
		!defined($g_ktpAcceptedCaptureManifests{$key}));
	my $accepted = $g_ktpAcceptedCaptureManifests{$key};
	return 0 if (defined($accepted->{fingerprint}) &&
		$accepted->{fingerprint} eq $fingerprint);
	delete $g_ktpAcceptedCaptureManifests{$key};
	delete $g_ktpCaptureSequences{$key};
	return 1;
}

sub ktpAuthorizeCaptureManifest
{
	my ($p) = @_;
	return 0 if (ktpValidateCaptureManifestPayload($p) ne "");
	my $key = ktpCaptureContextKey($p);
	my $fingerprint = ktpCaptureManifestFingerprint($p);
	return 0 if (!defined($key) || !defined($fingerprint));
	my %capabilities = map { $_ => 1 } split(/,/, $p->{capabilities});

	# A valid manifest is the only allocator. Keep authorization and sequence
	# state bounded together so even valid-but-hostile context churn cannot grow
	# process-lifetime memory without limit. (Untracked move_census rows are written
	# without a manifest but allocate nothing; see ktpIsUntrackedMoveCensus.)
	if (scalar(keys %g_ktpAcceptedCaptureManifests) >= 512 &&
		!defined($g_ktpAcceptedCaptureManifests{$key})) {
		%g_ktpAcceptedCaptureManifests = ();
		%g_ktpCaptureSequences = ();
	}
	$g_ktpAcceptedCaptureManifests{$key} = {
		schema => int($p->{schema}),
		fingerprint => $fingerprint,
		objective_attempt => $capabilities{objective_attempt} ? 1 : 0,
		grenade_entity => $capabilities{grenade_entity} ? 1 : 0,
		team_membership => $capabilities{team_membership} ? 1 : 0,
		position => $capabilities{position_state} && $capabilities{map_revision} ? 1 : 0,
		shot => $capabilities{shot} ? 1 : 0,
		move => $capabilities{move} ? 1 : 0,
		aim_vis => $capabilities{aim_vis} ? 1 : 0,
		shot_miss => $capabilities{shot_miss} ? 1 : 0,
		map_revision_algorithm => $p->{map_revision_algorithm},
		map_revision => $p->{map_revision},
	};
	return 1;
}

sub ktpCaptureManifestAuthorizes
{
	my ($p, $event_type) = @_;
	return 0 if (!defined($event_type) ||
		$event_type !~ /^(?:objective_attempt|grenade_entity|team_membership|position|shot|move|aim_vis|shot_miss)$/);
	my $key = ktpCaptureContextKey($p);
	return 0 if (!defined($key) ||
		!defined($g_ktpAcceptedCaptureManifests{$key}));
	my $manifest = $g_ktpAcceptedCaptureManifests{$key};
	return 0 if (!$manifest->{$event_type});
	# Schema 21 is deliberately a partial contract: it may carry the durable
	# team-transition ledger but cannot authorize schema-22-only rich facts.
	# >= 23, not == 23: schema 24 (wave 0, "shot") is a superset of 23's
	# contract, not a replacement -- everything 23 authorizes, 24 does too.
	#
	# The per-event CAPABILITY bit above is what actually gates a stream, which is
	# why "move" needs no schema of its own: a producer that does not announce it
	# is refused there, on the bit, whatever ordinal it claims.
	return 1 if ($manifest->{schema} >= 23);
	return $event_type ne "position" if ($manifest->{schema} == 22);
	return $manifest->{schema} == 21 && $event_type eq "team_membership";
}
# END KTP CAPTURE AUTHORIZATION

# BEGIN KTP CAPTURE SEQUENCE OBSERVATION
sub ktpObserveCaptureMarker
{
	my ($marker, $properties) = @_;
	return if (!defined($properties) || ref($properties) ne "HASH");
	my $matchid = $properties->{"matchid"};
	my $half = $properties->{"half"};
	my $sequence = $properties->{"sequence"};
	return if (!defined($matchid) || $matchid eq "" || $matchid eq "-" ||
		!defined($half) || $half !~ /^\d+$/ || $half < 1 || $half > 255 ||
		!defined($sequence) || $sequence !~ /^\d+$/ || $sequence < 1);

	my $key = join("\x1e", $s_addr, $matchid, int($half));
	# Only a manifest that already passed schema/capability validation and SQL
	# persistence may allocate state. Every other marker is observation-only;
	# an unmanifested flood therefore leaves this hash empty.
	return if ($marker ne "manifest" &&
		!defined($g_ktpCaptureSequences{$key}));
	return if ($marker eq "manifest" &&
		!defined($g_ktpAcceptedCaptureManifests{$key}));
	%g_ktpCaptureSequences = ()
		if ($marker eq "manifest" && scalar(keys %g_ktpCaptureSequences) >= 512 &&
			!defined($g_ktpCaptureSequences{$key}));
	if ($marker eq "manifest" && !defined($g_ktpCaptureSequences{$key})) {
		$g_ktpCaptureSequences{$key} = {
			seq => {}, received => 0, types => {}, rejected => {},
			correlation_failures => {}, reject_reasons => {}
		};
	}
	my $state = $g_ktpCaptureSequences{$key};
	my $seq = int($sequence);

	# Continuity is tracked per event type, not once for the whole (server,
	# match, half). The shared counter is real (ksc_next_sequence() in
	# ktp_stats_capture.inc numbers every stream), but a top-level
	# {first,last,gaps} conflated "this one stream's flush cadence differs
	# from the shared 5s ring" with "every stream lost or reordered data."
	# The wave-0 shot stream flushes its own buffer every 1s (KTPAMXX#102);
	# under the old shared state its cadence alone made all twelve streams'
	# ktp_capture_health rows read unhealthy even though every stream's
	# emitted == daemon_received (confirmed via Lane B, 2026-09-11 — see
	# runs/34659242759). Same root class as the 1.19.3 shot-stream saga:
	# a stream on a different cadence than the rest, sharing one sequence
	# space. manifest/health are metadata about the streams, not a stream
	# of their own — they never get their own ktp_capture_health row, so
	# they don't get (and can't skew) a per-type slot.
	if ($marker ne "manifest" && $marker ne "health") {
		my $slot = ($state->{seq}{$marker} ||= {
			first => undef, last => undef, gaps => 0, duplicate_or_reordered => 0,
		});
		if (!defined($slot->{first})) {
			$slot->{first} = $seq;
			if ($seq > 1) {
				$slot->{gaps} += $seq - 1;
				ktpNoteMissingSequences($slot, $marker, $matchid, $half, 1, $seq - 1);
			}
			$slot->{last} = $seq;
		} elsif ($seq > $slot->{last}) {
			$slot->{gaps} += $seq - $slot->{last} - 1;
			ktpNoteMissingSequences($slot, $marker, $matchid, $half,
				$slot->{last} + 1, $seq - 1);
			$slot->{last} = $seq;
		} elsif (delete(($slot->{missing} ||= {})->{$seq})) {
			# A sequence we had asked the producer to resend (or a late
			# original of one). The gap is closed; the marker is data, not a
			# duplicate, and dispatch handles it normally.
			$slot->{gaps}-- if ($slot->{gaps} > 0);
			$slot->{repaired}++;
		} else {
			$slot->{duplicate_or_reordered}++;
		}
		$state->{received}++;
		$state->{types}{$marker} = ($state->{types}{$marker} || 0) + 1;
	}
}

# The reason a marker was refused already exists at every rejection site as the
# status string, and it was discarded: correlation_failure_count was the only
# reason ktp_capture_health carried, so most of a lost half arrived with every
# reason column at zero and nothing on the box said why.
#
# Normalised rather than stored verbatim. Two status strings interpolate an
# internal player id and a raw position, so a verbatim reason would put
# per-player values in a health row.
#
# $KTP_REJECT_REASON_MAX_DISTINCT and _MAX_LEN are declared above the main loop
# with the resend tunables -- a file-scope assignment down here never runs
# (scripts/selftest-no-code-after-main-loop.pl).

sub ktpNormalizeRejectReason
{
	my ($reason) = @_;
	return "unspecified" if (!defined($reason) || $reason eq "");
	# Identity scrub runs BEFORE truncation: a quoted literal is the payload
	# value that failed, and `for player=<id>` names a player.
	$reason =~ s/\bfor player=\d+//g;
	$reason =~ s/'[^']*'//g;
	$reason =~ s/\bSTEAM_\S+//g;
	$reason =~ s/\b7656\d{13}\b//g;
	$reason =~ s/\s+/ /g;
	$reason =~ s/\s*:\s*/: /g;
	$reason =~ s/^\s+//;
	$reason =~ s/[\s:]+$//;
	$reason = substr($reason, 0, $KTP_REJECT_REASON_MAX_LEN);
	return $reason eq "" ? "unspecified" : $reason;
}

# Bounded on purpose: a malformed stream would otherwise mint one reason per
# marker and the column grows with the flood it exists to describe.
sub ktpNoteRejectReason
{
	my ($state, $marker, $reason) = @_;
	my $bucket = ($state->{reject_reasons}{$marker} ||= {});
	my $key = ktpNormalizeRejectReason($reason);
	$key = "other"
		if (!exists($bucket->{$key}) &&
			scalar(keys %{$bucket}) >= $KTP_REJECT_REASON_MAX_DISTINCT);
	$bucket->{$key} = ($bucket->{$key} || 0) + 1;
}

# Compact, deterministic encoding for the health row: reason=count, most
# frequent first, name-ordered on a tie so two identical halves produce
# identical bytes. `=` and `;` are stripped from a reason rather than escaped --
# no status string contains either, and a parser that cannot be confused beats
# one that has to be correct.
sub ktpFormatRejectReasons
{
	my ($bucket, $budget) = @_;
	return undef if (!defined($bucket) || !scalar(keys %{$bucket}));
	$budget = 255 if (!defined($budget));
	my @ordered = sort { $bucket->{$b} <=> $bucket->{$a} || $a cmp $b }
		keys %{$bucket};
	my $out = "";
	for my $reason (@ordered) {
		my $clean = $reason;
		$clean =~ s/[=;]//g;
		my $part = ($out eq "" ? "" : ";") . $clean . "=" . int($bucket->{$reason});
		last if (length($out) + length($part) > $budget);
		$out .= $part;
	}
	return $out eq "" ? undef : $out;
}

sub ktpRejectCaptureMarker
{
	my ($marker, $properties, $correlation_failure, $reason) = @_;
	return if (!defined($properties) || ref($properties) ne "HASH");
	my ($matchid, $half) = ($properties->{matchid}, $properties->{half});
	return if (!defined($matchid) || $matchid eq "" || $matchid eq "-" ||
		!defined($half) || $half !~ /^\d+$/);
	my $key = join("\x1e", $s_addr, $matchid, int($half));
	return if (!defined($g_ktpCaptureSequences{$key}));
	my $state = $g_ktpCaptureSequences{$key};
	$state->{rejected}{$marker} = ($state->{rejected}{$marker} || 0) + 1;
	ktpNoteRejectReason($state, $marker, $reason);
	if ($correlation_failure) {
		$state->{correlation_failures}{$marker} =
			($state->{correlation_failures}{$marker} || 0) + 1;
	}
}

# Semantic rejection after an exact envelope should appear in health without
# trusting its sequence enough to move the gap/high-water state. This helper is
# observation-only and cannot allocate an unmanifested context.
sub ktpRejectUnobservedCaptureMarker
{
	my ($marker, $properties, $correlation_failure, $reason) = @_;
	my $key = ktpCaptureContextKey($properties);
	return if (!defined($key) || !defined($g_ktpCaptureSequences{$key}));
	my $state = $g_ktpCaptureSequences{$key};
	$state->{received}++;
	$state->{types}{$marker} = ($state->{types}{$marker} || 0) + 1;
	$state->{rejected}{$marker} = ($state->{rejected}{$marker} || 0) + 1;
	ktpNoteRejectReason($state, $marker, $reason);
	if ($correlation_failure) {
		$state->{correlation_failures}{$marker} =
			($state->{correlation_failures}{$marker} || 0) + 1;
	}
}
# BEGIN KTP CAPTURE GAP REPAIR
# The transport is one-way UDP over the public internet and loses ~0.1% of
# markers (measured 2026-09-18 on schema-24 servers: gaps == lost, no
# reorder, no kernel drops on this host). The producer keeps a short
# retention ring of what it emitted; when a per-type sequence gap appears
# the daemon asks for the missing sequences over the rcon session it already
# holds, coalesced per (server, stream) and rate-limited, never one rcon per
# gap: GoldSrc rcon is two blocking round trips.
our %g_ktpResendQueue;      # $s_addr -> marker -> { matchid, half, seqs => {seq => 1} }
our %g_ktpResendLastSent;   # $s_addr -> epoch of last rcon sent

sub ktpNoteMissingSequences
{
	my ($slot, $marker, $matchid, $half, $from, $to) = @_;
	return if ($to < $from || $to - $from + 1 > $KTP_RESEND_MAX_PER_GAP);
	my $missing = ($slot->{missing} ||= {});
	return if (scalar(keys %{$missing}) >= $KTP_RESEND_MAX_MISSING);
	my $queue = ($g_ktpResendQueue{$s_addr}{$marker} ||=
		{ matchid => $matchid, half => int($half), seqs => {} });
	# A new half supersedes anything still queued for the old one.
	if ($queue->{matchid} ne $matchid || $queue->{half} != int($half)) {
		%{$queue} = (matchid => $matchid, half => int($half), seqs => {});
	}
	for my $seq ($from .. $to) {
		$missing->{$seq} = 1;
		$queue->{seqs}{$seq} = 1;
	}
}

# Called once per drain cycle from the main loop, after the packets are
# processed. One rcon per server per cycle at most, one command per stream.
sub ktpFlushResendRequests
{
	my $now = time();
	for my $addr (keys %g_ktpResendQueue) {
		my $streams = $g_ktpResendQueue{$addr};
		next if (!scalar(keys %{$streams}));
		next if (($g_ktpResendLastSent{$addr} || 0) + $KTP_RESEND_MIN_INTERVAL > $now);
		my $server = $g_servers{$addr};
		if (!$server || !$server->{rcon_obj}) {
			delete $g_ktpResendQueue{$addr};
			next;
		}
		for my $marker (keys %{$streams}) {
			my $queue = $streams->{$marker};
			my @seqs = sort { $a <=> $b } keys %{$queue->{seqs}};
			next if (!@seqs);
			my @batch = splice(@seqs, 0, $KTP_RESEND_MAX_PER_CMD);
			delete @{$queue->{seqs}}{@batch};
			# Quoted: the engine tokenizer (COM_Parse) makes ',' its own token, so an
			# unquoted list reaches the handler's read_argv(2) as its first sequence only.
			$server->dorcon("ktp_capture_resend $marker \"" . join(",", @batch) . "\"");
			delete $streams->{$marker} if (!scalar(keys %{$queue->{seqs}}));
		}
		$g_ktpResendLastSent{$addr} = $now;
		delete $g_ktpResendQueue{$addr} if (!scalar(keys %{$streams}));
	}
}

# A resent line carries (resent "1"). It is admitted only while its sequence
# is still missing; a late original that already closed the gap makes the
# resend redundant, and handling it would double-insert on tables with no
# producer-sequence key. Returns 1 when the line must be dropped.
sub ktpResentLineIsRedundant
{
	my ($line) = @_;
	return 0 if ($line !~ /\(resent "1"\)/);
	my ($matchid) = $line =~ /\(matchid "([^"]*)"\)/;
	my ($half) = $line =~ /\(half "(\d+)"\)/;
	my ($seq) = $line =~ /\(sequence "(\d+)"\)/;
	return 1 if (!defined($matchid) || !defined($half) || !defined($seq));
	my $marker;
	if ($line =~ /^KTP_([A-Z_]+) /) {
		my %by_prefix = (OBJECTIVE_ATTEMPT => "objective_attempt",
			GRENADE_ENTITY => "grenade_entity", FLAG_POSITION => "flag_position",
			FLAG_STATE => "flag_state", SCORE_EVENT => "score", DUEL => "duel",
			PLAYER_STATE => "player_state", GRENADE_THROW => "grenade_throw");
		$marker = $by_prefix{$1};
	} elsif ($line =~ /triggered "([a-z_]+)"/) {
		my %by_trigger = (damage => "damage", life_boundary => "life",
			position_sample => "position", frag_context => "frag", assist => "assist",
			cap_break => "break", break_context => "break",
			team_membership => "team_membership", shot => "shot",
			move_census => "move", aim_vis => "aim_vis",
			shot_miss => "shot_miss");
		$marker = $by_trigger{$1};
	}
	return 1 if (!defined($marker));
	my $key = join("\x1e", $s_addr, $matchid, int($half));
	my $slot = (($g_ktpCaptureSequences{$key} || {})->{seq} || {})->{$marker};
	return 1 if (!$slot || !$slot->{missing} || !$slot->{missing}{$seq});
	return 0;
}
# END KTP CAPTURE GAP REPAIR
# END KTP CAPTURE SEQUENCE OBSERVATION

# BEGIN KTP WAVE-1 OPTIONAL FIELD HELPERS
# Wave 1 (ENGINE_STATS_EXPANSION_PLAN_20260909.md) adds optional numeric fields
# to existing streams. A pre-wave-1 producer omits them and a garbled marker
# sends junk; both land as NULL. Never a fabricated 0 -- 0 is a real value for
# every one of these (0 % progress, 0 shots, heading 0).
sub ktpIntOrNull {
	my ($v) = @_;
	return (defined($v) && $v =~ /^-?\d+\z/) ? int($v) : "NULL";
}
sub ktpNumOrNull {
	my ($v) = @_;
	return (defined($v) && $v =~ /^-?\d+(?:\.\d+)?\z/) ? ($v + 0) : "NULL";
}
# Producer sentinels for "no value" (cap progress -1 = no timer, first_shot_delay
# -1 = never fired) are stored as NULL, not as a negative that averages wrong.
sub ktpNonNegOrNull {
	my ($v) = @_;
	my $n = ktpNumOrNull($v);
	return ($n eq "NULL" || $n < 0) ? "NULL" : $n;
}
# Angles: -999 is the producer's own "unreadable" sentinel, stored as NULL.
sub ktpAngleOrNull {
	my ($v) = @_;
	my $n = ktpNumOrNull($v);
	return ($n eq "NULL" || $n <= -999) ? "NULL" : $n;
}
# Causal parent links carry a producer_sequence, where 0 already means
# untracked -- so a stored 0 could not be told from a real untracked parent.
# Only a positive integer is a parent; everything else is an honest absence.
sub ktpLinkSeqOrNull {
	my ($v) = @_;
	return (defined($v) && $v =~ /^\d+\z/ && $v > 0) ? ($v + 0) : "NULL";
}
# END KTP WAVE-1 OPTIONAL FIELD HELPERS

# BEGIN KTP CAPTURE MANIFEST VALIDATION
sub ktpValidateCaptureManifestPayload
{
	my ($p) = @_;
	return "invalid payload" if (!defined($p) || ref($p) ne "HASH");
	for my $required (qw(matchid half map producer producer_version schema
		capabilities position_interval buffer_entries life_buffer_entries sequence event_epoch)) {
		return "missing $required"
			if (!defined($p->{$required}) || $p->{$required} eq "");
	}
	return "invalid matchid"
		if (length($p->{matchid}) > 64 ||
			$p->{matchid} !~ /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$/);
	return "invalid half"
		if ($p->{half} !~ /^\d+$/ || $p->{half} < 1 || $p->{half} > 255);
	return "invalid map"
		if (length($p->{map}) > 32 ||
			$p->{map} !~ /^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$/);
	return "invalid producer" if ($p->{producer} ne "stats_logging");
	return "invalid producer_version"
		if ($p->{producer_version} !~ /^\d+\.\d+\.\d+(?:[-+][A-Za-z0-9.-]+)?$/);
	# A refused manifest takes every gated stream down for that half, not just
	# the one whose shape changed -- a producer must never ship ahead of this list.
	# 25 drops shooter_punch_pitch/yaw from shot; doEvent_KTPShot already stores
	# an absent field as NULL, so 25 authorizes exactly what 24 does. 26 adds
	# hitgroup and the rewind group to shot and retires trace_start_off; no
	# stream is added or required, so it too authorizes what 24 does.
	return "unsupported schema"
		if ($p->{schema} !~ /^\d+$/ ||
			(int($p->{schema}) != 21 && int($p->{schema}) != 22 &&
			 int($p->{schema}) != 23 && int($p->{schema}) != 24 &&
			 int($p->{schema}) != 25 && int($p->{schema}) != 26));
	# KTP: map_revision fields are unconditional in ksc_emit_manifest (not
	# schema-gated on the plugin side), so every schema from 23 onward carries
	# them -- >= 23, not == 23, or a schema-24 manifest (wave 0, "shot") would
	# be rejected outright by the branch below on its very first field.
	if (int($p->{schema}) >= 23) {
		return "invalid map_revision_algorithm"
			if (!defined($p->{map_revision_algorithm}) ||
				$p->{map_revision_algorithm} ne "sha256");
		return "invalid map_revision"
			if (!defined($p->{map_revision}) ||
				$p->{map_revision} !~ /^[0-9a-f]{64}$/);
	} elsif (defined($p->{map_revision_algorithm}) || defined($p->{map_revision})) {
		return "map revision fields require schema 23";
	}
	# The value itself is never a reason to refuse: persistence stores a malformed
	# ceiling as NULL, while a refused manifest would drop the whole half.
	return "sv_maxunlag requires schema 26"
		if (defined($p->{sv_maxunlag}) && int($p->{schema}) < 26);
	return "invalid position_interval"
		if ($p->{position_interval} !~ /^\d+(?:\.\d+)?$/ ||
			($p->{position_interval} + 0) != 2);
	for my $field (qw(buffer_entries life_buffer_entries sequence event_epoch)) {
		return "invalid $field"
			if ($p->{$field} !~ /^[1-9]\d{0,18}$/);
	}
	return "invalid buffer_entries" if ($p->{buffer_entries} > 65535);
	return "invalid life_buffer_entries" if ($p->{life_buffer_entries} > 65535);

	my %capabilities;
	for my $capability (split(/,/, $p->{capabilities}, -1)) {
		return "invalid capabilities" if ($capability !~ /^[a-z][a-z0-9_]{0,31}$/);
		return "duplicate capability $capability" if ($capabilities{$capability}++);
	}
	my @required_capabilities = int($p->{schema}) == 21
		? qw(frag_context damage position assist life break flag_state flag_position
			team_membership sequence health)
		: int($p->{schema}) == 22
		? qw(frag_context damage position assist life break flag_state flag_position
			objective_attempt grenade_entity team_membership sequence health)
		: qw(frag_context damage position assist life break flag_state flag_position
			objective_attempt grenade_entity team_membership position_state map_revision
			sequence health);
	for my $required (@required_capabilities) {
		return "missing capability $required" if (!$capabilities{$required});
	}
	return "";
}
# END KTP CAPTURE MANIFEST VALIDATION

# BEGIN KTP CAPTURE MANIFEST PERSISTENCE
sub doEvent_KTPCaptureManifest
{
	my ($p) = @_;
	my $validation_error = ktpValidateCaptureManifestPayload($p);
	return "Capture manifest dropped: $validation_error"
		if ($validation_error ne "");

	my $server_id = $g_servers{$s_addr}->{'id'};
	my $map_revision_algorithm_sql = defined($p->{map_revision_algorithm})
		? "'".quoteSQL($p->{map_revision_algorithm})."'" : "NULL";
	my $map_revision_sql = defined($p->{map_revision})
		? "'".quoteSQL($p->{map_revision})."'" : "NULL";
	my $sv_maxunlag_sql = (defined($p->{sv_maxunlag}) &&
		$p->{sv_maxunlag} =~ /^\d{1,2}(?:\.\d{1,3})?$/) ? ($p->{sv_maxunlag} + 0) : "NULL";
	delete $g_ktpPendingLife{join("\x1e", $s_addr, $p->{matchid}, int($p->{half}))};
	delete $g_ktpPendingDamage{join("\x1e", $s_addr, $p->{matchid}, int($p->{half}))};
	my $rv = &execNonQuery("
		INSERT INTO ktp_capture_manifests
			(server_id, match_id, half, map_name, producer, producer_version,
			 schema_version, capabilities, position_interval, buffer_entries,
			 life_buffer_entries, map_revision_algorithm, map_revision_sha256,
			 sv_maxunlag, producer_sequence, event_epoch, event_time)
		VALUES (".int($server_id).", '".quoteSQL($p->{matchid})."', ".int($p->{half}).",
			'".quoteSQL($p->{map})."', '".quoteSQL($p->{producer})."',
			'".quoteSQL($p->{producer_version})."', ".int($p->{schema}).",
			'".quoteSQL($p->{capabilities})."', ".($p->{position_interval} + 0).",
			".int($p->{buffer_entries}).", ".int($p->{life_buffer_entries}).",
			$map_revision_algorithm_sql, $map_revision_sql, $sv_maxunlag_sql,
			".int($p->{sequence}).", ".int($p->{event_epoch}).",
			FROM_UNIXTIME(".int($p->{event_epoch})."))
		ON DUPLICATE KEY UPDATE map_name=VALUES(map_name),
			producer_version=VALUES(producer_version), schema_version=VALUES(schema_version),
			capabilities=VALUES(capabilities), position_interval=VALUES(position_interval),
			buffer_entries=VALUES(buffer_entries), life_buffer_entries=VALUES(life_buffer_entries),
			map_revision_algorithm=VALUES(map_revision_algorithm),
			map_revision_sha256=VALUES(map_revision_sha256),
			sv_maxunlag=VALUES(sv_maxunlag),
			producer_sequence=VALUES(producer_sequence), event_epoch=VALUES(event_epoch),
			event_time=VALUES(event_time)
	");
	return defined($rv) ? "Capture manifest recorded: match=$p->{matchid} half=$p->{half}" :
		"Capture manifest SQL failed";
}
# END KTP CAPTURE MANIFEST PERSISTENCE

# BEGIN KTP TELEMETRY 22 VALIDATION AND LEDGERS
sub ktpValidateObjectiveAttemptPayload
{
	my ($p) = @_;
	return "invalid payload" if (!defined($p) || ref($p) ne "HASH");
	for my $required (qw(kind matchid half map attempt_id flag_index flag_name
		capturing_team owner_before allies_in_zone axis_in_zone game_time
		event_epoch sequence)) {
		return "missing $required"
			if (!defined($p->{$required}) || $p->{$required} eq "");
	}
	my $clock_error = ktpValidateProducerEventClock(
		$p->{matchid}, $p->{half}, $p->{game_time}, $p->{event_epoch});
	return $clock_error if ($clock_error ne "");
	return "invalid map"
		if (length($p->{map}) > 32 ||
			$p->{map} !~ /^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$/);
	return "invalid event kind"
		if ($p->{kind} !~ /^(?:start|complete|stop)$/);
	return "invalid attempt_id"
		if ($p->{attempt_id} !~ /^[1-9]\d{0,18}$/);
	return "invalid sequence"
		if ($p->{sequence} !~ /^[1-9]\d{0,18}$/);
	return "invalid start attempt_id"
		if ($p->{kind} eq "start" && $p->{attempt_id} != $p->{sequence});
	return "invalid terminal attempt_id"
		if ($p->{kind} ne "start" && $p->{attempt_id} >= $p->{sequence});
	return "invalid flag_index"
		if ($p->{flag_index} !~ /^\d+$/ || $p->{flag_index} > 31);
	return "invalid flag_name"
		if (length($p->{flag_name}) > 64 ||
			$p->{flag_name} =~ /[\x00-\x1f\x7f\"]|^$/);
	return "invalid capturing_team"
		if ($p->{capturing_team} !~ /^[12]$/);
	return "invalid owner_before"
		if ($p->{owner_before} !~ /^[0-2]$/);
	return "capturing team already owns objective"
		if ($p->{owner_before} == $p->{capturing_team});
	for my $field (qw(allies_in_zone axis_in_zone)) {
		return "invalid $field"
			if ($p->{$field} !~ /^\d+$/ || $p->{$field} > 32);
	}
	if ($p->{kind} ne "stop") {
		return "stop_reason is only valid on stop"
			if (defined($p->{stop_reason}) && $p->{stop_reason} ne "");
	} else {
		return "invalid stop_reason"
			if (!defined($p->{stop_reason}) ||
				$p->{stop_reason} !~ /^(?:capture_stopped|context_reset)$/);
	}
	if ($p->{kind} eq "start") {
		my $capturing_count = $p->{capturing_team} == 1
			? $p->{allies_in_zone} : $p->{axis_in_zone};
		return "capturing team has no player in zone" if ($capturing_count < 1);
	}
	return "";
}

sub ktpValidateGrenadeEntityPayload
{
	my ($p) = @_;
	return "invalid payload" if (!defined($p) || ref($p) ne "HASH");
	for my $required (qw(kind matchid half map entindex serial weapon_id
		weapon_type owner position game_time event_epoch sequence)) {
		return "missing $required"
			if (!defined($p->{$required}) || $p->{$required} eq "");
	}
	my $clock_error = ktpValidateProducerEventClock(
		$p->{matchid}, $p->{half}, $p->{game_time}, $p->{event_epoch});
	return $clock_error if ($clock_error ne "");
	return "invalid map"
		if (length($p->{map}) > 32 ||
			$p->{map} !~ /^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$/);
	return "invalid entity kind"
		if ($p->{kind} !~ /^(?:tracked|removed)$/);
	return "invalid entindex"
		if ($p->{entindex} !~ /^[1-9]\d*$/ || $p->{entindex} > 8191);
	return "invalid serial"
		if ($p->{serial} !~ /^[1-9]\d*$/ || $p->{serial} > 2147483647);
	return "invalid sequence"
		if ($p->{sequence} !~ /^[1-9]\d{0,18}$/);
	my %weapons = (13 => "handgrenade", 14 => "stickgrenade", 36 => "mills_bomb");
	return "unsupported grenade weapon_id"
		if ($p->{weapon_id} !~ /^\d+$/ || !exists($weapons{int($p->{weapon_id})}));
	return "weapon id/type mismatch"
		if ($p->{weapon_type} ne $weapons{int($p->{weapon_id})});
	return "invalid owner marker"
		if (length($p->{owner}) > 255 || $p->{owner} =~ /[\r\n\x00]/);
	return "invalid position"
		if ($p->{position} !~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/);
	for my $coordinate ($1, $2, $3) {
		return "position outside MEDIUMINT range"
			if ($coordinate < -8388608 || $coordinate > 8388607);
	}
	return "";
}

sub ktpTelemetryValueEqual
{
	my ($field, $left, $right) = @_;
	return 1 if (!defined($left) && !defined($right));
	return 0 if (!defined($left) || !defined($right));
	return sprintf("%.2f", $left + 0) eq sprintf("%.2f", $right + 0)
		if ($field eq "game_time");
	return int($left) == int($right)
		if ($field =~ /^(?:half|attempt_id|lifecycle_slot|flag_index|capturing_team|owner_before|allies_in_zone|axis_in_zone|event_epoch|producer_sequence|entindex|serial|weapon_id|owner_player_id|owner_engine_userid|pos_x|pos_y|pos_z)$/);
	return "$left" eq "$right";
}

sub ktpTelemetryRowEqual
{
	my ($row, $incoming, @fields) = @_;
	for my $field (@fields) {
		return 0 if (!ktpTelemetryValueEqual(
			$field, $row->{$field}, $incoming->{$field}));
	}
	return 1;
}

sub ktpObjectiveExistingDisposition
{
	my ($server_id, $incoming) = @_;
	my @all_fields = qw(match_id half map_name attempt_id event_kind lifecycle_slot
		flag_index flag_name capturing_team owner_before allies_in_zone axis_in_zone
		stop_reason game_time event_epoch producer_sequence);
	my @stable_fields = qw(match_id half map_name attempt_id flag_index flag_name
		capturing_team owner_before);
	my $existing = &doQuery("
		SELECT match_id, half, map_name, attempt_id, event_kind, lifecycle_slot,
		       flag_index, flag_name, capturing_team, owner_before,
		       allies_in_zone, axis_in_zone, stop_reason, game_time,
		       event_epoch, producer_sequence
		FROM ktp_objective_attempt_events
		WHERE server_id = ".int($server_id)."
		  AND match_id = '".&quoteSQL($incoming->{match_id})."'
		  AND half = ".int($incoming->{half})."
		  AND (attempt_id = ".int($incoming->{attempt_id})."
		       OR producer_sequence = ".int($incoming->{producer_sequence}).")
		ORDER BY lifecycle_slot
	");
	return "lookup_failed" if (!$existing);
	while (my $row = $existing->fetchrow_hashref()) {
		if (ktpTelemetryValueEqual("producer_sequence",
				$row->{producer_sequence}, $incoming->{producer_sequence}) ||
			ktpTelemetryValueEqual("lifecycle_slot",
				$row->{lifecycle_slot}, $incoming->{lifecycle_slot})) {
			my $disposition = ktpTelemetryRowEqual($row, $incoming, @all_fields)
				? "duplicate" : "slot_conflict";
			$existing->finish();
			return $disposition;
		}
		if (!ktpTelemetryRowEqual($row, $incoming, @stable_fields)) {
			$existing->finish();
			return "identity_conflict";
		}
	}
	$existing->finish();
	return "none";
}

sub ktpGrenadeExistingDisposition
{
	my ($server_id, $incoming) = @_;
	my @all_fields = qw(match_id half map_name entity_kind lifecycle_slot entindex
		serial weapon_id weapon_type owner_player_id owner_engine_userid pos_x pos_y pos_z
		game_time event_epoch producer_sequence);
	my @stable_fields = qw(match_id half map_name entindex serial weapon_id weapon_type
		owner_player_id owner_engine_userid);
	my $existing = &doQuery("
		SELECT match_id, half, map_name, entity_kind, lifecycle_slot, entindex,
		       serial, weapon_id, weapon_type, owner_player_id,
		       owner_engine_userid, pos_x, pos_y, pos_z, game_time,
		       event_epoch, producer_sequence
		FROM ktp_grenade_entity_events
		WHERE server_id = ".int($server_id)."
		  AND match_id = '".&quoteSQL($incoming->{match_id})."'
		  AND half = ".int($incoming->{half})."
		  AND ((entindex = ".int($incoming->{entindex})."
		        AND serial = ".int($incoming->{serial}).")
		       OR producer_sequence = ".int($incoming->{producer_sequence}).")
		ORDER BY lifecycle_slot
	");
	return "lookup_failed" if (!$existing);
	while (my $row = $existing->fetchrow_hashref()) {
		if (ktpTelemetryValueEqual("producer_sequence",
				$row->{producer_sequence}, $incoming->{producer_sequence}) ||
			ktpTelemetryValueEqual("lifecycle_slot",
				$row->{lifecycle_slot}, $incoming->{lifecycle_slot})) {
			my $disposition = ktpTelemetryRowEqual($row, $incoming, @all_fields)
				? "duplicate" : "slot_conflict";
			$existing->finish();
			return $disposition;
		}
		if (!ktpTelemetryRowEqual($row, $incoming, @stable_fields)) {
			$existing->finish();
			return "identity_conflict";
		}
	}
	$existing->finish();
	return "none";
}

sub doEvent_KTPObjectiveAttempt
{
	my ($p) = @_;
	delete $p->{"_ktp_correlation_failure"} if (defined($p));
	my $validation_error = ktpValidateObjectiveAttemptPayload($p);
	if ($validation_error ne "") {
		&printEvent("KTP_OBJECTIVE_ATTEMPT_DROP",
			"Objective attempt dropped: $validation_error", 1, 1);
		return "Objective attempt dropped: $validation_error";
	}

	my ($half, $map, $context_error, $context_source) =
		ktpResolveValidatedProducerEventContext(
			$p->{matchid}, $p->{half}, $p->{game_time}, $p->{event_epoch});
	if ($context_error ne "" || $map ne $p->{map}) {
		my $error = $context_error ne "" ? $context_error : "producer map disagrees with interval";
		$p->{"_ktp_correlation_failure"} = 1;
		&printEvent("KTP_OBJECTIVE_ATTEMPT_DROP",
			"Objective attempt dropped: $error (match=$p->{matchid} attempt=$p->{attempt_id})",
			1, 1);
		return "Objective attempt dropped: $error";
	}

	my $server_id = $g_servers{$s_addr}->{'id'};
	my $slot = $p->{kind} eq "start" ? 0 : 1;
	my $stop_reason = $p->{kind} eq "stop" ? $p->{stop_reason} : undef;
	my %incoming = (
		match_id => $p->{matchid}, half => int($half), map_name => $map,
		attempt_id => int($p->{attempt_id}), event_kind => $p->{kind},
		lifecycle_slot => $slot, flag_index => int($p->{flag_index}),
		flag_name => $p->{flag_name}, capturing_team => int($p->{capturing_team}),
		owner_before => int($p->{owner_before}),
		allies_in_zone => int($p->{allies_in_zone}),
		axis_in_zone => int($p->{axis_in_zone}), stop_reason => $stop_reason,
		game_time => sprintf("%.2f", $p->{game_time} + 0),
		event_epoch => int($p->{event_epoch}),
		producer_sequence => int($p->{sequence}),
	);
	my $disposition = ktpObjectiveExistingDisposition($server_id, \%incoming);
	return "Objective attempt dropped: existing-row lookup failed"
		if ($disposition eq "lookup_failed");
	return "Objective attempt duplicate ignored: match=$p->{matchid} half=$half attempt=$p->{attempt_id} kind=$p->{kind}"
		if ($disposition eq "duplicate");
	return "Objective attempt conflict rejected: immutable sequence or lifecycle slot differs"
		if ($disposition eq "slot_conflict");
	return "Objective attempt conflict rejected: lifecycle identity differs"
		if ($disposition eq "identity_conflict");

	my $stop_reason_sql = defined($stop_reason)
		? "'".&quoteSQL($stop_reason)."'" : "NULL";
	my $rv = &execNonQuery("
		INSERT INTO ktp_objective_attempt_events
			(server_id, match_id, half, map_name, attempt_id, event_kind,
			 lifecycle_slot, flag_index, flag_name, capturing_team, owner_before,
			 allies_in_zone, axis_in_zone, stop_reason, progress, peak_progress,
			 timetocap, round_time_left, game_time, event_epoch,
			 producer_sequence, event_time)
		VALUES
			(".int($server_id).", '".&quoteSQL($p->{matchid})."', ".int($half).",
			 '".&quoteSQL($map)."', ".int($p->{attempt_id}).",
			 '".&quoteSQL($p->{kind})."', $slot, ".int($p->{flag_index}).",
			 '".&quoteSQL($p->{flag_name})."', ".int($p->{capturing_team}).",
			 ".int($p->{owner_before}).", ".int($p->{allies_in_zone}).",
			 ".int($p->{axis_in_zone}).", $stop_reason_sql,
			 ".ktpNonNegOrNull($p->{progress}).", ".ktpNonNegOrNull($p->{peak_progress}).",
			 ".ktpNumOrNull($p->{timetocap}).", ".ktpNumOrNull($p->{round_time_left}).",
			 ".sprintf("%.2f", $p->{game_time} + 0).", ".int($p->{event_epoch}).",
			 ".int($p->{sequence}).", FROM_UNIXTIME(".int($p->{event_epoch})."))
	");
	if (!defined($rv)) {
		# A second writer can win the unique-key race after the preselect. Re-read
		# the complete immutable row before deciding whether the DB error was an
		# exact replay or a real conflict/failure.
		$disposition = ktpObjectiveExistingDisposition($server_id, \%incoming);
		return "Objective attempt SQL insert failed and the re-read failed too"
			if ($disposition eq "lookup_failed");
		return "Objective attempt duplicate ignored after concurrent insert: match=$p->{matchid} half=$half attempt=$p->{attempt_id} kind=$p->{kind}"
			if ($disposition eq "duplicate");
		return "Objective attempt conflict rejected after concurrent insert"
			if ($disposition ne "none");
		return "Objective attempt SQL insert failed";
	}
	return "Objective attempt logged: match=$p->{matchid} half=$half attempt=$p->{attempt_id} kind=$p->{kind} context=$context_source";
}

sub doEvent_KTPGrenadeEntity
{
	my ($p, $owner_player_id, $owner_engine_userid) = @_;
	delete $p->{"_ktp_correlation_failure"} if (defined($p));
	my $validation_error = ktpValidateGrenadeEntityPayload($p);
	if ($validation_error ne "") {
		&printEvent("KTP_GRENADE_ENTITY_DROP",
			"Grenade entity dropped: $validation_error", 1, 1);
		return "Grenade entity dropped: $validation_error";
	}
	return "Grenade entity dropped: invalid resolved owner"
		if (!defined($owner_player_id) || $owner_player_id !~ /^[1-9]\d*$/ ||
			!defined($owner_engine_userid) || $owner_engine_userid !~ /^\d+$/);

	my ($half, $map, $context_error, $context_source) =
		ktpResolveValidatedProducerEventContext(
			$p->{matchid}, $p->{half}, $p->{game_time}, $p->{event_epoch});
	if ($context_error ne "" || $map ne $p->{map}) {
		my $error = $context_error ne "" ? $context_error : "producer map disagrees with interval";
		$p->{"_ktp_correlation_failure"} = 1;
		&printEvent("KTP_GRENADE_ENTITY_DROP",
			"Grenade entity dropped: $error (match=$p->{matchid} entity=$p->{entindex}/$p->{serial})",
			1, 1);
		return "Grenade entity dropped: $error";
	}
	$p->{position} =~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/;
	my ($x, $y, $z) = (int($1), int($2), int($3));
	my $server_id = $g_servers{$s_addr}->{'id'};
	my $slot = $p->{kind} eq "tracked" ? 0 : 1;
	my %incoming = (
		match_id => $p->{matchid}, half => int($half), map_name => $map,
		entity_kind => $p->{kind}, lifecycle_slot => $slot,
		entindex => int($p->{entindex}), serial => int($p->{serial}),
		weapon_id => int($p->{weapon_id}), weapon_type => $p->{weapon_type},
		owner_player_id => int($owner_player_id),
		owner_engine_userid => int($owner_engine_userid),
		pos_x => $x, pos_y => $y, pos_z => $z,
		game_time => sprintf("%.2f", $p->{game_time} + 0),
		event_epoch => int($p->{event_epoch}),
		producer_sequence => int($p->{sequence}),
	);
	my $disposition = ktpGrenadeExistingDisposition($server_id, \%incoming);
	return "Grenade entity dropped: existing-row lookup failed"
		if ($disposition eq "lookup_failed");
	return "Grenade entity duplicate ignored: match=$p->{matchid} half=$half entity=$p->{entindex}/$p->{serial} kind=$p->{kind}"
		if ($disposition eq "duplicate");
	return "Grenade entity conflict rejected: immutable sequence or lifecycle slot differs"
		if ($disposition eq "slot_conflict");
	return "Grenade entity conflict rejected: lifecycle identity differs"
		if ($disposition eq "identity_conflict");

	my $rv = &execNonQuery("
		INSERT INTO ktp_grenade_entity_events
			(server_id, match_id, half, map_name, entity_kind, lifecycle_slot,
			 entindex, serial, weapon_id, weapon_type, owner_player_id,
			 owner_engine_userid, pos_x, pos_y, pos_z, game_time, event_epoch,
			 producer_sequence, event_time)
		VALUES
			(".int($server_id).", '".&quoteSQL($p->{matchid})."', ".int($half).",
			 '".&quoteSQL($map)."', '".&quoteSQL($p->{kind})."', $slot,
			 ".int($p->{entindex}).", ".int($p->{serial}).", ".int($p->{weapon_id}).",
			 '".&quoteSQL($p->{weapon_type})."', ".int($owner_player_id).",
			 ".int($owner_engine_userid).", $x, $y, $z,
			 ".sprintf("%.2f", $p->{game_time} + 0).", ".int($p->{event_epoch}).",
			 ".int($p->{sequence}).", FROM_UNIXTIME(".int($p->{event_epoch})."))
	");
	if (!defined($rv)) {
		$disposition = ktpGrenadeExistingDisposition($server_id, \%incoming);
		return "Grenade entity SQL insert failed and the re-read failed too"
			if ($disposition eq "lookup_failed");
		return "Grenade entity duplicate ignored after concurrent insert: match=$p->{matchid} half=$half entity=$p->{entindex}/$p->{serial} kind=$p->{kind}"
			if ($disposition eq "duplicate");
		return "Grenade entity conflict rejected after concurrent insert"
			if ($disposition ne "none");
		return "Grenade entity SQL insert failed";
	}
	return "Grenade entity logged: match=$p->{matchid} half=$half entity=$p->{entindex}/$p->{serial} kind=$p->{kind} context=$context_source";
}
# END KTP TELEMETRY 22 VALIDATION AND LEDGERS

# BEGIN KTP CAPTURE HEALTH VALIDATION
sub ktpValidateCaptureHealthPayload
{
	my ($p) = @_;
	# Every stream ksc_emit_health loops over. It loops over the plugin's whole
	# event enum, so a plugin that GAINS a stream emits a health row for it --
	# and a row whose type is missing here is rejected outright, taking that
	# stream's attempted/enqueued/dropped/emitted accounting with it. The stream
	# itself keeps working, so the loss is invisible except as a health row that
	# never arrives: exactly the shape of a dead producer.
	#
	# `shot` (schema 24, KTPAMXX #102) was added to the four other daemon-side
	# whitelists and missed here, which would have left the highest-volume new
	# stream with no drop detection at all -- and the wave-0 canary reads this
	# table, per stream, to decide whether the rollout is safe.
	my %allowed = map { $_ => 1 } qw(life damage position frag assist break flag_state flag_position objective_attempt grenade_entity team_membership shot score duel player_state grenade_throw move aim_vis shot_miss);
	return "invalid matchid"
		if (!defined($p->{matchid}) || length($p->{matchid}) > 64 ||
			$p->{matchid} !~ /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$/);
	return "invalid event type"
		if (!defined($p->{event_type}) || !$allowed{$p->{event_type}});
	for my $required (qw(half attempted enqueued dropped emitted
		sequence_first sequence_last sequence event_epoch)) {
		return "invalid $required"
			if (!defined($p->{$required}) || $p->{$required} !~ /^\d+$/);
	}
	return "invalid half" if ($p->{half} < 1 || $p->{half} > 255);
	return "invalid sequence" if ($p->{sequence} < 1);
	return "invalid event_epoch" if ($p->{event_epoch} < 1);
	return "";
}

# In the ledgers, a stream whose producer wiring is broken is byte-identical to
# a stream awaiting gameplay, so a declared stream that attempted nothing across
# an otherwise-busy half must say so loudly at health time rather than persist
# another silent zero.
sub ktpCaptureHealthSilentStreamWarning
{
	my ($p, $manifest) = @_;
	# The marker count is dominated by the position stream's sampling cadence,
	# so the floor must clear what an aborted half accumulates from sampling
	# alone; below it the half was too empty for a zero to indict anything.
	return "" if (int($p->{sequence_last}) < 2000);
	# Health rows exist only in the capture contract, and the contract's sole
	# authorizer is an accepted manifest - so health without one is always a
	# wiring or authorization break. Judged once per half, on its first row.
	if (!defined($manifest)) {
		return "" if ($p->{event_type} ne "life");
		return "Capture health arrived with no accepted manifest for the half"
			. " (match=$p->{matchid} half=$p->{half}): the manifest was"
			. " dropped or never sent, so every manifest-gated stream is dark";
	}
	return "" if (int($p->{attempted}) != 0);
	my $type = $p->{event_type};
	# Only streams a half this busy cannot honestly finish without.
	# objective_attempt stays out (a map without area captures produces none),
	# and so do the legitimately sparse streams (assist, break, team_membership).
	my %always_active = map { $_ => 1 } qw(life damage frag);
	# `move` belongs in the MANIFEST-GATED set, not outside both: a stream named in
	# neither hash falls through the elsif below and returns "" unconditionally, so it
	# can go completely dark -- forward lost, capability skew, task never re-armed --
	# and nothing ever warns. That is the same miss as `shot` in the allow-list above.
	#
	# It belongs there rather than in always_active because the census is
	# capability-gated, so the manifest bit is what distinguishes "not authorised" from
	# "authorised and silent". And it is NOT a legitimately sparse stream: the producer
	# charges standing-still ground time, so every alive player in a tracked half emits
	# a row every window. Zero attempts on a busy half is a wiring loss, not a quiet one.
	#
	# `aim_vis` joins it for the same reason and one of its own: a half busy
	# enough to clear the floor above cannot honestly contain zero attempts,
	# because a sample is taken whenever the game's own aim trace lands on a live
	# enemy. Zero there is a wiring loss, not quiet play. It is NOT in
	# always_active because the stream is capability-gated, so the manifest bit
	# is what separates "not authorised" from "authorised and silent".
	my %manifest_gated = map { $_ => 1 } qw(grenade_entity position shot move aim_vis shot_miss);
	if ($manifest_gated{$type}) {
		return "" if (!$manifest->{$type});
	} elsif (!$always_active{$type}) {
		return "";
	}
	return "Stream '$type' attempted 0 events while the half produced "
		. int($p->{sequence_last})
		. " markers (match=$p->{matchid} half=$p->{half}): producer-side"
		. " wiring loss (module forward or capability skew), not absent gameplay";
}
# END KTP CAPTURE HEALTH VALIDATION

sub doEvent_KTPCaptureHealth
{
	my ($p) = @_;
	my $validation_error = ktpValidateCaptureHealthPayload($p);
	return "Capture health dropped: $validation_error"
		if ($validation_error ne "");
	ktpDrainPendingLife($p->{matchid}, $p->{half}, 1)
		if ($p->{event_type} eq "life");
	ktpDrainPendingDamage($p->{matchid}, $p->{half})
		if ($p->{event_type} eq "damage");
	ktpRetryPendingFragMarkers(time(), $s_addr, $p->{matchid}, $p->{half})
		if ($p->{event_type} eq "frag");
	my $key = join("\x1e", $s_addr, $p->{matchid}, int($p->{half}));
	my $manifest = $g_ktpAcceptedCaptureManifests{$key};
	my $silent_warning = ktpCaptureHealthSilentStreamWarning($p, $manifest);
	# printAlarm, not printEvent: a detector for a stream that has gone quiet
	# cannot itself be silenced by DebugLevel.
	&printAlarm("KTP_CAPTURE_STREAM_SILENT", $silent_warning)
		if ($silent_warning ne "");
	my $state = $g_ktpCaptureSequences{$key} || {};
	my $daemon_received = (($state->{types} || {})->{$p->{event_type}} || 0);
	my $daemon_rejected = (($state->{rejected} || {})->{$p->{event_type}} || 0);
	my $daemon_accepted = $daemon_received - $daemon_rejected;
	$daemon_accepted = 0 if ($daemon_accepted < 0);
	my $correlation_failures =
		(($state->{correlation_failures} || {})->{$p->{event_type}} || 0);
	my $reject_reasons = ktpFormatRejectReasons(
		($state->{reject_reasons} || {})->{$p->{event_type}});
	my $reasons_sql = defined($reject_reasons)
		? "'".quoteSQL($reject_reasons)."'" : "NULL";
	# Per event type, not per (server,match,half) -- see ktpObserveCaptureMarker.
	my $seq_slot = (($state->{seq} || {})->{$p->{event_type}} || {});
	my $first_sql = defined($seq_slot->{first}) ? int($seq_slot->{first}) : "NULL";
	my $last_sql = defined($seq_slot->{last}) ? int($seq_slot->{last}) : "NULL";
	my $gaps = $seq_slot->{gaps} || 0;
	my $duplicates = $seq_slot->{duplicate_or_reordered} || 0;
	my $repaired = $seq_slot->{repaired} || 0;
	my $server_id = $g_servers{$s_addr}->{'id'};

	my $rv = &execNonQuery("
		INSERT INTO ktp_capture_health
			(server_id, match_id, half, event_type, attempted, enqueued, dropped,
			 emitted, daemon_received, daemon_accepted, daemon_rejected,
			 correlation_failure_count, sequence_first, sequence_last,
			 daemon_sequence_first, daemon_sequence_last, sequence_gap_count,
			 duplicate_or_reordered_count, repaired_count, rejection_reasons,
			 producer_sequence, event_epoch, event_time)
		VALUES (".int($server_id).", '".quoteSQL($p->{matchid})."', ".int($p->{half}).",
			'".quoteSQL($p->{event_type})."', ".int($p->{attempted}).",
			".int($p->{enqueued}).", ".int($p->{dropped}).", ".int($p->{emitted}).",
			".int($daemon_received).", ".int($daemon_accepted).",
			".int($daemon_rejected).", ".int($correlation_failures).",
			".int($p->{sequence_first}).",
			".int($p->{sequence_last}).", $first_sql, $last_sql, ".int($gaps).",
			".int($duplicates).", ".int($repaired).", $reasons_sql,
			".int($p->{sequence}).", ".int($p->{event_epoch}).",
			FROM_UNIXTIME(".int($p->{event_epoch})."))
		ON DUPLICATE KEY UPDATE attempted=VALUES(attempted), enqueued=VALUES(enqueued),
			dropped=VALUES(dropped), emitted=VALUES(emitted),
			daemon_received=VALUES(daemon_received), daemon_accepted=VALUES(daemon_accepted),
			daemon_rejected=VALUES(daemon_rejected),
			correlation_failure_count=VALUES(correlation_failure_count),
			sequence_first=VALUES(sequence_first),
			sequence_last=VALUES(sequence_last), daemon_sequence_first=VALUES(daemon_sequence_first),
			daemon_sequence_last=VALUES(daemon_sequence_last),
			sequence_gap_count=VALUES(sequence_gap_count),
			duplicate_or_reordered_count=VALUES(duplicate_or_reordered_count),
			repaired_count=VALUES(repaired_count),
			rejection_reasons=VALUES(rejection_reasons),
			producer_sequence=VALUES(producer_sequence), event_epoch=VALUES(event_epoch),
			event_time=VALUES(event_time)
	");
	# Schema 21 ends with team_membership; schemas 22/23 end with grenade_entity.
	# Keep reconciliation state through the contract's actual final health row.
	my $is_terminal_health = defined($manifest) &&
		(($manifest->{schema} == 21 && $p->{event_type} eq "team_membership") ||
		 (($manifest->{schema} == 22 || $manifest->{schema} == 23) &&
		  $p->{event_type} eq "grenade_entity"));
	if ($is_terminal_health && defined($rv)) {
		delete $g_ktpCaptureSequences{$key};
		delete $g_ktpAcceptedCaptureManifests{$key};
	}
	return defined($rv) ? "Capture health recorded: match=$p->{matchid} half=$p->{half} type=$p->{event_type}" :
		"Capture health SQL failed";
}
# END KTP LIFE BOUNDARY CONTEXT

sub doEvent_KTPLifeBoundary
{
	my ($player_id, $engine_userid, $matchid, $producer_half, $kind, $reason, $team,
		$player_class, $player_slot, $round_live, $game_time, $event_epoch,
		$producer_sequence, $shots, $shots_hitscan, $first_shot_delay) = @_;

	my $validation_error = ktpValidateLifeBoundaryPayload(
		$matchid, $producer_half, $kind, $reason, $team, $player_class, $player_slot,
		$round_live, $game_time, $event_epoch);
	if ($validation_error ne "") {
		&printEvent("KTP_LIFE_DROP", "Life boundary dropped: $validation_error", 1, 1);
		return "Life boundary dropped: $validation_error";
	}
	if (!defined($player_id) || $player_id !~ /^\d+$/ || $player_id < 1) {
		&printEvent("KTP_LIFE_DROP", "Life boundary dropped: invalid resolved player", 1, 1);
		return "Life boundary dropped: invalid resolved player";
	}

	my ($half, $map, $context_error, $context_source) =
		ktpResolveProducerEventContext($matchid, $producer_half, $event_epoch);
	if ($context_error ne "") {
		&printEvent("KTP_LIFE_DROP",
			"Life boundary dropped: $context_error (match=$matchid player=$player_id)",
			1, 1);
		return "Life boundary dropped: $context_error";
	}

	my $server_id = $g_servers{$s_addr}->{'id'};
	my $slot_sql = (defined($player_slot) && $player_slot ne "")
		? int($player_slot) : "NULL";
	my $class_sql = (defined($player_class) && $player_class ne "")
		? int($player_class) : "NULL";
	my $userid_sql = (defined($engine_userid) && $engine_userid =~ /^\d+$/)
		? int($engine_userid) : "NULL";
	# V1 deliberately leaves this NULL. MatchHandler pauses stats through a
	# private DODX flag that the plugin cannot observe, and daemon state at
	# receipt time is unsafe because this marker is buffered. Retain the nullable
	# column for a future emitter that can provide an authoritative snapshot.
	my $round_live_sql = (defined($round_live) && $round_live ne "")
		? int($round_live) : "NULL";
	my $normalized_game_time = sprintf("%.2f", $game_time + 0);

	# game_time participates in the natural key because event_epoch has only
	# one-second precision. INSERT IGNORE makes a duplicated UDP/replay marker a
	# no-op while keeping two genuine same-second boundaries distinct.
	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_life_events
			(server_id, match_id, half, map_name, player_id, player_slot,
			 engine_userid, boundary_kind, reason, team, player_class,
			 round_live, shots, shots_hitscan, first_shot_delay,
			 game_time, event_epoch, producer_sequence, event_time)
		VALUES
			(".int($server_id).", '".&quoteSQL($matchid)."', ".int($half).",
			 '".&quoteSQL($map)."', ".int($player_id).", $slot_sql,
			 $userid_sql, '".&quoteSQL($kind)."', '".&quoteSQL($reason)."',
			 ".int($team).", $class_sql, $round_live_sql,
			 ".ktpIntOrNull($shots).", ".ktpIntOrNull($shots_hitscan).", ".ktpNonNegOrNull($first_shot_delay).",
			 $normalized_game_time, $event_epoch, ".int($producer_sequence // 0).",
			 FROM_UNIXTIME($event_epoch))
	");

	return "Life boundary SQL insert failed"
		if (!defined($rv));
	return "Life boundary duplicate ignored: match=$matchid half=$half player=$player_id kind=$kind reason=$reason"
		if (($rv + 0) == 0);
	return "Life boundary logged: match=$matchid half=$half player=$player_id kind=$kind reason=$reason context=$context_source";
}

# BEGIN KTP TEAM MEMBERSHIP INTERVALS
# A transition is accepted only as a real change.  `team` and `old_team` use
# the DODX numeric vocabulary and intentionally allow zero for joining/leaving
# a playing side.  They are facts, not an instruction to update the roster.
sub ktpValidateTeamMembershipPayload
{
	my ($matchid, $producer_half, $team, $old_team, $game_time, $event_epoch,
		$producer_sequence) = @_;
	my $clock_error = ktpValidateProducerEventClock(
		$matchid, $producer_half, $game_time, $event_epoch);
	return $clock_error if ($clock_error ne "");
	return "invalid team" if (!defined($team) || $team !~ /^[0-2]$/);
	return "invalid old team" if (!defined($old_team) || $old_team !~ /^[0-2]$/);
	return "unchanged team" if (int($team) == int($old_team));
	return "invalid producer sequence"
		if (!defined($producer_sequence) || $producer_sequence !~ /^[1-9]\d{0,18}$/);
	return "";
}

sub doEvent_KTPTeamMembership
{
	my ($player_id, $engine_userid, $matchid, $producer_half, $team, $old_team,
		$game_time, $event_epoch, $producer_sequence) = @_;
	my $validation_error = ktpValidateTeamMembershipPayload(
		$matchid, $producer_half, $team, $old_team, $game_time, $event_epoch,
		$producer_sequence);
	if ($validation_error ne "") {
		&printEvent("KTP_TEAM_MEMBERSHIP_DROP",
			"Team membership dropped: $validation_error", 1, 1);
		return "Team membership dropped: $validation_error";
	}
	return "Team membership dropped: invalid resolved player"
		if (!defined($player_id) || $player_id !~ /^\d+$/ || $player_id < 1);

	my ($half, $map, $context_error, $context_source) =
		ktpResolveProducerEventContext($matchid, $producer_half, $event_epoch);
	if ($context_error ne "") {
		&printEvent("KTP_TEAM_MEMBERSHIP_DROP",
			"Team membership dropped: $context_error (match=$matchid player=$player_id)", 1, 1);
		return "Team membership dropped: $context_error";
	}

	# Sequence is global to the capture context. Equal values are replay-safe and
	# reach INSERT IGNORE; a lower value is out of order and fails closed.
	my $key = join("\x1e", $s_addr, $matchid, int($half));
	my $state = $g_ktpCaptureSequences{$key};
	if (defined($state) && defined($state->{team_membership_last_sequence}) &&
		int($producer_sequence) < $state->{team_membership_last_sequence}) {
		return "Team membership rejected: producer sequence out of order";
	}
	if (defined($state) && (!defined($state->{team_membership_last_sequence}) ||
		int($producer_sequence) > $state->{team_membership_last_sequence})) {
		$state->{team_membership_last_sequence} = int($producer_sequence);
	}

	my $server_id = $g_servers{$s_addr}->{'id'};
	my $userid_sql = (defined($engine_userid) && $engine_userid =~ /^\d+$/)
		? int($engine_userid) : "NULL";
	my $normalized_game_time = sprintf("%.2f", $game_time + 0);
	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_team_membership_events
			(server_id, match_id, half, map_name, player_id, engine_userid,
			 team, old_team, game_time, event_epoch, producer_sequence, event_time)
		VALUES
			(".int($server_id).", '".&quoteSQL($matchid)."', ".int($half).",
			 '".&quoteSQL($map)."', ".int($player_id).", $userid_sql,
			 ".int($team).", ".int($old_team).", $normalized_game_time,
			 ".int($event_epoch).", ".int($producer_sequence).",
			 FROM_UNIXTIME(".int($event_epoch)."))
	");
	return "Team membership SQL insert failed" if (!defined($rv));
	return "Team membership duplicate ignored: match=$matchid half=$half player=$player_id"
		if (($rv + 0) == 0);
	return "Team membership logged: match=$matchid half=$half player=$player_id context=$context_source";
}
# END KTP TEAM MEMBERSHIP INTERVALS

sub doEvent_KTPAssist
{
	my ($assister_id, $victim_id, $matchid, $producer_half, $event_epoch,
		$game_time, $assister_position, $victim_position, $producer_sequence,
		$causal_parent_life, $causal_parent_frag) = @_;

	my $validation_error = ktpValidateProducerEventClock(
		$matchid, $producer_half, $game_time, $event_epoch);
	if ($validation_error ne "") {
		&printEvent("KTP_ASSIST_DROP", "Canonical assist dropped: $validation_error", 1, 1);
		return "Canonical assist dropped: $validation_error";
	}
	return "Canonical assist dropped: invalid resolved player"
		if (!defined($assister_id) || $assister_id !~ /^\d+$/ || $assister_id < 1 ||
			!defined($victim_id) || $victim_id !~ /^\d+$/ || $victim_id < 1);

	my ($half, $map, $context_error, $context_source) =
		ktpResolveProducerEventContext($matchid, $producer_half, $event_epoch);
	if ($context_error ne "") {
		&printEvent("KTP_ASSIST_DROP",
			"Canonical assist dropped: $context_error (match=$matchid assister=$assister_id victim=$victim_id)",
			1, 1);
		return "Canonical assist dropped: $context_error";
	}

	my ($apos_x, $apos_y, $apos_z) = ("NULL", "NULL", "NULL");
	if (defined($assister_position) &&
		$assister_position =~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/) {
		($apos_x, $apos_y, $apos_z) = (int($1), int($2), int($3));
	}
	my ($vpos_x, $vpos_y, $vpos_z) = ("NULL", "NULL", "NULL");
	if (defined($victim_position) &&
		$victim_position =~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/) {
		($vpos_x, $vpos_y, $vpos_z) = (int($1), int($2), int($3));
	}

	my $server_id = $g_servers{$s_addr}->{'id'};
	my $normalized_game_time = sprintf("%.2f", $game_time + 0);
	my $link_life = ktpLinkSeqOrNull($causal_parent_life);
	my $link_frag = ktpLinkSeqOrNull($causal_parent_frag);
	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_assist_events
			(server_id, match_id, half, map_name, assister_id, victim_id,
			 assister_pos_x, assister_pos_y, assister_pos_z,
			 victim_pos_x, victim_pos_y, victim_pos_z,
			 game_time, event_epoch, producer_sequence, event_time,
			 causal_parent_life_sequence, causal_parent_frag_sequence)
		VALUES
			(".int($server_id).", '".&quoteSQL($matchid)."', ".int($half).",
			 '".&quoteSQL($map)."', ".int($assister_id).", ".int($victim_id).",
			 $apos_x, $apos_y, $apos_z, $vpos_x, $vpos_y, $vpos_z,
			 $normalized_game_time, $event_epoch, ".int($producer_sequence // 0).",
			 FROM_UNIXTIME($event_epoch), $link_life, $link_frag)
	");

	return "Canonical assist SQL insert failed" if (!defined($rv));
	# INSERT IGNORE is what rejects a conflicting replay: the stored
	# links are retained, never overwritten. Log what the replay
	# carried so a mismatch is traceable without a SELECT per duplicate.
	return "Canonical assist duplicate ignored: match=$matchid half=$half assister=$assister_id victim=$victim_id life=$link_life frag=$link_frag"
		if (($rv + 0) == 0);
	return "Canonical assist logged: match=$matchid half=$half assister=$assister_id victim=$victim_id context=$context_source";
}

#
# KTP: Handle per-hit damage event.
#
sub doEvent_KTPDamage
{
	# KTP: Per-hit damage ledger. INSERTs directly into ktp_damage_events --
	# not one of the generic recordEvent-batched hlstats_Events_* tables,
	# since that machinery is config-driven around the stock event set and
	# this is a standalone KTP table. Same shape as doEvent_KTPMatchStart:
	# direct execNonQuery, not a queue.
	# Wave 1 trailing health_before/health_after/damage_applied are optional:
	# NULL when a pre-wave-1 producer omits them, never a fabricated 0.
	my ($attacker_id, $victim_id, $weapon, $damage, $damage_capped, $hitplace,
		$game_time, $event_epoch, $producer_matchid, $producer_half,
		$producer_sequence, $health_before, $health_after, $damage_applied) = @_;

	return 0 if (!defined($attacker_id) || !defined($victim_id));

	my $server_id = $g_servers{$s_addr}->{'id'};

	# Populate clocks only after the exact producer tuple is proven against one DB
	# interval; legacy/sentinel markers still keep their preexisting damage row.
	my $producer_match_sql = "NULL";
	my $producer_half_sql = "NULL";
	my $event_epoch_sql = "NULL";
	my $event_time_sql = "NOW()";
	my ($validated_half, $validated_map, $producer_context_source);
	my $producer_context_error = "legacy producer context absent";
	my $has_explicit_context = ktpHasExplicitProducerContext($producer_matchid);
	if ($has_explicit_context) {
		($validated_half, $validated_map, $producer_context_error,
			$producer_context_source) = ktpResolveValidatedProducerEventContext(
				$producer_matchid, $producer_half, $game_time, $event_epoch);
	}
	if ($producer_context_error eq "") {
		$producer_match_sql = "'".quoteSQL($producer_matchid)."'";
		$producer_half_sql = int($validated_half);
		$event_epoch_sql = $event_epoch;
		$event_time_sql = "FROM_UNIXTIME($event_epoch)";
	} elsif ($has_explicit_context) {
		ktpWarnProducerClock("damage", $producer_context_error);
	}

	# A proven producer tuple decides the match: damage is buffered and the freeze
	# marker is not, so a receipt-time gate NULLs a round's last hits. Legacy only.
	my $match_id_sql = "NULL";
	my $half = 0;
	if ($producer_context_error eq "") {
		$match_id_sql = $producer_match_sql;
		$half = int($validated_half);
	} elsif (defined($g_ktpMatchContext{$s_addr}) && $g_ktpMatchContext{$s_addr}{match_id} ne "") {
		if (!defined($g_ktpMatchContext{$s_addr}{round_live}) || $g_ktpMatchContext{$s_addr}{round_live}) {
			$match_id_sql = "'".quoteSQL($g_ktpMatchContext{$s_addr}{match_id})."'";
			$half = $g_ktpMatchContext{$s_addr}{half_num} || 0;
		}
	}

	my $rv = &execNonQuery("
		INSERT INTO ktp_damage_events
			(server_id, match_id, half, attacker_id, victim_id, weapon,
			 damage, damage_capped, hitplace, health_before, health_after,
			 damage_applied, producer_match_id, producer_half,
			 producer_sequence, game_time, event_epoch, event_time)
		VALUES
			($server_id, $match_id_sql, $half, $attacker_id, $victim_id,
			 '".quoteSQL($weapon)."', ".int($damage).", ".int($damage_capped).",
			 ".int($hitplace).", ".ktpIntOrNull($health_before).", ".ktpIntOrNull($health_after).",
			 ".ktpIntOrNull($damage_applied).", $producer_match_sql, $producer_half_sql,
			 ".int($producer_sequence // 0).",
			 ".($game_time + 0).", $event_epoch_sql, $event_time_sql)
		ON DUPLICATE KEY UPDATE id=id
	");

	return "Damage SQL failed" if (!defined($rv));
	ktpNoteProducerSequence("damage", $producer_matchid, $half, $producer_sequence, $event_epoch)
		if ($producer_context_error eq "");
	return "Damage logged: attacker=$attacker_id victim=$victim_id weapon=$weapon damage=$damage capped=$damage_capped";
}

# The dedup keys on ktp_damage_events, ktp_shot_events and ktp_shot_miss_events
# cannot tell a replayed row from a new one when a game server restarts inside a
# half: each stream numbers from 1 again and every row at or below the old
# high-water mark is silently discarded. The insert's return cannot show it
# (DBD::mysql reports found rows), so watch for a sequence that goes back while
# the producer clock moves forward -- inside one process both only rise, and a
# resent or late line carries its original clock. Each stream has its own
# counter, so each is judged, and reported, on its own.
sub ktpNoteProducerSequence
{
	my ($stream, $matchid, $half, $sequence, $epoch) = @_;
	return 0 if (!defined($stream) || !defined($matchid) || !defined($half) ||
		!defined($sequence) || $sequence !~ /^\d+$/ || $sequence < 1 ||
		!defined($epoch) || $epoch !~ /^\d+$/);
	$sequence = int($sequence);
	$epoch = int($epoch);
	my $now = time();
	my $key = join("\x1e", $stream, $s_addr, $matchid, int($half));
	my $high = $g_ktpProducerSequenceHigh{$key};
	if (!defined($high)) {
		ktpEvictSequenceMarks($now)
			if (scalar(keys %g_ktpProducerSequenceHigh) >= 512);
		$g_ktpProducerSequenceHigh{$key} = { seq => $sequence, epoch => $epoch, seen => $now };
		return 0;
	}
	$high->{seen} = $now;
	if ($sequence <= $high->{seq} && $epoch > $high->{epoch}) {
		$g_ktpSequenceRestarts{$stream}++;
		&printAlarm("KTP_SEQUENCE_RESTART",
			"server $s_addr: match $matchid half ".int($half).": $stream sequence went back to "
			."$sequence after reaching ".$high->{seq}." while the producer clock moved from "
			.$high->{epoch}." to $epoch. The game server restarted inside this half; its $stream "
			."rows numbered up to ".$high->{seq}." collide with rows already stored and are "
			."discarded, so this half's $stream rows will be short.");
		$g_ktpProducerSequenceHigh{$key} = { seq => $sequence, epoch => $epoch, seen => $now };
		return 1;
	}
	# A straggler from the old process can carry a higher sequence but an older
	# clock; it must not become the mark the new process is compared against.
	if ($sequence > $high->{seq} && $epoch >= $high->{epoch}) {
		$high->{seq} = $sequence;
		$high->{epoch} = $epoch;
	}
	return 0;
}

# Make room for one mark. A half that has sent nothing for the context ceiling is
# over; if every mark is live, drop only the least recently seen, never all of them.
sub ktpEvictSequenceMarks
{
	my ($now) = @_;
	for my $key (keys %g_ktpProducerSequenceHigh) {
		delete $g_ktpProducerSequenceHigh{$key}
			if ($g_ktpProducerSequenceHigh{$key}{seen} + $KTP_CONTEXT_MAX_IDLE < $now);
	}
	return if (scalar(keys %g_ktpProducerSequenceHigh) < 512);
	my ($oldest) = sort { $g_ktpProducerSequenceHigh{$a}{seen} <=> $g_ktpProducerSequenceHigh{$b}{seen}
		|| $a cmp $b } keys %g_ktpProducerSequenceHigh;
	delete $g_ktpProducerSequenceHigh{$oldest};
}

sub doEvent_KTPPosition
{
	# KTP: periodic roster-position sample. New producers carry authoritative
	# event-time context so buffered or reordered delivery cannot move a sample
	# into another half. Legacy producers retain receipt-time attribution.
	my ($player_id, $team, $position, $alive, $spectator, $map_revision,
		$game_time, $event_epoch, $producer_matchid, $producer_half,
		$producer_sequence) = @_;

	return 0 if (!defined($player_id));
	return "Position sample dropped: invalid alive state"
		if (!defined($alive) || $alive !~ /^[01]$/ || int($alive) != 1);
	return "Position sample dropped: invalid spectator state"
		if (!defined($spectator) || $spectator !~ /^[01]$/ || int($spectator) != 0);
	return "Position sample dropped: invalid team"
		if (!defined($team) || $team !~ /^[12]$/);
	return "Position sample dropped: invalid map revision"
		if (!defined($map_revision) || $map_revision !~ /^[0-9a-f]{64}$/);
	my $manifest_key = ktpCaptureContextKey({
		matchid => $producer_matchid, half => $producer_half,
	});
	my $manifest = defined($manifest_key)
		? $g_ktpAcceptedCaptureManifests{$manifest_key} : undef;
	return "Position sample dropped: no accepted schema-23+ manifest"
		if (!defined($manifest) || $manifest->{schema} < 23 || !$manifest->{position});
	return "Position sample dropped: map revision does not match manifest"
		if (!defined($manifest->{map_revision}) ||
			$manifest->{map_revision} ne $map_revision);

	my $server_id = $g_servers{$s_addr}->{'id'};

	my $match_id_sql = "NULL";
	my $half = 0;
	if (ktpHasExplicitProducerContext($producer_matchid)) {
		my ($validated_half, $validated_map, $clock_error, $clock_source) =
			ktpResolveValidatedProducerEventContext(
				$producer_matchid, $producer_half, $game_time, $event_epoch);
		if ($clock_error ne "") {
			ktpWarnProducerClock("position", $clock_error);
			return "Position sample dropped: $clock_error";
		}
		$match_id_sql = "'".quoteSQL($producer_matchid)."'";
		$half = $validated_half;
	} elsif (defined($g_ktpMatchContext{$s_addr}) && $g_ktpMatchContext{$s_addr}{match_id} ne "") {
		if (!defined($g_ktpMatchContext{$s_addr}{round_live}) || $g_ktpMatchContext{$s_addr}{round_live}) {
			$match_id_sql = "'".quoteSQL($g_ktpMatchContext{$s_addr}{match_id})."'";
			$half = $g_ktpMatchContext{$s_addr}{half_num} || 0;
		}
	}

	# "X Y Z", same format/regex ksc_origin_str's callers already use
	# (frag_context's k_position/v_position). Never fabricate 0 0 0 -- if
	# the plugin-side read failed the marker wouldn't have this property at
	# all, but guard the parse anyway rather than trust an unvalidated string
	# straight into an INSERT.
	if ($position !~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/) {
		return "Position sample dropped for player=$player_id: unparseable position '$position'";
	}
	my ($x, $y, $z) = ($1, $2, $3);

	my $value = "($server_id, $match_id_sql, $half, $player_id, ".int($team).
		", $x, $y, $z, ".int($alive).", ".int($spectator).
		", '".quoteSQL($map_revision)."', ".($game_time + 0).
		", ".int($producer_sequence // 0).
		", ".int($event_epoch // 0).", FROM_UNIXTIME(".int($event_epoch // 0)."))";
	push(@g_ktpPositionQueue, $value);
	flushPositionEvents() if (scalar(@g_ktpPositionQueue) >= $g_ktp_position_queue_size);

	# "queued", never "logged"/"failed": the call site classifies this string,
	# rejecting the marker on /dropped|failed/i. A queued row has not failed,
	# and a flush failure is no longer attributable to one marker -- it is
	# reported from flushPositionEvents instead (see the note there).
	return "Position sample queued: player=$player_id team=$team pos=$x,$y,$z";
}

# BEGIN KTP SHOT CONTEXT STREAM
# Same producer-context/manifest gating as doEvent_KTPPosition above, on the
# "shot" capability added to KSC_SCHEMA_CONTRACT 24. Batched rather than one
# INSERT per row (ENGINE_STATS_EXPANSION_PLAN_20260909.md §4.2): measured
# production rate is ~2,500 shots/match, bursting to ~120/s, an order of
# magnitude above every other ktp_* stream -- exactly the case a per-row
# synchronous INSERT risks turning into a UDP-intake stall for every stream
# sharing this daemon's single thread, not just this one.
sub doEvent_KTPShot
{
	# No `deployed`: the producer never emitted one that compiled. It was
	# dod_is_deployed(), a dodfun native the stats plugin does not depend on,
	# so the shipped source did not build at all (KTPAMXX #106). dodx's
	# pronestate already encodes 2 = prone with the weapon deployed, which is
	# what `prone` carries here.
	my ($player_id, $weapon_id, $position, $yaw, $pitch, $prone,
		$map_name, $game_time, $event_epoch, $producer_matchid,
		$producer_half, $producer_sequence,
		$tgt_userid,
		$tgt_health, $tgt_dead, $tgt_team, $shooter_team,
		$shot_ping, $shot_loss, $cmd_traces,
		$trace_frac, $trace_flags,
		$trace_start_off, $cmd_all_traces,
		$net_lerp, $net_dropped, $net_backup, $net_cmds,
		$shooter_flags, $shooter_punch_pitch, $shooter_punch_yaw,
		$shooter_speed, $shooter_stamina,
		$hitgroup, $rw_flags, $rw_depth, $rw_want, $tgt_shift, $frame_gap) = @_;

	return 0 if (!defined($player_id));
	return "Shot dropped: invalid weapon_id"
		if (!defined($weapon_id) || $weapon_id !~ /^\d+$/ || int($weapon_id) <= 0);

	my $manifest_key = ktpCaptureContextKey({
		matchid => $producer_matchid, half => $producer_half,
	});
	my $manifest = defined($manifest_key)
		? $g_ktpAcceptedCaptureManifests{$manifest_key} : undef;
	return "Shot dropped: no accepted schema-24+ manifest"
		if (!defined($manifest) || $manifest->{schema} < 24 || !$manifest->{shot});

	my $server_id = $g_servers{$s_addr}->{'id'};
	my $match_id_sql = "NULL";
	my $half = 0;
	if (ktpHasExplicitProducerContext($producer_matchid)) {
		my ($validated_half, $validated_map, $clock_error, $clock_source) =
			ktpResolveValidatedProducerEventContext(
				$producer_matchid, $producer_half, $game_time, $event_epoch);
		if ($clock_error ne "") {
			ktpWarnProducerClock("shot", $clock_error);
			return "Shot dropped: $clock_error";
		}
		$match_id_sql = "'".quoteSQL($producer_matchid)."'";
		$half = $validated_half;
	} elsif (defined($g_ktpMatchContext{$s_addr}) && $g_ktpMatchContext{$s_addr}{match_id} ne "") {
		if (!defined($g_ktpMatchContext{$s_addr}{round_live}) || $g_ktpMatchContext{$s_addr}{round_live}) {
			$match_id_sql = "'".quoteSQL($g_ktpMatchContext{$s_addr}{match_id})."'";
			$half = $g_ktpMatchContext{$s_addr}{half_num} || 0;
		}
	}

	if ($position !~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/) {
		return "Shot dropped for player=$player_id: unparseable position '$position'";
	}
	my ($x, $y, $z) = ($1, $2, $3);

	# Same validity test ktpObserveCaptureMarker (5428-5430) applies before
	# trusting a sequence value. A missing/non-numeric sequence must become
	# SQL NULL here, not 0: migrate_028's UNIQUE (server_id, match_id, half,
	# producer_sequence) plus INSERT ... ON DUPLICATE KEY UPDATE would
	# otherwise collapse every such row in the match/half onto one, turning
	# an unrelated parse gap into silent mass loss. NULL never collides with
	# NULL in a UNIQUE index, so this loses the dedup guard for exactly the
	# rows that have no real sequence to dedup on, and nothing else.
	my $wire_sequence = (defined($producer_sequence) && $producer_sequence =~ /^\d+$/ && $producer_sequence >= 1)
		? int($producer_sequence) : "NULL";

	# Target state at trace time. The producer writes all four together or sends
	# -1 in all four for "no target state belongs to this shot" (the shot missed,
	# or the stash was not this dispatch's to read), and the sentinel has to reach
	# SQL as NULL: a -1 stored as data would be counted as a measurement by
	# anything that later asks how many shots struck an already-dead target.
	#
	# tgt_dead is the presence key for the whole group, and it has to be -- it is
	# the only one of the four that cannot legitimately be -1. tgt_health CAN be
	# negative (a target already below zero in the same tick is precisely the case
	# this stream exists to catch), so testing health against the sentinel would
	# discard the most interesting rows it produces. Team ids are non-negative
	# when present. An older producer emitting none of these fields lands as NULL
	# the same way.
	my $has_target = (defined($tgt_dead) && $tgt_dead =~ /^-?\d+$/
		&& (int($tgt_dead) == 0 || int($tgt_dead) == 1));
	# The packet-state group has its own presence key. tgt_dead cannot gate it:
	# the native returns -1 for all four net fields whenever the sampled packet
	# does not belong to this shot, while tgt_dead is simultaneously a perfectly
	# valid 0/1. Gating them together writes -1 as DATA -- which migration 029
	# forbids in terms, and which is indistinguishable from a real negative lerp
	# (the producer clamps that floor at -999). Bots never reach the hook at all,
	# so every bot row would have carried net_lerp = -1.
	my $has_net = (defined($net_cmds) && $net_cmds =~ /^\d+$/ && $net_cmds >= 1);
	my $wire_net = sub {
		my ($v) = @_;
		return "NULL" if (!$has_net || !defined($v) || $v !~ /^-?\d+$/);
		return int($v);
	};
	my $wire_target = sub {
		my ($v) = @_;
		return "NULL" if (!$has_target || !defined($v) || $v !~ /^-?\d+$/);
		return int($v);
	};
	# Schema 26. hitgroup rides the target group: it is stamped in the same
	# first-wins window, so it has a value exactly when tgt_dead does, and the
	# producer's -1 (no target, or outside 0-99) is NULL like every sentinel here.
	my $wire_hitgroup = ($has_target && defined($hitgroup) && $hitgroup =~ /^\d+$/
		&& int($hitgroup) <= 99) ? int($hitgroup) : "NULL";
	# The rewind group cannot share $has_target: a miss has no target state but
	# does have a rewind record, and misses are half of what it is for. A flags
	# value outside 0-255 voids the whole group rather than any one field of it.
	# depth and want exist only once lag compensation was attempted (bit0).
	my $has_rw = (defined($rw_flags) && $rw_flags =~ /^\d+$/ && int($rw_flags) <= 255);
	my $wire_rw_flags = $has_rw ? int($rw_flags) : "NULL";
	my $wire_rw = sub {
		my ($v) = @_;
		return "NULL" if (!$has_rw || !(int($rw_flags) & 1) ||
			!defined($v) || $v !~ /^\d+$/ || int($v) > 9999);
		return int($v);
	};
	# stats_logging 1.34.0: how far the shooter's rewind moved the victim from where
	# the victim really was, in units. Stamped with the target group, so it has a
	# value only when tgt_dead does; the producer's -1 (an engine without
	# ktp_rewind_shift_v1, or a trace outside the rewind window) is NULL, 0 is real.
	my $wire_tgt_shift = ($has_target && defined($tgt_shift) && $tgt_shift =~ /^\d+$/
		&& int($tgt_shift) <= 9999) ? int($tgt_shift) : "NULL";
	# stats_logging 1.40.0: how late the server frame that ran this cmd was, in us
	# (realtime - oldrealtime). It rides the rewind record, not lag compensation, so
	# it needs $has_rw but not bit0. The producer's -1 (an engine without
	# ktp_rewind_frame_v1) and anything past the 0-999999 clamp are NULL.
	my $wire_frame_gap = ($has_rw && defined($frame_gap) && $frame_gap =~ /^\d+$/
		&& int($frame_gap) <= 999999) ? int($frame_gap) : "NULL";

	# The target reaches us as an engine userid and is stored as the durable
	# player id, so it joins ktp_damage_events.victim_id directly. Resolution
	# failing is normal and must stay NULL rather than fall back to the raw
	# userid: the two are different id spaces and a userid written into a
	# player_id column would join to an unrelated player rather than to
	# nothing.
	my $wire_tgt_player = "NULL";
	if ($has_target && defined($tgt_userid) && $tgt_userid =~ /^\d+$/ && $tgt_userid >= 1) {
		my $resolved = ktpResolveShotTargetPlayerId($tgt_userid);
		$wire_tgt_player = int($resolved) if (defined($resolved));
	}

	my $value = "(".int($server_id).", $match_id_sql, ".int($half).
		", ".int($player_id).", ".int($weapon_id).
		", $x, $y, $z, ".($yaw + 0).", ".($pitch + 0).
		# pronestate verbatim: 0 upright, 1 prone, 2 prone with the weapon deployed.
		# migrate_027 states there is deliberately no separate `deployed` column, so
		# collapsing this to a boolean deletes the only deploy signal the stream has.
		", ".((defined($prone) && $prone =~ /^\d+$/) ? int($prone) : 0).
		", '".quoteSQL($map_name)."', ".($game_time + 0).
		", ".int($event_epoch // 0).", $wire_sequence".
		", FROM_UNIXTIME(".int($event_epoch // 0).")".
		", ".$wire_tgt_player.
		", ".$wire_target->($tgt_health).
		", ".$wire_target->($tgt_dead).
		", ".$wire_target->($tgt_team).
		", ".$wire_target->($shooter_team).
		", ".$wire_target->($shot_ping).
		", ".$wire_target->($shot_loss).
		", ".$wire_target->($cmd_traces).
		", ".$wire_target->($trace_frac).
		", ".$wire_target->($trace_flags).
		", ".$wire_target->($trace_start_off).
		", ".$wire_target->($cmd_all_traces).
		", ".$wire_net->($net_lerp).
		", ".$wire_net->($net_dropped).
		", ".$wire_net->($net_backup).
		", ".$wire_net->($net_cmds).
		", ".$wire_target->($shooter_flags).
		", ".$wire_target->($shooter_punch_pitch).
		", ".$wire_target->($shooter_punch_yaw).
		", ".$wire_target->($shooter_speed).
		", ".$wire_target->($shooter_stamina).
		", ".$wire_hitgroup.
		", ".$wire_rw_flags.
		", ".$wire_rw->($rw_depth).
		", ".$wire_rw->($rw_want).
		", ".$wire_tgt_shift.
		", ".$wire_frame_gap.")";
	push(@g_ktpShotQueue, $value);
	ktpNoteProducerSequence("shot", $producer_matchid, $half, $producer_sequence, $event_epoch)
		if (ktpHasExplicitProducerContext($producer_matchid));
	flushShotEvents() if (scalar(@g_ktpShotQueue) >= $g_ktp_shot_queue_size);

	return "Shot queued: player=$player_id weapon=$weapon_id pos=$x,$y,$z";
}

sub flushShotEvents
{
	return if (scalar(@g_ktpShotQueue) == 0);
	# ON DUPLICATE KEY UPDATE id=id, paired with migrate_028's UNIQUE
	# (server_id, match_id, half, producer_sequence): execNonQuery retries
	# this whole batch once on any transient failure, and if the first
	# attempt's write actually landed before the ack was lost, a plain
	# INSERT would silently double every row in it. producer_sequence is
	# KTPAMXX's per-type counter, so a genuine duplicate key can only be a
	# retried resend of the same marker, never two different shots -- safe
	# to no-op. Deliberately not INSERT IGNORE: that downgrades every error
	# (truncation, out-of-range, bad datetime) to a warning, not just a
	# duplicate key; this converts only the one error this fix targets and
	# leaves everything else loud.
	my $head = "
		INSERT INTO ktp_shot_events
			(server_id, match_id, half, player_id, weapon_id, pos_x, pos_y,
			 pos_z, yaw, pitch, prone, map_name, game_time,
			 event_epoch, producer_sequence, event_time,
			 tgt_player_id, tgt_health, tgt_dead, tgt_team, shooter_team,
			 shot_ping, shot_loss, cmd_traces, trace_frac, trace_flags,
			 trace_start_off, cmd_all_traces,
			 net_lerp, net_dropped, net_backup, net_cmds,
			 shooter_flags, shooter_punch_pitch, shooter_punch_yaw,
			 shooter_speed, shooter_stamina,
			 hitgroup, rw_flags, rw_depth, rw_want, tgt_shift, frame_gap)
		VALUES
			";
	my $tail = "
		ON DUPLICATE KEY UPDATE id=id
	";
	my @rows = @g_ktpShotQueue;
	my $rv = &execNonQuery($head . join(",\n\t\t\t", @g_ktpShotQueue) . $tail);
	@g_ktpShotQueue = ();
	# execNonQuery already reports the failure and the statement; what it
	# cannot show is the blast radius, because it logs only the first 200
	# characters of a many-row INSERT. printEvent, not printAlarm: the alarm
	# set is deliberately bounded to three conditions
	# (selftest-alarm-audibility.pl), and this is the per-drop-report class
	# that comment assigns to printEvent.
	ktpReportBatchRetry("ktp_shot_events", $head, \@rows, $tail) if (!defined($rv));
	return $rv;
}
# END KTP SHOT CONTEXT STREAM

# BEGIN KTP SHOT MISS STREAM
# The shot row's miss sibling. Every diagnostic field on that row is stamped
# from inside the player-hit filter, so a shot that hit nobody carries sentinels
# across the whole group and its ray is lost with them. dodx_get_shot_miss and
# dodx_get_shot_traces are the only record such a shot leaves behind.
#
# Batched like shot, for the same reason: at most one of these per weapon
# actuation, so it inherits that stream's rate rather than move_census's.
#
# Context resolution MIRRORS doEvent_KTPShot, including its fallback to the
# daemon's own match context, and deliberately not doEvent_KTPAimVis's stricter
# tracked-halves-only rule. The join key back to the shot row is
# (server_id, match_id, half, shot_sequence), so a miss row resolved under a
# different context rule than its shot row would not join at all.
sub doEvent_KTPShotMiss
{
	my ($player_id, $p) = @_;
	return 0 if (!defined($player_id));
	return "Shot miss dropped: invalid weapon_id"
		if (!defined($p->{weapon_id}) || $p->{weapon_id} !~ /^\d+$/ || int($p->{weapon_id}) <= 0);

	my $manifest_key = ktpCaptureContextKey({
		matchid => $p->{matchid}, half => $p->{half},
	});
	my $manifest = defined($manifest_key)
		? $g_ktpAcceptedCaptureManifests{$manifest_key} : undef;
	# Gated on the capability bit, not on a schema ordinal -- 23 is the floor the
	# authorizer itself uses, and the bit is what says this producer ships the
	# stream. So an older producer loses only this stream, never its manifest.
	return "Shot miss dropped: no accepted manifest carrying the shot_miss capability"
		if (!defined($manifest) || $manifest->{schema} < 23 || !$manifest->{shot_miss});

	my $server_id = $g_servers{$s_addr}->{'id'};
	my $match_id_sql = "NULL";
	my $half = 0;
	if (ktpHasExplicitProducerContext($p->{matchid})) {
		my ($validated_half, $validated_map, $clock_error, $clock_source) =
			ktpResolveValidatedProducerEventContext(
				$p->{matchid}, $p->{half}, $p->{game_time} // 0, $p->{event_epoch});
		if ($clock_error ne "") {
			ktpWarnProducerClock("shot_miss", $clock_error);
			return "Shot miss dropped: $clock_error";
		}
		$match_id_sql = "'".quoteSQL($p->{matchid})."'";
		$half = $validated_half;
	} elsif (defined($g_ktpMatchContext{$s_addr}) && $g_ktpMatchContext{$s_addr}{match_id} ne "") {
		if (!defined($g_ktpMatchContext{$s_addr}{round_live}) || $g_ktpMatchContext{$s_addr}{round_live}) {
			$match_id_sql = "'".quoteSQL($g_ktpMatchContext{$s_addr}{match_id})."'";
			$half = $g_ktpMatchContext{$s_addr}{half_num} || 0;
		}
	}

	# Same rule as doEvent_KTPShot: a missing or non-numeric sequence becomes SQL
	# NULL, never 0. The UNIQUE (server_id, match_id, half, producer_sequence)
	# plus ON DUPLICATE KEY UPDATE would otherwise collapse every such row in the
	# half onto one, turning a parse gap into silent mass loss.
	my $wire_sequence = (defined($p->{sequence}) && $p->{sequence} =~ /^\d+$/ && $p->{sequence} >= 1)
		? int($p->{sequence}) : "NULL";

	# The join key back to ktp_shot_events.producer_sequence. NULL on the same
	# terms -- an unjoinable row is still a measurement of a miss, so it is kept
	# rather than refused, but it must not pretend to point at shot 0.
	my $wire_shot_sequence = (defined($p->{shot_sequence}) && $p->{shot_sequence} =~ /^\d+$/
		&& $p->{shot_sequence} >= 1) ? int($p->{shot_sequence}) : "NULL";

	# THE RAY'S PRESENCE KEY IS trace_frac, and the native says why in terms: a
	# real fraction is 0..10000 and a world coordinate has no out-of-range value,
	# so [0] at -1 is the only unambiguous "no sample" marker the array has. The
	# coordinates must be judged by it, never by their own contents.
	my $has_ray = (defined($p->{trace_frac}) && $p->{trace_frac} =~ /^\d+$/
		&& int($p->{trace_frac}) <= 10000);
	my $wire_ray = sub {
		my ($v) = @_;
		return "NULL" if (!$has_ray || !defined($v) || $v !~ /^-?\d+$/);
		return int($v);
	};

	# trace_flags is a 4-bit field and 0 is REAL -- it means the trace started in
	# open space, ran short of its full length and hit no player. A value outside
	# the field voids it rather than being stored as data.
	my $wire_flags = ($has_ray && defined($p->{trace_flags}) && $p->{trace_flags} =~ /^\d+$/
		&& int($p->{trace_flags}) <= 15) ? int($p->{trace_flags}) : "NULL";

	# trace_ent and trace_weapon_id are SIGNED on purpose: -1 is real data on
	# both once a ray exists ("no edict at all", and no weapon stamped), and is
	# the array's pre-read fill when it does not. $has_ray is what tells the two
	# apart, which is the whole reason the presence key is a separate field.
	my $wire_ent = $wire_ray->($p->{trace_ent});
	my $wire_trace_weapon = $wire_ray->($p->{trace_weapon_id});

	# The trace COUNT is a separate stash on the same cmd, so it has its own
	# presence key and can survive when the ray does not. -1 is "no count"; 0
	# would be real, and is kept.
	my $wire_traces = (defined($p->{cmd_traces_any}) && $p->{cmd_traces_any} =~ /^\d+$/
		&& int($p->{cmd_traces_any}) <= 4294967295) ? int($p->{cmd_traces_any}) : "NULL";

	# Integer world units, the same shape and precision ksc_origin_str uses for
	# the shot row's own position, so a ray start is directly comparable with it.
	# An absent ray arrives as an EMPTY field and must land NULL: 0 0 0 is a legal
	# world coordinate, so a zeroed triple would read as a measurement.
	my @coords;
	for my $group (qw(ray_start ray_aim ray_end)) {
		my $raw = $p->{$group};
		if ($has_ray && defined($raw) && $raw =~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/) {
			push(@coords, int($1), int($2), int($3));
		} else {
			push(@coords, "NULL", "NULL", "NULL");
		}
	}

	# Refuse a row that carries neither half. The producer does not emit one, so
	# this is a parse failure rather than a quiet stream of empty rows.
	return "Shot miss dropped for player=$player_id: neither a ray nor a trace count"
		if (!$has_ray && $wire_traces eq "NULL");

	my $value = "(".int($server_id).", $match_id_sql, ".int($half).
		", ".int($player_id).", ".int($p->{weapon_id}).
		", $wire_shot_sequence".
		", ".$wire_traces.
		", ".$wire_ray->($p->{trace_frac}).
		", ".$wire_flags.
		", ".$wire_ent.
		", ".$wire_trace_weapon.
		", ".join(", ", @coords).
		", ".(($p->{game_time} // 0) + 0).
		", ".int($p->{event_epoch} // 0).", $wire_sequence".
		", FROM_UNIXTIME(".int($p->{event_epoch} // 0).")".")";
	push(@g_ktpShotMissQueue, $value);
	ktpNoteProducerSequence("shot_miss", $p->{matchid}, $half, $p->{sequence}, $p->{event_epoch})
		if (ktpHasExplicitProducerContext($p->{matchid}));
	flushShotMissEvents() if (scalar(@g_ktpShotMissQueue) >= $g_ktp_shot_miss_queue_size);

	return "Shot miss queued: player=$player_id shot_sequence=$wire_shot_sequence traces=$wire_traces";
}

sub flushShotMissEvents
{
	return if (scalar(@g_ktpShotMissQueue) == 0);
	# ON DUPLICATE KEY UPDATE id=id, not INSERT IGNORE, for the reason
	# flushShotEvents states: IGNORE downgrades every error -- truncation,
	# out-of-range, bad datetime -- to a warning, while this converts only the
	# duplicate key a retried batch produces and leaves everything else loud.
	my $head = "
		INSERT INTO ktp_shot_miss_events
			(server_id, match_id, half, player_id, weapon_id,
			 shot_sequence, cmd_traces_any, trace_frac, trace_flags,
			 trace_ent, trace_weapon_id,
			 ray_start_x, ray_start_y, ray_start_z,
			 ray_aim_x, ray_aim_y, ray_aim_z,
			 ray_end_x, ray_end_y, ray_end_z,
			 game_time, event_epoch, producer_sequence, event_time)
		VALUES
			";
	my $tail = "
		ON DUPLICATE KEY UPDATE id=id
	";
	my @rows = @g_ktpShotMissQueue;
	my $rv = &execNonQuery($head . join(",\n\t\t\t", @g_ktpShotMissQueue) . $tail);
	@g_ktpShotMissQueue = ();
	# printEvent, not printAlarm: the alarm set is bounded to three conditions
	# (selftest-alarm-audibility.pl), and this is the per-drop-report class.
	ktpReportBatchRetry("ktp_shot_miss_events", $head, \@rows, $tail) if (!defined($rv));
	return $rv;
}
# END KTP SHOT MISS STREAM

# BEGIN KTP MOVE CENSUS STREAM
# Crouch-input and footstep-emission counters, one row per player per producer
# window, from ktp_stats_capture.inc's ksc_move_flush_task.
#
# MEASURE-ONLY, AND THAT IS A CONTRACT, NOT A PHASE. Nothing in this handler or
# in the table it writes applies a threshold, and the stream has no positive
# class to calibrate against yet. A step count is not evidence on its own: a
# player who crouch-walks deliberately emits few steps, which is ordinary play.
# The producer keeps both halves in one marker so they cannot be read apart, and
# this handler stores them in one row for the same reason.
#
# Not batched, unlike shot. The producer emits at most one marker per connected
# player per window, so the ceiling is about one row a second on a full server --
# two orders of magnitude under the rate that made shot worth batching, and a
# per-row INSERT keeps the dedup guard simple.
#
# UNTRACKED WINDOWS ARE STORED as match_id NULL / half 0 / producer_sequence NULL.
# A tracked figure must filter on match_id or join ktp_matches; a time-range read
# without one mixes both populations.
#
# Exactly the producer's sentinel: a malformed match id is a broken marker, not an
# untracked one. Nothing is allocated here, so the memory bound behind "a valid
# manifest is the only allocator" holds; a manifest behind every row no longer does.
sub ktpIsUntrackedMoveCensus
{
	my ($p) = @_;
	return (defined($p) && ref($p) eq "HASH" &&
		defined($p->{matchid}) && $p->{matchid} eq "-" &&
		defined($p->{half}) && $p->{half} eq "0" &&
		(!defined($p->{sequence}) || $p->{sequence} eq "0")) ? 1 : 0;
}

sub doEvent_KTPMove
{
	my ($player_id, $p, $untracked) = @_;
	return 0 if (!defined($player_id));
	$untracked = ($untracked && ktpIsUntrackedMoveCensus($p)) ? 1 : 0;

	if ($untracked) {
		# No match interval proves this clock, so this check alone keeps event_time off
		# FROM_UNIXTIME(0) -- the tracked path gets that from ktpValidateProducerEventClock.
		return "Move census dropped: untracked window with invalid event_epoch"
			if (!defined($p->{event_epoch}) || $p->{event_epoch} !~ /^[1-9]\d{0,18}$/);
	} else {
		my $manifest_key = ktpCaptureContextKey({
			matchid => $p->{matchid}, half => $p->{half},
		});
		my $manifest = defined($manifest_key)
			? $g_ktpAcceptedCaptureManifests{$manifest_key} : undef;
		# Gated on the capability bit, not on a schema ordinal. 23 is the floor the
		# authorizer itself uses; the bit is what says this producer ships the stream.
		return "Move census dropped: no accepted manifest carrying the move capability"
			if (!defined($manifest) || $manifest->{schema} < 23 || !$manifest->{move});
	}

	# The histogram geometry travels with the row. Without it a later producer
	# change to the bucket width would silently reinterpret every row already
	# stored, and no query would notice.
	my $buckets = $p->{buckets};
	my $width   = $p->{bucket_width};
	return "Move census dropped: invalid buckets"
		if (!defined($buckets) || $buckets !~ /^\d+$/ ||
			int($buckets) < 1 || int($buckets) > 32);
	return "Move census dropped: invalid bucket_width"
		if (!defined($width) || $width !~ /^\d+$/ ||
			int($width) < 1 || int($width) > 4096);
	$buckets = int($buckets);
	$width   = int($width);

	# Every histogram must have exactly `buckets` non-negative integers. A short
	# or ragged one is rejected rather than padded: a padded row reads as a
	# measured zero in whichever bucket was invented, and zero is the answer this
	# whole stream is most likely to be asked about.
	my %hist;
	for my $field (qw(taps_ground taps_air ground_ms_standing ground_ms_ducked air_ms_ducked)) {
		my $raw = $p->{$field};
		return "Move census dropped: missing $field" if (!defined($raw));
		my @v = split(/\s+/, $raw);
		return "Move census dropped: $field has " . scalar(@v) . " buckets, expected $buckets"
			if (scalar(@v) != $buckets);
		for my $cell (@v) {
			return "Move census dropped: non-numeric $field"
				if ($cell !~ /^\d+$/);
		}
		$hist{$field} = join(" ", @v);
		# The rendered field has to fit the column. The bucket bound above is a
		# sanity check on the geometry; this is the one that matches storage, and
		# without it a wide-but-legal geometry is rejected by MySQL in strict mode
		# (row lost) or truncated silently in non-strict -- producing exactly the
		# ragged list this validation exists to prevent, by way of the validation.
		return "Move census dropped: $field is ".length($hist{$field}).
			" chars, wider than the column"
			if (length($hist{$field}) > 160);
	}
	# Two histograms a 1.29.0+ producer appends (migration 046). OPTIONAL on the wire so
	# a 1.25-1.28 producer's row is still stored; absent is stored as '' and never as a
	# row of zeros, because a zero here is exactly the reading this stream is asked for.
	# Present, they are held to the same shape as the required five.
	# air_ms_standing joins them from 1.31.0 (migration 047), same rule.
	for my $field (qw(steps_ducked ground_ms_ducked_silent air_ms_standing)) {
		my $raw = $p->{$field};
		# Present but EMPTY is absent too. A plugin newer than its dodx module asks for a
		# histogram the module does not have; the native returns 0 cells and the producer
		# renders (field ""). Validating that as a 0-bucket histogram dropped the whole
		# row -- every census row on the fleet for a plugin-only wave. Store '' instead:
		# the same "not reported" the column already means, and the other fields survive.
		if (!defined($raw) || $raw !~ /\S/) { $hist{$field} = ""; next; }
		my @v = split(/\s+/, $raw);
		return "Move census dropped: $field has " . scalar(@v) . " buckets, expected $buckets"
			if (scalar(@v) != $buckets);
		for my $cell (@v) {
			return "Move census dropped: non-numeric $field"
				if ($cell !~ /^\d+$/);
		}
		$hist{$field} = join(" ", @v);
		return "Move census dropped: $field is ".length($hist{$field}).
			" chars, wider than the column"
			if (length($hist{$field}) > 160);
	}

	my $server_id = $g_servers{$s_addr}->{'id'};
	my $match_id_sql = "NULL";
	my $half = 0;
	if (ktpHasExplicitProducerContext($p->{matchid})) {
		my ($validated_half, $validated_map, $clock_error, $clock_source) =
			ktpResolveValidatedProducerEventContext(
				$p->{matchid}, $p->{half}, $p->{game_time} // 0, $p->{event_epoch});
		if ($clock_error ne "") {
			ktpWarnProducerClock("move", $clock_error);
			return "Move census dropped: $clock_error";
		}
		$match_id_sql = "'".quoteSQL($p->{matchid})."'";
		$half = $validated_half;
	} elsif (!$untracked && defined($g_ktpMatchContext{$s_addr}) && $g_ktpMatchContext{$s_addr}{match_id} ne "") {
		# Never for an untracked window: the producer said it belongs to no half, and
		# the daemon's receipt-time view would stamp warm-up as match time.
		if (!defined($g_ktpMatchContext{$s_addr}{round_live}) || $g_ktpMatchContext{$s_addr}{round_live}) {
			$match_id_sql = "'".quoteSQL($g_ktpMatchContext{$s_addr}{match_id})."'";
			$half = $g_ktpMatchContext{$s_addr}{half_num} || 0;
		}
	}

	# Same rule as doEvent_KTPShot: a missing or non-numeric sequence must become
	# SQL NULL, not 0. The UNIQUE key includes producer_sequence, and NULL never
	# collides with NULL, so the rows that have no real sequence lose only their
	# dedup guard instead of collapsing onto one another.
	my $wire_sequence = (defined($p->{sequence}) && $p->{sequence} =~ /^\d+$/ && $p->{sequence} >= 1)
		? int($p->{sequence}) : "NULL";

	# -1 is the producer's "no tap was observed this window". It must not be
	# stored: stamina 0 is a real reading, so there is no in-range value that can
	# stand for absence, which is what NULL is for.
	my $stam_min = "NULL";
	if (defined($p->{stam_tap_min}) && $p->{stam_tap_min} =~ /^-?\d+$/ &&
		int($p->{stam_tap_min}) >= 0) {
		$stam_min = int($p->{stam_tap_min});
	}

	my $counter = sub {
		my ($v) = @_;
		return 0 if (!defined($v) || $v !~ /^\d+$/);
		return int($v);
	};

	# Guarded like every other numeric field rather than left to Perl numification.
	# Numification is injection-safe, but "inf"/"nan" numify to Inf/NaN and then
	# stringify into the SQL literal -- which fails as a syntax error attributed to the
	# database instead of as a malformed marker attributed to the producer.
	return "Move census dropped: invalid game_time"
		if (defined($p->{game_time}) && $p->{game_time} !~ /^-?\d+(?:\.\d+)?$/);
	my $game_time = defined($p->{game_time}) ? ($p->{game_time} + 0) : 0;

	# stam_tap_min has no module-side clamp (-1 is its no-tap sentinel, and a clamp
	# would collide with it), so its bound is here, at the column it lands in. Out of
	# range is unusable rather than fatal: NULL says "no trustworthy reading", which is
	# exactly what an impossible one is.
	$stam_min = "NULL" if ($stam_min ne "NULL" && ($stam_min < 0 || $stam_min > 32767));

	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_move_census
			(server_id, match_id, half, player_id, map_name,
			 window_ms, buckets, bucket_width,
			 taps, taps_ground, taps_air,
			 ground_ms_standing, ground_ms_ducked, air_ms_ducked,
			 stam_tap_sum, stam_tap_min,
			 steps_ground, steps_ladder, sounds_water, pmove_sounds,
			 step_timer_fires,
			 steps_ducked, ground_ms_ducked_silent, air_ms_standing,
			 game_time, event_epoch, producer_sequence, event_time)
		VALUES
			(".int($server_id).", $match_id_sql, ".int($half).", ".int($player_id).
			", '".quoteSQL($p->{map} // "")."'".
			", ".$counter->($p->{window_ms}).", $buckets, $width".
			", ".$counter->($p->{taps}).
			", '".quoteSQL($hist{taps_ground})."'".
			", '".quoteSQL($hist{taps_air})."'".
			", '".quoteSQL($hist{ground_ms_standing})."'".
			", '".quoteSQL($hist{ground_ms_ducked})."'".
			", '".quoteSQL($hist{air_ms_ducked})."'".
			", ".$counter->($p->{stam_tap_sum}).", $stam_min".
			", ".$counter->($p->{steps_ground}).
			", ".$counter->($p->{steps_ladder}).
			", ".$counter->($p->{sounds_water}).
			", ".$counter->($p->{pmove_sounds}).
			", ".$counter->($p->{step_timer_fires}).
			", '".quoteSQL($hist{steps_ducked})."'".
			", '".quoteSQL($hist{ground_ms_ducked_silent})."'".
			", '".quoteSQL($hist{air_ms_standing})."'".
			", ".$game_time.
			", ".int($p->{event_epoch} // 0).", $wire_sequence".
			", FROM_UNIXTIME(".int($p->{event_epoch} // 0)."))
	");
	return "Move census SQL failed" if (!defined($rv));

	return "Move census logged: player=$player_id taps=".$counter->($p->{taps}).
		" steps=".$counter->($p->{steps_ground})." timer=".$counter->($p->{step_timer_fires});
}
# END KTP MOVE CENSUS STREAM

# BEGIN KTP AIM-VIS STREAM
# Tier 2.7: was the enemy a player aimed at ever transmitted to that player.
#
# Reads the dodx natives dodx_get_aim_vis_stats / dodx_reset_aim_vis_stats
# (KTPAMXX modules/dod/dodx/NBase.cpp). The module half has been live on the
# whole fleet for weeks with no reader; this is the destination, and it lands
# before any producer on purpose -- schema and daemon ahead of code is the safe
# direction, and the opposite order has already been paid for on this stream's
# siblings.
#
# THREE RULES THIS HANDLER EXISTS TO ENFORCE, all of them silent when broken:
#
#   1. ONLY THE ABSENCE IS SOUND. samples_unpacked says the server sent that
#      client nothing to draw. The complement says nothing at all -- PVS is
#      leaf-based and generous, and entities stay packed behind walls. So no
#      packed count is stored and none is derived.
#   2. THE DENOMINATOR IS LOAD-BEARING. samples_unpacked alone is not
#      interpretable, so it travels in the same row as samples_known, and a
#      malformed counter is DROPPED rather than defaulted to 0. Every other
#      ktp_* stream defaults its counters, which is right there and wrong here:
#      a 0 denominator reads as "this player took no samples" instead of as a
#      malformed marker.
#   3. UNKNOWN IS NEITHER SIDE. samples_unknown is not in samples_known and is
#      not evidence. Folding it into either one fabricates a rate.
#
# MEASURE-ONLY. No threshold, no ratio, no conclusion, here or in the schema.
sub doEvent_KTPAimVis
{
	my ($player_id, $p) = @_;
	return 0 if (!defined($player_id));

	my $manifest_key = ktpCaptureContextKey({
		matchid => $p->{matchid}, half => $p->{half},
	});
	my $manifest = defined($manifest_key)
		? $g_ktpAcceptedCaptureManifests{$manifest_key} : undef;
	# Gated on the capability bit, not on a schema ordinal. 23 is the floor the
	# authorizer itself uses; the bit is what says this producer ships the stream.
	return "Aim vis dropped: no accepted manifest carrying the aim_vis capability"
		if (!defined($manifest) || $manifest->{schema} < 23 || !$manifest->{aim_vis});

	# Tracked halves only, and the column is NOT NULL to match. The manifest gate
	# above already implies it -- an accepted manifest is keyed on matchid+half --
	# but saying so here keeps the refusal attributable instead of surfacing as a
	# NOT NULL violation from MySQL.
	return "Aim vis dropped: no explicit producer context"
		if (!ktpHasExplicitProducerContext($p->{matchid}));

	my ($validated_half, $validated_map, $clock_error, $clock_source) =
		ktpResolveValidatedProducerEventContext(
			$p->{matchid}, $p->{half}, $p->{game_time} // 0, $p->{event_epoch});
	if ($clock_error ne "") {
		ktpWarnProducerClock("aim_vis", $clock_error);
		return "Aim vis dropped: $clock_error";
	}
	my $match_id_sql = "'".quoteSQL($p->{matchid})."'";
	my $half = $validated_half;

	# Rule 2. Each of the three sample counters is required and must be a plain
	# non-negative integer. Nothing defaults to 0 here: see rule 2 in the header.
	my %n;
	for my $field (qw(samples_known samples_unpacked samples_unknown)) {
		my $raw = $p->{$field};
		return "Aim vis dropped: invalid $field"
			if (!defined($raw) || $raw !~ /^\d+$/ || $raw > 4294967295);
		$n{$field} = int($raw);
	}
	# Rule 1 as an arithmetic invariant: unpacked is a SUBSET of the answered
	# samples. Enforced here rather than as a CHECK constraint so a violation is
	# attributed to the producer that sent it, in a log line, instead of failing
	# an insert on a live stream against an unpinned MySQL version.
	return "Aim vis dropped: samples_unpacked exceeds samples_known"
		if ($n{samples_unpacked} > $n{samples_known});

	# The flush interval. Distinct from the per-sample lookback below, and the
	# names are the only thing keeping them apart: ktp_move_census has a column
	# literally called window_ms that IS its flush interval, so the collision is
	# live across tables. 0 is legitimate -- it means the producer could not
	# establish the interval boundary, not that the interval was empty.
	my $interval_ms = $p->{interval_ms};
	return "Aim vis dropped: invalid interval_ms"
		if (!defined($interval_ms) || $interval_ms !~ /^\d+$/ ||
			$interval_ms > 4294967295);
	$interval_ms = int($interval_ms);

	# The per-sample lookback the module actually used: interpolation depth plus
	# that player measured ping, summed over answered samples and the widest one.
	my $window_sum = $p->{window_ms_sum};
	my $window_max = $p->{window_ms_max};
	# Bounded as a digit STRING, not numerically: BIGINT UNSIGNED max does not
	# survive a float comparison, so a numeric guard lets the first overflowing
	# value through and MySQL decides what happens to it.
	return "Aim vis dropped: invalid window_ms_sum"
		if (!defined($window_sum) || $window_sum !~ /^\d+$/ ||
			length($window_sum) > 20 ||
			(length($window_sum) == 20 && $window_sum gt "18446744073709551615"));
	return "Aim vis dropped: invalid window_ms_max"
		if (!defined($window_max) || $window_max !~ /^\d+$/ ||
			$window_max > 4294967295);

	# Two invariants of the module, checked rather than trusted, because a
	# plausible-but-wrong window total silently rescales every mean computed from
	# this column later. Neither is a tuning knob: both are derived from the row.
	return "Aim vis dropped: window reported with no answered samples"
		if ($n{samples_known} == 0 && ($window_sum + 0 > 0 || $window_max + 0 > 0));
	return "Aim vis dropped: window exceeds the interval that produced it"
		if ($interval_ms > 0 && $window_max + 0 > $interval_ms);

	# 1 while the pack recorder hook was registered. 0 is a real and important
	# reading -- the instrument was off, every sample landed in unknown, and the
	# row says nothing about the player -- so it is stored, never inferred.
	my $recorder_live = $p->{recorder_live};
	return "Aim vis dropped: invalid recorder_live"
		if (!defined($recorder_live) || $recorder_live !~ /^[01]$/);

	# Same rule as doEvent_KTPShot and doEvent_KTPMove: a missing or non-numeric
	# sequence must become SQL NULL, not 0. The UNIQUE key includes
	# producer_sequence, and NULL never collides with NULL, so the rows that have
	# no real sequence lose only their dedup guard instead of collapsing onto one.
	my $wire_sequence = (defined($p->{sequence}) && $p->{sequence} =~ /^\d+$/ && $p->{sequence} >= 1)
		? int($p->{sequence}) : "NULL";

	# Guarded like every other numeric field rather than left to Perl
	# numification. Numification is injection-safe, but "inf"/"nan" numify to
	# Inf/NaN and then stringify into the SQL literal -- which fails as a syntax
	# error attributed to the database instead of as a malformed marker
	# attributed to the producer.
	return "Aim vis dropped: invalid game_time"
		if (defined($p->{game_time}) && $p->{game_time} !~ /^-?\d+(?:\.\d+)?$/);
	my $game_time = defined($p->{game_time}) ? ($p->{game_time} + 0) : 0;

	my $server_id = $g_servers{$s_addr}->{'id'};

	# ONE row. Numerator, denominator and the unknown count go in together, so no
	# retention or query choice can keep one without the others.
	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_aim_vis
			(server_id, match_id, half, player_id, map_name,
			 interval_ms,
			 samples_known, samples_unpacked, samples_unknown,
			 window_ms_sum, window_ms_max, recorder_live,
			 game_time, event_epoch, producer_sequence, event_time)
		VALUES
			(".int($server_id).", $match_id_sql, ".int($half).", ".int($player_id).
			", '".quoteSQL($p->{map} // "")."'".
			", ".$interval_ms.
			", ".$n{samples_known}.", ".$n{samples_unpacked}.", ".$n{samples_unknown}.
			", ".$window_sum.", ".$window_max.", ".int($recorder_live).
			", ".$game_time.
			", ".int($p->{event_epoch} // 0).", $wire_sequence".
			", FROM_UNIXTIME(".int($p->{event_epoch} // 0)."))
	");
	return "Aim vis SQL failed" if (!defined($rv));

	# Reported as the three raw counts. Deliberately not a percentage: a fraction
	# in the log is the first place a reader would take one as a finding, and the
	# only sound direction here needs its denominator in view.
	return "Aim vis logged: player=$player_id known=".$n{samples_known}.
		" unpacked=".$n{samples_unpacked}." unknown=".$n{samples_unknown}.
		" recorder_live=".int($recorder_live);
}
# END KTP AIM-VIS STREAM

# BEGIN KTP POSITION BATCH FLUSH
sub flushPositionEvents
{
	return if (scalar(@g_ktpPositionQueue) == 0);
	my $head = "
		INSERT INTO ktp_position_samples
			(server_id, match_id, half, player_id, team, pos_x, pos_y, pos_z,
			 is_alive, is_spectator, map_revision_sha256, game_time,
			 producer_sequence, event_epoch, event_time)
		VALUES
			";
	my $tail = "
	";
	my @rows = @g_ktpPositionQueue;
	my $rv = &execNonQuery($head . join(",\n\t\t\t", @g_ktpPositionQueue) . $tail);
	@g_ktpPositionQueue = ();
	# Tradeoff this batching accepts, stated plainly: on the per-row path a
	# failed INSERT returned "...SQL failed", which the call site matched on
	# /dropped|failed/i and turned into ktpRejectCaptureMarker -- so an SQL
	# failure reached ktp_capture_health as daemon_rejected. Batched, the
	# markers have already returned "queued" and that attribution is gone;
	# a failed batch is visible in the log (here and in execNonQuery) but not
	# in the health counters. Accepted deliberately: this converts a rare,
	# loud, already-logged failure into a log-only one, in exchange for
	# removing a constant silent one (the UDP intake loss this change exists
	# to fix). Restoring the attribution would mean carrying each queued
	# row's capture-context key and replaying rejections on failure.
	ktpReportBatchRetry("ktp_position_samples", $head, \@rows, $tail) if (!defined($rv));
	return $rv;
}
# END KTP POSITION BATCH FLUSH

# BEGIN KTP FLAG CAPTURE CREDIT
sub doEvent_KTPFlagCapture
{
	# KTP: per-player flag-capture completion. Same match_id/round_live
	# gating as doEvent_KTPPosition/doEvent_KTPDamage -- only tag with
	# match_id while the round is live, so warmup captures land with
	# match_id NULL rather than attributed to a match that isn't running.
	my ($player_id, $team, $flag_name) = @_;

	return 0 if (!defined($player_id));

	my $server_id = $g_servers{$s_addr}->{'id'};

	my $match_id_sql = "NULL";
	my $half = 0;
	if (defined($g_ktpMatchContext{$s_addr}) && $g_ktpMatchContext{$s_addr}{match_id} ne "") {
		if (!defined($g_ktpMatchContext{$s_addr}{round_live}) || $g_ktpMatchContext{$s_addr}{round_live}) {
			$match_id_sql = "'".quoteSQL($g_ktpMatchContext{$s_addr}{match_id})."'";
			$half = $g_ktpMatchContext{$s_addr}{half_num} || 0;
		}
	}

	my $flag_sql = defined($flag_name) && $flag_name ne "" ? "'".quoteSQL($flag_name)."'" : "NULL";
	my $team_sql = defined($team) && $team ne "" ? "'".quoteSQL($team)."'" : "NULL";

	&execNonQuery("
		INSERT INTO ktp_flag_captures
			(server_id, match_id, half, player_id, team, flag_name, event_time)
		VALUES
			($server_id, $match_id_sql, $half, $player_id, $team_sql, $flag_sql, NOW())
	");

	return "Flag capture logged: player=$player_id team=".($team // "?")." flag=".($flag_name // "?");
}
# END KTP FLAG CAPTURE CREDIT

sub doEvent_KTPFlagPosition
{
	# KTP: static per-flag position, upserted into ktp_flag_positions.
	# Fires once per map load (controlpoints_init), including warmup and
	# halftime reloads -- harmless, this is idempotent on the unique key.
	my ($map, $flag_index, $flag_name, $x, $y, $matchid, $half,
		$producer_sequence, $event_epoch,
		$default_owner, $points_for_cap, $team_points, $timetocap, $identity_resolved) = @_;
	# Wave 1 static flag metadata; NULL from a pre-wave-1 producer.
	my $meta_set = "default_owner = ".ktpIntOrNull($default_owner).",
			points_for_cap = ".ktpIntOrNull($points_for_cap).",
			team_points = ".ktpIntOrNull($team_points).",
			timetocap = ".ktpNumOrNull($timetocap).",
			identity_resolved = ".ktpIntOrNull($identity_resolved);

	return 0 if (!defined($map) || $map eq "" || !defined($flag_index));

	my $server_id = $g_servers{$s_addr}->{'id'};

	my $rv = &execNonQuery("
		INSERT INTO ktp_flag_positions
			(server_id, map_name, flag_index, flag_name, origin_x, origin_y,
			 default_owner, points_for_cap, team_points, timetocap, identity_resolved,
			 last_match_id, last_half, last_producer_sequence, last_event_epoch)
		VALUES
			($server_id, '".quoteSQL($map)."', ".int($flag_index).",
			 '".quoteSQL($flag_name)."', ".int($x // 0).", ".int($y // 0).",
			 ".ktpIntOrNull($default_owner).", ".ktpIntOrNull($points_for_cap).",
			 ".ktpIntOrNull($team_points).", ".ktpNumOrNull($timetocap).",
			 ".ktpIntOrNull($identity_resolved).",
			 ".(ktpHasExplicitProducerContext($matchid) ? "'".quoteSQL($matchid)."'" : "NULL").",
			 ".int($half // 0).", ".int($producer_sequence // 0).",
			 ".int($event_epoch // 0)."
		)
		ON DUPLICATE KEY UPDATE
			flag_name = '".quoteSQL($flag_name)."',
			origin_x = ".int($x // 0).",
			origin_y = ".int($y // 0).",
			$meta_set,
			last_match_id = ".(ktpHasExplicitProducerContext($matchid) ? "'".quoteSQL($matchid)."'" : "NULL").",
			last_half = ".int($half // 0).",
			last_producer_sequence = ".int($producer_sequence // 0).",
			last_event_epoch = ".int($event_epoch // 0)."
	");

	return "Flag position SQL failed" if (!defined($rv));
	return "Flag position recorded: map=$map flag_index=$flag_index name=$flag_name x=$x y=$y";
}

sub doEvent_KTPFlagState
{
	my ($map, $flag_index, $flag_name, $owner, $initial, $game_time,
		$explicit_matchid, $explicit_half, $producer_sequence, $event_epoch,
		$round_time_left) = @_;

	return "Flag state dropped: missing map or flag index"
		if (!defined($map) || $map eq "" || !defined($flag_index));
	return "Flag state dropped: invalid owner"
		if (!defined($owner) || $owner !~ /^\d+$/ || $owner < 0 || $owner > 2);

	# Never a NULL-match row. A proven producer tuple decides the match, because the
	# freeze-time flag reset and a late round-winning capture both arrive after
	# KTP_ROUND_FREEZE; only legacy producers keep the receipt-time round_live gate.
	my ($match_id, $half);
	if (ktpHasExplicitProducerContext($explicit_matchid)) {
		my ($validated_half, $validated_map, $context_error) =
			ktpResolveValidatedProducerEventContext(
				$explicit_matchid, $explicit_half, $game_time, $event_epoch);
		$context_error = "producer map disagrees with interval"
			if ($context_error eq "" && $validated_map ne $map);
		# Refuse, never borrow. Falling through stores the row at FROM_UNIXTIME(0)
		# under whatever match the daemon holds, behind a warning that reads as handled.
		if ($context_error ne "") {
			ktpWarnProducerClock("flag_state", $context_error);
			return "Flag state dropped: $context_error";
		}
		($match_id, $half) = ($explicit_matchid, int($validated_half));
	}
	if (!defined($match_id)) {
		return "Flag state dropped: outside live match context"
			if (!defined($g_ktpMatchContext{$s_addr}) ||
				$g_ktpMatchContext{$s_addr}{match_id} eq "" ||
				(defined($g_ktpMatchContext{$s_addr}{round_live}) &&
				 !$g_ktpMatchContext{$s_addr}{round_live}));
		$match_id = $g_ktpMatchContext{$s_addr}{match_id};
		$half = $g_ktpMatchContext{$s_addr}{half_num} || 0;
	}

	my $server_id = $g_servers{$s_addr}->{'id'};
	my $flag_sql = defined($flag_name) && $flag_name ne ""
		? "'".quoteSQL($flag_name)."'" : "NULL";
	my $initial_sql = $initial ? 1 : 0;
	my $game_time_sql = defined($game_time) ? ($game_time + 0) : 0;

	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_flag_state_events
			(server_id, match_id, half, map_name, flag_index, flag_name,
			 owner_team, is_initial, game_time, round_time_left,
			 producer_sequence, event_epoch, event_time)
		VALUES
			($server_id, '".quoteSQL($match_id)."', ".int($half).",
			 '".quoteSQL($map)."', ".int($flag_index).", $flag_sql,
			 ".int($owner).", $initial_sql, $game_time_sql, ".ktpNumOrNull($round_time_left).",
			 ".int($producer_sequence // 0).", ".int($event_epoch // 0).",
			 FROM_UNIXTIME(".int($event_epoch // 0)."))
	");

	return "Flag state SQL failed" if (!defined($rv));
	return "Flag state logged: match=$match_id half=$half flag=$flag_index owner=$owner initial=$initial_sql";
}

# BEGIN KTP WAVE-2 STREAMS
# Shared shape for the three wave 2 markers: validate the producer clock and
# resolve the (match, half) interval exactly like grenade_entity, then resolve
# every player string through the durable identity path. An unresolved player
# is a correlation failure (counted as such in capture health), never a row
# with a guessed id.
sub ktpWave2Context
{
	my ($stream, $p, @required) = @_;
	for my $field (@required) {
		return "missing $field" if (!defined($p->{$field}) || $p->{$field} eq "");
	}
	my ($half, $map, $context_error, $context_source) =
		ktpResolveValidatedProducerEventContext(
			$p->{matchid}, $p->{half}, $p->{game_time} // 0, $p->{event_epoch});
	if ($context_error ne "" || $map ne $p->{map}) {
		my $error = $context_error ne "" ? $context_error : "producer map disagrees with interval";
		$p->{"_ktp_correlation_failure"} = 1;
		&printEvent("KTP_".uc($stream)."_DROP", "$stream dropped: $error (match=$p->{matchid})", 1, 1);
		return $error;
	}
	$p->{_half} = $half;
	$p->{_map} = $map;
	return "";
}

sub ktpWave2Player
{
	my ($stream, $p, $field) = @_;
	my $identity = ktpParsePlayerIdentity($p->{$field});
	my $player_id = $identity ? ktpResolvePlayerIdentity($identity) : 0;
	if (!$identity || !$player_id) {
		$p->{"_ktp_correlation_failure"} = 1;
		&printEvent("KTP_".uc($stream)."_DROP", "$stream dropped: $field identity unresolved", 1, 1);
		return (0, 0);
	}
	return ($player_id, int($identity->{userid}));
}

# round_time_left is optional (schema 25, stats_logging 1.26.1): absent from
# older producers and stored NULL, never required, so schema 21-25 rows without
# it still land.
sub doEvent_KTPScoreEvent
{
	my ($p) = @_;
	my $error = ktpWave2Context("score", $p, qw(matchid half map player delta total
		flag_index dll_index identity_resolved game_time event_epoch sequence));
	return "Score event dropped: $error" if ($error ne "");
	my ($player_id, $userid) = ktpWave2Player("score", $p, "player");
	return "Score event dropped: player identity unresolved" if (!$player_id);
	my $flag_sql = (defined($p->{flag_name}) && $p->{flag_name} ne "" && $p->{flag_name} ne "-")
		? "'".quoteSQL($p->{flag_name})."'" : "NULL";
	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_score_events
			(server_id, match_id, half, map_name, player_id, engine_userid,
			 delta, total, flag_index, dll_index, flag_name, identity_resolved,
			 round_time_left, game_time, event_epoch, producer_sequence, event_time)
		VALUES
			(".int($g_servers{$s_addr}->{'id'}).", '".quoteSQL($p->{matchid})."', ".int($p->{_half}).",
			 '".quoteSQL($p->{_map})."', ".int($player_id).", ".int($userid).",
			 ".int($p->{delta}).", ".int($p->{total}).", ".int($p->{flag_index}).",
			 ".int($p->{dll_index}).", $flag_sql, ".($p->{identity_resolved} ? 1 : 0).",
			 ".ktpNumOrNull($p->{round_time_left}).",
			 ".sprintf("%.2f", $p->{game_time} + 0).", ".int($p->{event_epoch}).",
			 ".int($p->{sequence}).", FROM_UNIXTIME(".int($p->{event_epoch})."))
	");
	return "Score event SQL failed" if (!defined($rv));
	return "Score event logged: player=$player_id delta=$p->{delta} flag=$p->{flag_index}";
}

sub doEvent_KTPPlayerState
{
	my ($p) = @_;
	my $error = ktpWave2Context("player_state", $p, qw(kind matchid half map player class
		position yaw game_time event_epoch sequence));
	return "Player state dropped: $error" if ($error ne "");
	return "Player state dropped: invalid kind"
		if ($p->{kind} !~ /^(?:prone|unprone|deploy|undeploy)$/);
	my ($player_id, $userid) = ktpWave2Player("player_state", $p, "player");
	return "Player state dropped: player identity unresolved" if (!$player_id);
	my ($x, $y, $z) = ("NULL", "NULL", "NULL");
	($x, $y, $z) = (int($1), int($2), int($3))
		if ($p->{position} =~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/);
	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_player_state_events
			(server_id, match_id, half, map_name, player_id, engine_userid, kind,
			 player_class, pos_x, pos_y, pos_z, yaw, game_time, event_epoch,
			 producer_sequence, event_time)
		VALUES
			(".int($g_servers{$s_addr}->{'id'}).", '".quoteSQL($p->{matchid})."', ".int($p->{_half}).",
			 '".quoteSQL($p->{_map})."', ".int($player_id).", ".int($userid).",
			 '".quoteSQL($p->{kind})."', ".ktpIntOrNull($p->{class}).", $x, $y, $z,
			 ".ktpAngleOrNull($p->{yaw}).", ".sprintf("%.2f", $p->{game_time} + 0).",
			 ".int($p->{event_epoch}).", ".int($p->{sequence}).",
			 FROM_UNIXTIME(".int($p->{event_epoch})."))
	");
	return "Player state SQL failed" if (!defined($rv));
	return "Player state logged: player=$player_id kind=$p->{kind}";
}

sub doEvent_KTPDuel
{
	my ($p) = @_;
	my $error = ktpWave2Context("duel", $p, qw(matchid half map attacker victim kills
		deaths headshots teamkills shots hits damage bodyhits event_epoch sequence));
	return "Duel dropped: $error" if ($error ne "");
	my ($attacker_id, $attacker_userid) = ktpWave2Player("duel", $p, "attacker");
	return "Duel dropped: attacker identity unresolved" if (!$attacker_id);
	my ($victim_id, $victim_userid) = ktpWave2Player("duel", $p, "victim");
	return "Duel dropped: victim identity unresolved" if (!$victim_id);
	my @bh = split(/\s+/, $p->{bodyhits});
	return "Duel dropped: invalid bodyhits" if (@bh != 8 || grep { !/^-?\d+$/ } @bh);
	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_duel_stats
			(server_id, match_id, half, map_name, attacker_id, attacker_userid,
			 victim_id, victim_userid, kills, deaths, headshots, teamkills, shots,
			 hits, damage, bh_generic, bh_head, bh_chest, bh_stomach, bh_leftarm,
			 bh_rightarm, bh_leftleg, bh_rightleg, event_epoch, producer_sequence,
			 event_time)
		VALUES
			(".int($g_servers{$s_addr}->{'id'}).", '".quoteSQL($p->{matchid})."', ".int($p->{_half}).",
			 '".quoteSQL($p->{_map})."', ".int($attacker_id).", ".int($attacker_userid).",
			 ".int($victim_id).", ".int($victim_userid).", ".int($p->{kills}).",
			 ".int($p->{deaths}).", ".int($p->{headshots}).", ".int($p->{teamkills}).",
			 ".int($p->{shots}).", ".int($p->{hits}).", ".int($p->{damage}).",
			 ".join(", ", map { int($_) } @bh).",
			 ".int($p->{event_epoch}).", ".int($p->{sequence}).",
			 FROM_UNIXTIME(".int($p->{event_epoch})."))
	");
	return "Duel SQL failed" if (!defined($rv));
	return "Duel logged: attacker=$attacker_id victim=$victim_id kills=$p->{kills}";
}
sub doEvent_KTPGrenadeThrow
{
	my ($p) = @_;
	my $error = ktpWave2Context("grenade_throw", $p, qw(matchid half map player weapon_id
		weapon_type position yaw pitch game_time event_epoch sequence));
	return "Grenade throw dropped: $error" if ($error ne "");
	return "Grenade throw dropped: invalid weapon_type"
		if ($p->{weapon_type} !~ /^(?:handgrenade|stickgrenade|mills_bomb|handgrenade_ex|stickgrenade_ex)$/);
	my ($player_id, $userid) = ktpWave2Player("grenade_throw", $p, "player");
	return "Grenade throw dropped: player identity unresolved" if (!$player_id);
	my ($x, $y, $z) = ("NULL", "NULL", "NULL");
	($x, $y, $z) = (int($1), int($2), int($3))
		if ($p->{position} =~ /^(-?\d+)\s+(-?\d+)\s+(-?\d+)$/);
	my $rv = &execNonQuery("
		INSERT IGNORE INTO ktp_grenade_throw_events
			(server_id, match_id, half, map_name, player_id, engine_userid,
			 weapon_id, weapon_type, pos_x, pos_y, pos_z, yaw, pitch, game_time,
			 event_epoch, producer_sequence, event_time)
		VALUES
			(".int($g_servers{$s_addr}->{'id'}).", '".quoteSQL($p->{matchid})."', ".int($p->{_half}).",
			 '".quoteSQL($p->{_map})."', ".int($player_id).", ".int($userid).",
			 ".int($p->{weapon_id}).", '".quoteSQL($p->{weapon_type})."', $x, $y, $z,
			 ".ktpAngleOrNull($p->{yaw}).", ".ktpAngleOrNull($p->{pitch}).",
			 ".sprintf("%.2f", $p->{game_time} + 0).", ".int($p->{event_epoch}).",
			 ".int($p->{sequence}).", FROM_UNIXTIME(".int($p->{event_epoch})."))
	");
	return "Grenade throw SQL failed" if (!defined($rv));
	return "Grenade throw logged: player=$player_id weapon=$p->{weapon_type}";
}
# END KTP WAVE-2 STREAMS

# BEGIN KTP SCORETRACKER
# The audit trail of a final score KTPScoreTracker changed at timelimit. The line
# has no half: the live context gives it, else the match's newest half on this
# server, which means the half end reached us first.
sub doEvent_KTPCapoutRecovery
{
	my ($outcome, $p) = @_;
	my $matchid = $p->{matchid} // "";
	my $team = $p->{team} // "";
	my $bonus = $p->{bonus} // "";
	return "Capout recovery dropped: missing matchid" if ($matchid eq "");
	return "Capout recovery dropped: matchid longer than 64" if (length($matchid) > 64);
	return "Capout recovery dropped: team '$team' is not Allies or Axis"
		if ($team !~ /^(?:Allies|Axis)\z/);
	return "Capout recovery dropped: bonus '$bonus' is not a positive integer"
		if ($bonus !~ /^[1-9]\d{0,8}\z/);
	my $server_id = $g_servers{$s_addr}->{'id'};
	return "Capout recovery dropped: server has no id"
		if (!defined($server_id) || $server_id !~ /^\d+\z/);

	my ($half_sql, $source_sql) = ("NULL", "NULL");
	my $ctx = $g_ktpMatchContext{$s_addr};
	if (defined($ctx) && ($ctx->{match_id} // "") eq $matchid && int($ctx->{half_num} || 0) >= 1) {
		($half_sql, $source_sql) = (int($ctx->{half_num}), "'context'");
	} else {
		my $result = &doQuery("
			SELECT half FROM ktp_matches
			WHERE match_id = '".quoteSQL($matchid)."' AND server_id = ".int($server_id)."
			ORDER BY start_time DESC, id DESC LIMIT 1
		");
		if ($result) {
			my ($half) = $result->fetchrow_array;
			$result->finish;
			($half_sql, $source_sql) = (int($half), "'interval'")
				if (defined($half) && $half =~ /^\d+\z/ && $half >= 1);
		}
	}

	my $int_or_null = sub { my ($v) = @_; (defined($v) && $v =~ /^-?\d{1,9}\z/) ? int($v) : "NULL" };
	my $cps = $int_or_null->($p->{cps});
	$cps = "NULL" if ($cps ne "NULL" && ($cps < 0 || $cps > 255));
	my $elapsed = ktpNumOrNull($p->{elapsed});
	$elapsed = "NULL" if ($elapsed ne "NULL" && ($elapsed < 0 || $elapsed >= 100000));
	my $map = $g_servers{$s_addr}->{map} // "";
	my $map_sql = ($map ne "") ? "'".quoteSQL($map)."'" : "NULL";

	my $rv = &execNonQuery("
		INSERT INTO ktp_capout_recoveries
			(server_id, match_id, half, half_source, outcome, team, bonus,
			 old_score, new_score, cps, elapsed, map_name, event_time)
		VALUES
			(".int($server_id).", '".quoteSQL($matchid)."', $half_sql, $source_sql,
			 '$outcome', '$team', ".int($bonus).",
			 ".$int_or_null->($p->{old_score}).", ".$int_or_null->($p->{new_score}).",
			 $cps, $elapsed, $map_sql, NOW())
	");
	return "Capout recovery SQL failed" if (!defined($rv));
	return "Capout recovery $outcome: match=$matchid half=".($half_sql eq "NULL" ? "?" : $half_sql)
		." team=$team bonus=$bonus";
}
# END KTP SCORETRACKER

# Capture events are proved against [start_time, end_time] on the producer's clock,
# so a boundary stamped NOW() is late by the ingest backlog and rejects the go-live
# snapshot. No epoch (older producer) keeps NOW(); one out of bounds falls back loudly.
sub ktpBoundaryTimeSql
{
	my ($event_epoch, $what, $now) = @_;

	return "NOW()" if (!defined($event_epoch) || $event_epoch eq "");
	$now = time() if (!defined($now));
	if ($event_epoch !~ /^[1-9]\d{0,18}$/ ||
		$event_epoch < $now - $KTP_BOUNDARY_EPOCH_MAX_LAG ||
		$event_epoch > $now + $KTP_BOUNDARY_EPOCH_MAX_LEAD) {
		&printAlarm("KTP_BOUNDARY_CLOCK", "$what: producer event_epoch '$event_epoch' "
			."is outside [now-${KTP_BOUNDARY_EPOCH_MAX_LAG}s, now+${KTP_BOUNDARY_EPOCH_MAX_LEAD}s] "
			."of $now; using NOW()");
		return "NOW()";
	}
	# The resolver refuses an interval that starts after its own NOW(), so a
	# producer a fraction of a second ahead must not put the boundary there.
	return "NOW()" if ($event_epoch > $now);
	return "FROM_UNIXTIME(".int($event_epoch).")";
}

# An end from the producer's clock can precede a start this daemon stamped late;
# the resolver and the replay reopen both refuse an interval that ends first.
sub ktpBoundaryEndSql
{
	my ($time_sql) = @_;
	return ($time_sql eq "NOW()") ? "NOW()" : "GREATEST(start_time, $time_sql)";
}

#
# KTP: Reopen a closed interval for a half that is starting again.
#
# A replayed half re-enters with its interval already closed, and the upsert in
# doEvent_KTPMatchStart refreshes neither boundary -- so the resolver holds no
# interval containing the replay's own event epochs, and every event-time-gated
# stream in that half is dropped with nothing to recover the rows from.
#
# A reused match_id inheriting a stale interval is the other shape and must keep
# failing closed, so a reopen is bounded by session age, and another map only
# replaces a half whose match ended without a result. That includes a half 1
# played to its end before half 2 was abandoned. Every refusal is
# reported, or it looks exactly like a half that never had a row.
#
sub ktpReopenReplayedHalfInterval
{
	my ($matchid, $map, $half_num, $server_id, $start_sql) = @_;
	$start_sql = "NOW()" if (!defined($start_sql));

	return "no server context"
		if (!defined($server_id) || $server_id !~ /^\d+$/);

	my $result = &doQuery("
		SELECT map_name,
		       UNIX_TIMESTAMP(start_time) AS start_epoch,
		       UNIX_TIMESTAMP(end_time) AS end_epoch,
		       UNIX_TIMESTAMP() AS now_epoch
		FROM ktp_matches
		WHERE server_id = ".int($server_id)."
		  AND match_id = '".&quoteSQL($matchid)."'
		  AND half = ".int($half_num)."
		  AND end_time IS NOT NULL
	");
	return "interval lookup failed" if (!$result);
	my $row = $result->fetchrow_hashref();
	$result->finish();

	# A first start, or a duplicate log line whose interval is still open.
	# Leaving start_time alone is what keeps that duplicate inert.
	return "no closed interval" if (!defined($row));

	return "closed interval has an unreadable clock"
		if (!defined($row->{start_epoch}) || $row->{start_epoch} !~ /^\d+$/ ||
			!defined($row->{end_epoch}) || $row->{end_epoch} !~ /^\d+$/ ||
			!defined($row->{now_epoch}) || $row->{now_epoch} !~ /^\d+$/ ||
			$row->{end_epoch} < $row->{start_epoch});

	my $age = $row->{now_epoch} - $row->{start_epoch};
	if ($age > $KTP_REPLAY_REOPEN_MAX_AGE) {
		&printEvent("KTP", "Declined to reopen $matchid half $half_num: the closed "
			."interval started ${age}s ago, beyond one session", 1);
		return "closed interval predates this session";
	}

	# On the same map only end_time moves: a fresh start_time would put the half's
	# own earlier events outside their interval, the same loss by another route.
	my $moved_sql = "";
	my $old_map = defined($row->{map_name}) ? $row->{map_name} : "";
	# The DB collation is case-insensitive, so compare the map in Perl.
	if (!defined($map) || $map eq "" || $old_map ne $map) {
		my $status = ktpHalfEndStatus($matchid, $server_id, $half_num);
		if (!defined($map) || $map eq "" ||
			$status !~ /^(?:forcereset|cancelled|abandoned(?:_[a-z0-9_]+)?)\z/) {
			&printEvent("KTP", "Declined to reopen $matchid half $half_num: the closed "
				."interval is on '$old_map', not the starting map '".(defined($map) ? $map : "")
				."', and its end status '$status' does not say it was abandoned", 1);
			return "map disagrees with closed interval";
		}
		# One row holds one map, so it describes the replay alone. The abandoned
		# attempt's rows keep their own epochs, which now precede start_time.
		$moved_sql = ", map_name = '".&quoteSQL($map)."', start_time = $start_sql";
	}

	my $rv = &execNonQuery("
		UPDATE ktp_matches
		SET end_time = NULL$moved_sql
		WHERE server_id = ".int($server_id)."
		  AND match_id = '".&quoteSQL($matchid)."'
		  AND half = ".int($half_num)."
		  AND end_time IS NOT NULL
	");
	return "reopen failed" if (!defined($rv) || $rv < 1);

	# Its own statement, so a database without the column still reopens the half.
	&execNonQuery("
		UPDATE ktp_matches
		SET end_status = NULL
		WHERE server_id = ".int($server_id)."
		  AND match_id = '".&quoteSQL($matchid)."'
		  AND half = ".int($half_num)."
		  AND end_status IS NOT NULL
	");

	# A stored score is added to, so the abandoned attempt's would stay in the total.
	&execNonQuery("
		UPDATE ktp_match_stats
		SET score = 0
		WHERE match_id = '".&quoteSQL($matchid)."'
		  AND half = ".int($half_num)."
	") if ($moved_sql ne "");

	# The aborted interval's length is the only forensic this daemon holds for
	# what closed it early; the trigger itself is only in the game server's log.
	&printEvent("KTP", "Match interval reopened: $matchid half $half_num on $map "
		."(replayed; the closed interval ran "
		.($row->{end_epoch} - $row->{start_epoch})."s"
		.($moved_sql ne "" ? " on $old_map from epoch $row->{start_epoch}" : "").")", 1);
	return "reopened";
}

# Its own query, so a database without the column still reopens a same-map replay.
sub ktpHalfEndStatus
{
	my ($matchid, $server_id, $half_num) = @_;
	my $result = &doQuery("
		SELECT end_status FROM ktp_matches
		WHERE server_id = ".int($server_id)."
		  AND match_id = '".&quoteSQL($matchid)."'
		  AND half = ".int($half_num)."
	");
	return "" if (!$result);
	my $row = $result->fetchrow_hashref();
	$result->finish();
	return (defined($row) && defined($row->{end_status})) ? $row->{end_status} : "";
}

# BEGIN KTP MATCH CONTEXT LIFETIME
# A context ends only on KTP_MATCH_END/KTP_HALF_END. When that line is lost, or
# the game server dies mid-match, the context would tag every later frag on the
# server into the finished match, so it also ends after a long silence: any line
# naming the match keeps it alive, and a live half names it every few seconds.
sub ktpTouchMatchContext
{
	my ($line, $now) = @_;
	my $ctx = $g_ktpMatchContext{$s_addr};
	if (!defined($ctx)) {
		my $expired = $g_ktpExpiredContext{$s_addr};
		if (defined($expired)) {
			if ($line =~ /KTP_(?:MATCH_START|MATCH_END|HALF_END)\s/) {
				delete $g_ktpExpiredContext{$s_addr};
			} elsif (index($line, '(matchid "'.$expired->{match_id}.'")') >= 0) {
				ktpReviveExpiredContext($now);
				return;
			}
		}
		return if ($g_stdin || $g_ktpContextRebuildDone{$s_addr});
		# A boundary line sets or clears the context itself.
		if ($line =~ /KTP_(?:MATCH_START|MATCH_END|HALF_END)\s/) {
			$g_ktpContextRebuildDone{$s_addr} = 1;
			return;
		}
		ktpRebuildMatchContext($now);
		$ctx = $g_ktpMatchContext{$s_addr};
		return if (!defined($ctx));
	}
	if (index($line, '(matchid "'.$ctx->{match_id}.'")') >= 0) {
		$ctx->{last_seen_at} = $now;
		delete $ctx->{rebuilt_unconfirmed};
	}
}

sub ktpExpireIdleMatchContexts
{
	my ($now) = @_;
	foreach my $addr (keys %g_ktpMatchContext) {
		my $ctx = $g_ktpMatchContext{$addr};
		if (!defined($ctx->{last_seen_at})) {
			$ctx->{last_seen_at} = $now;
			next;
		}
		my $idle = $now - $ctx->{last_seen_at};
		my $unconfirmed = $ctx->{rebuilt_unconfirmed} ? 1 : 0;
		next if ($idle <= ($unconfirmed ? $KTP_REBUILT_CONTEXT_DEADLINE : $KTP_CONTEXT_MAX_IDLE));
		my $mid = $ctx->{match_id};
		my $half = int($ctx->{half_num} || 0);
		&printAlarm("KTP_CONTEXT_EXPIRED", "server $addr: match $mid half $half "
			.($unconfirmed
				? "was rebuilt after a restart and no line named it in ${idle}s"
				: "went ${idle}s with no line naming it")
			.", so its KTP_MATCH_END/KTP_HALF_END never arrived. Context dropped and its "
			."open ktp_matches interval closed as 'expired'; play on this server is untagged "
			."until the next KTP_MATCH_START.");
		delete $g_ktpMatchContext{$addr};
		ktpCloseExpiredInterval($addr, $mid, $half, $ctx->{last_seen_at});
		$g_ktpExpiredContext{$addr} = { %$ctx };
		next if (grep { ($_->{match_id} // "") eq $mid } values %g_ktpMatchContext);
		# A failed write keeps the scores for the shutdown flush to retry.
		delete $g_ktpScoreAccum{$mid} if (ktpPersistMatchScores($mid) >= 0);
	}
}

# A line naming an expired match means the expiry was wrong (a long pause, a
# log outage): reopen the half so its later lines still prove into it.
sub ktpReviveExpiredContext
{
	my ($now) = @_;
	my $exp = delete $g_ktpExpiredContext{$s_addr};
	my $server = $g_servers{$s_addr};
	my $half = int($exp->{half_num} || 0);
	if (defined($server) && defined($server->{'id'}) && $server->{'id'} =~ /^\d+$/ && $half >= 1) {
		&execNonQuery("UPDATE ktp_matches SET end_time = NULL, end_status = NULL
			WHERE match_id = '".quoteSQL($exp->{match_id})."'
			AND server_id = ".int($server->{'id'})."
			AND half = $half
			AND end_status = 'expired'");
	}
	my %ctx = %$exp;
	delete $ctx{rebuilt_unconfirmed};
	$ctx{last_seen_at} = $now;
	$g_ktpMatchContext{$s_addr} = \%ctx;
	&printAlarm("KTP_CONTEXT_EXPIRED", "server $s_addr: match ".$exp->{match_id}." half $half "
		."was named again after its context expired. Context and ktp_matches interval reopened; "
		."its earlier expiry alarm was wrong.");
}

# A lost end otherwise leaves the half open for good, and an open interval
# still proves later lines carrying that id into the dead match.
sub ktpCloseExpiredInterval
{
	my ($addr, $matchid, $half, $last_seen_at) = @_;
	my $server = $g_servers{$addr};
	return 0 if (!defined($server) || !defined($server->{'id'}) ||
		$server->{'id'} !~ /^\d+$/ || $half < 1);
	my $where = "WHERE match_id = '".quoteSQL($matchid)."'
		AND server_id = ".int($server->{'id'})."
		AND half = ".int($half)."
		AND end_time IS NULL";
	# Its own statement and first, so a database without the column still closes the interval.
	&execNonQuery("UPDATE ktp_matches SET end_status = 'expired' $where AND end_status IS NULL");
	return &execNonQuery("UPDATE ktp_matches SET end_time = "
		.&ktpBoundaryEndSql("FROM_UNIXTIME(".int($last_seen_at).")")." $where");
}

# After a daemon restart the open half is still in ktp_matches. Trust it only
# when it is the server's single open row, on the map the server is running,
# and younger than the idle ceiling, so a match whose end was lost stays dead.
sub ktpRebuildMatchContext
{
	my ($now) = @_;
	my $server = $g_servers{$s_addr};
	return if (!defined($server) || !defined($server->{'id'}) ||
		$server->{'id'} !~ /^\d+$/);
	# Read the field, not get_map(): that can block on rcon. Retry once it is known.
	my $map = &ktpValidMapName($server->{map});
	return if ($map eq "");
	$g_ktpContextRebuildDone{$s_addr} = 1;

	my $result = &doQuery("
		SELECT match_id, half, map_name, match_type
		FROM ktp_matches
		WHERE server_id = ".int($server->{'id'})."
		  AND end_time IS NULL
		  AND start_time >= NOW() - INTERVAL ".int($KTP_CONTEXT_MAX_IDLE)." SECOND
		LIMIT 2
	");
	return if (!$result);
	my @rows = ();
	while (my $row = $result->fetchrow_hashref()) {
		push @rows, $row;
	}
	$result->finish();
	return if (scalar(@rows) == 0);

	my $row = $rows[0];
	my $why = "";
	if (scalar(@rows) != 1) {
		$why = "more than one open interval";
	} elsif (!defined($row->{match_id}) || $row->{match_id} eq "" ||
		$row->{match_id} !~ /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$/) {
		$why = "unusable match_id";
	} elsif (!defined($row->{half}) || $row->{half} !~ /^\d+$/ || $row->{half} < 1) {
		$why = "unusable half";
	} elsif (!defined($row->{map_name}) || $row->{map_name} ne $map) {
		# The DB collation is case-insensitive, so compare the map in Perl.
		$why = "open interval is on '".(defined($row->{map_name}) ? $row->{map_name} : "")
			."', server is on '$map'";
	}
	if ($why ne "") {
		&printEvent("KTP", "Declined to rebuild match context: $why", 1);
		return;
	}

	$g_ktpMatchContext{$s_addr} = {
		match_id => $row->{match_id},
		match_type => $row->{match_type},
		map => $map,
		half => int($row->{half}),
		half_num => int($row->{half}),
		round_live => 1,
		players_tracked => {},
		last_seen_at => $now,
		rebuilt => 1,
		rebuilt_unconfirmed => 1
	};
	&printEvent("KTP", "Match context rebuilt from ktp_matches: ".$row->{match_id}
		." half ".int($row->{half})." on $map", 1);
}
# Aggregation runs only from KTP_MATCH_END, so a lost end leaves a match with
# no totals and nothing says so. Report each once; never aggregate from here,
# because a lost end also means nobody knows which halves are complete.
sub ktpReportUnaggregatedMatches
{
	my $result = &doQuery("
		SELECT m.match_id, COUNT(*) AS halves, SUM(m.end_time IS NULL) AS open_halves,
		       MAX(m.end_status) AS end_status,
		       (SELECT COUNT(*) FROM ktp_match_players mp WHERE mp.match_id = m.match_id) AS roster,
		       TIMESTAMPDIFF(SECOND, MAX(COALESCE(m.end_time, m.start_time)), NOW()) AS idle
		FROM ktp_matches m
		LEFT JOIN ktp_match_stats s ON s.match_id = m.match_id AND s.half = 0
		WHERE m.start_time >= NOW() - INTERVAL ".int($KTP_UNAGGREGATED_LOOKBACK)." SECOND
		  AND s.id IS NULL
		GROUP BY m.match_id
		HAVING MAX(COALESCE(m.end_time, m.start_time)) < NOW() - INTERVAL ".int($KTP_UNAGGREGATED_SETTLE)." SECOND
		ORDER BY m.match_id
	");
	return -1 if (!$result);
	my %live = map { ($_->{match_id} // "") => 1 } values %g_ktpMatchContext;
	my $seeding = !$g_ktpUnaggregatedSeeded;
	$g_ktpUnaggregatedSeeded = 1;
	my @backlog = ();
	my $reported = 0;
	while (my $row = $result->fetchrow_hashref()) {
		my $mid = $row->{match_id};
		next if (!defined($mid) || $live{$mid} || $g_ktpUnaggregatedReported{$mid});
		my $status = $row->{end_status};
		my $end_lost = (!defined($status) || $status eq "expired");
		# An end that arrived for a match with no enemy frag has nothing to aggregate.
		next if (!$end_lost && !int($row->{roster} || 0));
		$g_ktpUnaggregatedReported{$mid} = 1;
		if ($seeding) {
			push @backlog, $mid;
			next;
		}
		$g_ktp_unaggregated_count++;
		$reported++;
		&printAlarm("KTP_MATCH_UNAGGREGATED", "match $mid has no totals row in ktp_match_stats: "
			.int($row->{halves} || 0)." half row(s), ".int($row->{open_halves} || 0)." still open, end_status "
			.(defined($status) ? $status : "none").", ".int($row->{roster} || 0)." rostered player(s)"
			.", idle ".int($row->{idle} || 0)."s. "
			.($end_lost
				? "Its KTP_MATCH_END never arrived."
				: "Its KTP_MATCH_END arrived but the aggregation did not land."));
	}
	$result->finish();
	# Whatever the previous process already reported is summarised once, not re-alarmed per match.
	if (@backlog) {
		my $shown = join(", ", @backlog[0 .. ($#backlog < 9 ? $#backlog : 9)]);
		&printAlarm("KTP_MATCH_UNAGGREGATED", scalar(@backlog)." match(es) from the last "
			.int($KTP_UNAGGREGATED_LOOKBACK / 3600)."h already lacked totals when this process "
			."started: $shown".(scalar(@backlog) > 10 ? ", ..." : "")
			.". Not counted again on the health line.");
	}
	return $reported;
}
# END KTP MATCH CONTEXT LIFETIME

# KTP: the three match-boundary lines, from either log shape. Prototypes:
#   KTP_MATCH_START (matchid "x") (map "x") (half "x") (type "0") [(event_epoch "N")]
#   KTP_MATCH_END (matchid "x") (map "x") [(status "x") | (reason "x")]
#   KTP_HALF_END (matchid "x") (map "x") (half "1st") [(event_epoch "N")]
sub ktpDispatchMatchBoundary
{
	my ($kind, $p) = @_;
	my $v = sub { defined($p->{$_[0]}) ? $p->{$_[0]} : "" };

	if ($kind eq "KTP_MATCH_START") {
		&printEvent("KTP_DEBUG", "KTP_MATCH_START parsed: matchid='".$v->("matchid")."' map='".$v->("map")."' half='".$v->("half")."' type='".$v->("type")."'", 1);
		return (600, &doEvent_KTPMatchStart($p->{"matchid"}, $p->{"map"},
			$p->{"half"}, $p->{"type"}, $p->{"event_epoch"}));
	}
	if ($kind eq "KTP_MATCH_END") {
		&printEvent("KTP_DEBUG", "KTP_MATCH_END parsed: matchid='".$v->("matchid")."' map='".$v->("map")."'", 1);
		return (601, &doEvent_KTPMatchEnd($p->{"matchid"}, $p->{"map"},
			defined($p->{"status"}) ? $p->{"status"} : $p->{"reason"}));
	}
	&printEvent("KTP_DEBUG", "KTP_HALF_END parsed: matchid='".$v->("matchid")."' map='".$v->("map")."' half='".$v->("half")."'", 1);
	return (602, &doEvent_KTPHalfEnd($p->{"matchid"}, $p->{"map"},
		$p->{"half"}, $p->{"event_epoch"}));
}

sub doEvent_KTPMatchStart
{
	my ($matchid, $map, $half, $match_type, $event_epoch) = @_;

	# KTP DEBUG: Log function entry
	&printEvent("KTP_DEBUG", "doEvent_KTPMatchStart CALLED: matchid='$matchid' map='$map' half='$half' type='$match_type' server='$s_addr'", 1);

	return 0 if (!defined($matchid) || $matchid eq "");
	# Fail closed for retention: an absent/invalid type remains NULL, which the
	# purge allowlist never selects. MatchHandler enum values are 0..5.
	my $match_type_sql = "NULL";
	if (defined($match_type) && $match_type =~ /^\d+$/ && $match_type >= 0 && $match_type <= 5) {
		$match_type_sql = int($match_type);
	}

	# Store match context for this server (used by recordEvent to tag kills)
	$g_ktpMatchContext{$s_addr} = {
		match_id => $matchid,
		match_type => ($match_type_sql eq "NULL" ? undef : $match_type_sql),
		map => $map,
		half => $half || "1",
		round_live => 1,  # KTP: Default to live; toggled by KTP_ROUND_FREEZE/KTP_ROUND_LIVE
		players_tracked => {},  # Track which players we've already recorded
		last_seen_at => time()
	};
	$g_ktpContextRebuildDone{$s_addr} = 1;

	# KTP: Also restore the server's map tracking variable.
	# This ensures the map is correct even after a daemon restart where the
	# "Started map" log event was missed. All frag events use get_map() which
	# reads $g_servers{$s_addr}->{map}, so we must keep it in sync.
	my $restore_map = &ktpValidMapName($map);
	if ($restore_map ne "" && defined($g_servers{$s_addr})) {
		$g_servers{$s_addr}->{map} = $restore_map;
		&printEvent("KTP_DEBUG", "doEvent_KTPMatchStart: Restored server map to '$restore_map'", 1);
	}

	# Get server ID
	my $server_id = $g_servers{$s_addr}->{'id'};

	my $half_num = parseHalfNumber($half);

	# KTP: Store half_num in match context for per-half event tracking
	$g_ktpMatchContext{$s_addr}{half_num} = $half_num;

	# KTP DEBUG: Log parsed half number
	&printEvent("KTP_DEBUG", "doEvent_KTPMatchStart: half_num=$half_num server_id=$server_id", 1);

	my $start_sql = &ktpBoundaryTimeSql($event_epoch, "KTP_MATCH_START $matchid half $half_num");

	# If this is half 2 or later, close out the previous half's end_time
	if ($half_num > 1) {
		my $prev_half = $half_num - 1;
		&printEvent("KTP_DEBUG", "doEvent_KTPMatchStart: Closing previous half ($prev_half) for match $matchid", 1);
		&execNonQuery("
			UPDATE ktp_matches
			SET end_time = ".&ktpBoundaryEndSql($start_sql)."
			WHERE match_id = '".quoteSQL($matchid)."'
			AND server_id = $server_id
			AND half = $prev_half
			AND end_time IS NULL
		");
	}

	# The upsert below cannot reopen a closed interval, so a half that comes
	# round again needs that done first or it resolves no interval at all.
	&ktpReopenReplayedHalfInterval($matchid, $map, $half_num, $server_id, $start_sql);

	# Insert match record (no-op if already exists for this half — don't overwrite start_time)
	&execNonQuery("
		INSERT INTO ktp_matches (match_id, server_id, map_name, half, match_type, start_time)
		VALUES ('".quoteSQL($matchid)."', $server_id, '".quoteSQL($map)."', $half_num, $match_type_sql, $start_sql)
		ON DUPLICATE KEY UPDATE
			match_type = COALESCE(match_type, VALUES(match_type))
	");

	&printEvent("KTP", "Match started: $matchid on $map (half: $half)", 1);

	return 1;
}

#
# KTP: Track a player participating in the current match
# Called from doEvent_Frag for both killer and victim
#
sub ktpTrackMatchPlayer
{
	my ($player) = @_;

	# Skip if no active match context
	return 0 if (!defined($g_ktpMatchContext{$s_addr}) || $g_ktpMatchContext{$s_addr}{match_id} eq "");

	# Skip if player not valid
	return 0 if (!defined($player) || !defined($player->{playerid}));

	my $match_id = $g_ktpMatchContext{$s_addr}{match_id};
	my $player_id = $player->{playerid};
	my $steam_id = $player->{uniqueid} || "";
	my $player_name = $player->{name} || "";
	my $team = 0;

	# Map team name to number (1=Allies, 2=Axis for DoD)
	if (defined($player->{team})) {
		if ($player->{team} eq "Allies" || $player->{team} eq "allies") { $team = 1; }
		elsif ($player->{team} eq "Axis" || $player->{team} eq "axis") { $team = 2; }
	}

	# Skip if already tracked this player in this match (in-memory check for performance)
	my $track_key = "$player_id:$steam_id";
	return 1 if (defined($g_ktpMatchContext{$s_addr}{players_tracked}{$track_key}));
	$g_ktpMatchContext{$s_addr}{players_tracked}{$track_key} = 1;

	# Insert player into match_players (update team/name if already exists from earlier half)
	&execNonQuery("
		INSERT INTO ktp_match_players (match_id, player_id, steam_id, player_name, team, joined_at)
		VALUES ('".quoteSQL($match_id)."', $player_id, '".quoteSQL($steam_id)."', '".quoteSQL($player_name)."', $team, NOW())
		ON DUPLICATE KEY UPDATE team = VALUES(team), player_name = VALUES(player_name)
	");

	return 1;
}

# The refresh below matches nothing unless a half ended within its window, so
# an untracked frag outside that window skips two reads of hlstats_Events_Frags.
sub ktpBoundaryIsRecent
{
	my ($addr, $now) = @_;
	my $at = $g_ktpLastBoundaryAt{$addr};
	return (defined($at) && $now - $at <= $KTP_LATE_HEADSHOT_WINDOW) ? 1 : 0;
}

# The stored reason a match ended. A bare KTP_MATCH_END is a match that ran to
# its end; anything the handler names is kept, and NULL means no end was seen.
sub ktpMatchEndStatus
{
	my ($status) = @_;
	return "completed" if (!defined($status) || $status eq "");
	return $status if ($status =~ /^[A-Za-z0-9_.-]{1,32}$/);
	return "unrecognised";
}

# Adds the accumulated scores and drops what it wrote, because the accumulator
# restarts empty and a replacing write would erase earlier ones. Rows go only to
# ktp_match_players; counts stay NULL until KTP_MATCH_END aggregates them.
# Returns the statements written, or -1 when anything was kept back by a failure.
sub ktpPersistMatchScores
{
	my ($matchid, $only_half) = @_;
	return 0 if (!defined($matchid) || !defined($g_ktpScoreAccum{$matchid}));
	my $accum = $g_ktpScoreAccum{$matchid};
	my $q_matchid = quoteSQL($matchid);
	# Unlisted players stay in memory; an unreadable list keeps everyone.
	my $listed_result = &doQuery("
		SELECT player_id FROM ktp_match_players
		WHERE match_id = '$q_matchid'
	");
	return -1 if (!$listed_result);
	my %listed = ();
	while (my $row = $listed_result->fetchrow_hashref()) {
		$listed{$row->{player_id}} = 1 if (defined($row->{player_id}));
	}
	$listed_result->finish();

	my %by_half = ();
	foreach my $pid (keys %$accum) {
		next if ($pid !~ /^\d+$/ || !$listed{$pid});
		foreach my $h (keys %{$accum->{$pid}}) {
			next if ($h !~ /^\d+$/ || $h < 1);
			next if (defined($only_half) && $h != $only_half);
			my $sc = int($accum->{$pid}{$h} || 0);
			if ($sc == 0) {
				delete $accum->{$pid}{$h};
				next;
			}
			$by_half{$h}{$pid} = $sc;
		}
	}
	my $written = 0;
	my $failed = 0;
	foreach my $h (sort { $a <=> $b } keys %by_half) {
		my @pids = sort { $a <=> $b } keys %{$by_half{$h}};
		my $case = join(" ", map { "WHEN $_ THEN ".$by_half{$h}{$_} } @pids);
		my $rv = &execNonQuery("
			INSERT INTO ktp_match_stats
				(match_id, player_id, half, kills, deaths, headshots,
				 team_kills, suicides, damage, score)
			SELECT mp.match_id, mp.player_id, ".int($h).",
				NULL, NULL, NULL, NULL, NULL, NULL, CASE mp.player_id $case END
			FROM ktp_match_players mp
			WHERE mp.match_id = '$q_matchid'
			AND mp.player_id IN (".join(",", @pids).")
			ON DUPLICATE KEY UPDATE score = COALESCE(ktp_match_stats.score, 0) + VALUES(score)
		");
		if (!defined($rv)) {
			$failed = 1;
			next;
		}
		$written++;
		delete $accum->{$_}{$h} foreach (@pids);
	}
	foreach my $pid (keys %$accum) {
		delete $accum->{$pid} if (!%{$accum->{$pid}});
	}
	return $failed ? -1 : $written;
}

# A context buffered just before KTP_MATCH_END can arrive after the canonical
# event tables were aggregated. Refresh only that killer's recently-ended
# cache rows; ordinary live contexts never enter this path.
sub ktpRefreshLateHeadshots
{
	my ($server_id, $player_id) = @_;

	&execNonQuery("
		UPDATE ktp_match_stats ms
		JOIN (
			SELECT f.match_id, f.half, f.killerId, SUM(f.headshot) AS headshots
			FROM hlstats_Events_Frags f
			JOIN ktp_matches m ON m.match_id = f.match_id
				AND m.server_id = $server_id AND m.half = f.half
			WHERE f.serverId = $server_id AND f.killerId = $player_id
				AND f.match_id IS NOT NULL
				AND (TIMESTAMPDIFF(SECOND, m.created_at, m.start_time) <= $KTP_REPLAY_MOVED_START
					OR f.eventTime >= m.start_time)
				AND m.end_time >= DATE_SUB(NOW(), INTERVAL 30 SECOND)
			GROUP BY f.match_id, f.half, f.killerId
		) canonical ON canonical.match_id = ms.match_id
			AND canonical.half = ms.half AND canonical.killerId = ms.player_id
		SET ms.headshots = canonical.headshots
		WHERE ms.half > 0
	");

	&execNonQuery("
		UPDATE ktp_match_stats total
		JOIN (
			SELECT part.match_id, part.player_id, SUM(part.headshots) AS headshots
			FROM ktp_match_stats part
			JOIN ktp_matches m ON m.match_id = part.match_id
				AND m.server_id = $server_id AND m.half = part.half
			WHERE part.player_id = $player_id AND part.half > 0
				AND m.end_time >= DATE_SUB(NOW(), INTERVAL 30 SECOND)
			GROUP BY part.match_id, part.player_id
		) halves ON halves.match_id = total.match_id
			AND halves.player_id = total.player_id
		SET total.headshots = halves.headshots
		WHERE total.half = 0
	");
}

#
# KTP: Handle KTP_MATCH_END event
# Aggregates per-half and total stats from event tables into ktp_match_stats
#
# KTP_DAMAGE_EXPR_BEGIN
# The per-hit ledger is produced by stats_logging.amxx, which is not on every
# instance yet. A player with no ledger rows in a CAPTURED half genuinely dealt
# no damage; a half with no ledger rows at all was never captured, and writing 0
# there publishes an absence as a measurement.
sub ktpDamageExpr
{
	my ($ledger_has_rows) = @_;
	return $ledger_has_rows ? 'COALESCE(dmg.damage, 0)' : 'NULL';
}
# KTP_DAMAGE_EXPR_END

sub doEvent_KTPMatchEnd
{
	my ($matchid, $map, $end_status) = @_;

	return 0 if (!defined($matchid) || $matchid eq "");

	# Get server ID
	my $server_id = $g_servers{$s_addr}->{'id'};

	# KTP: Flush all pending event queues and accumulators before aggregation
	# With queue size 100, up to 100 kills could be in-memory when match ends
	ktpRetryPendingFragMarkers(time(), $s_addr, $matchid);
	flushEventTable("Frags");
	flushEventTable("Teamkills");
	flushEventTable("Suicides");
	flushEventTable("Statsme");
	flushAccumulators();

	# Get all halves recorded for this match
	# replay_start is set only for a half replayed on another map: its abandoned
	# attempt's rows keep the same match and half, dated before it.
	my @halves = ();
	my %replay_start = ();
	my $replay_start_sql = "IF(TIMESTAMPDIFF(SECOND, created_at, start_time) > $KTP_REPLAY_MOVED_START,
		       start_time, NULL) AS replay_start";
	my $q_matchid = quoteSQL($matchid);
	my $result = &doQuery("
		SELECT half, $replay_start_sql FROM ktp_matches
		WHERE match_id = '$q_matchid' AND server_id = $server_id
		ORDER BY half
	");
	if ($result) {
		while (my $row = $result->fetchrow_hashref()) {
			push @halves, $row->{half};
			$replay_start{$row->{half}} = $row->{replay_start};
		}
		$result->finish();
	} else {
		# Aggregating with no halves would write an all-zero total that reads as
		# a played match. Leave it unaggregated, where the periodic scan reports it.
		&printEvent("SQL_ERROR", "doEvent_KTPMatchEnd: half list for $matchid could not be "
			."read; aggregation skipped", 1);
		ktpPersistMatchScores($matchid);
		@halves = ();
	}
	# A match moved here between halves has its halves on another server. Half 0
	# would overwrite that match's total, so aggregate its real halves instead.
	if ($result && scalar(@halves) == 0) {
		my $any_server = &doQuery("
			SELECT DISTINCT half, $replay_start_sql FROM ktp_matches
			WHERE match_id = '$q_matchid'
			ORDER BY half
		");
		if ($any_server) {
			while (my $row = $any_server->fetchrow_hashref()) {
				push @halves, $row->{half};
				$replay_start{$row->{half}} = $row->{replay_start};
			}
			$any_server->finish();
			@halves = (0) if (scalar(@halves) == 0);
		} else {
			&printEvent("SQL_ERROR", "doEvent_KTPMatchEnd: half list for $matchid on other servers "
				."could not be read; aggregation skipped", 1);
			ktpPersistMatchScores($matchid);
		}
	}

	&printEvent("KTP_DEBUG", "doEvent_KTPMatchEnd: match=$matchid halves=[@halves]", 1);

	# Aggregate per-half stats from canonical event tables into ktp_match_stats.
	# Damage comes from the per-hit KTP ledger, not StatsMe: StatsMe is a
	# player/weapon accumulator flush whose match attribution depends on flush
	# timing, while ktp_damage_events is recorded at hit time with match + half.
	# damage_capped is the competitive damage definition (actual useful HP,
	# capped at 100 per hit), shared with composite_v2.
	my $aggregation_failed = 0;
	foreach my $half_num (@halves) {
		my ($since, $ledger_since) = ("", "");
		if (defined($replay_start{$half_num}) && $replay_start{$half_num} =~ /^[0-9: -]+$/) {
			$since = " AND eventTime >= '$replay_start{$half_num}'";
			$ledger_since = " AND event_time >= '$replay_start{$half_num}'";
		}
		my $ledger = &doQuery("
			SELECT 1 FROM ktp_damage_events
			WHERE match_id = '$q_matchid' AND half = $half_num$ledger_since
			LIMIT 1
		");
		my $ledger_has_rows = 0;
		if ($ledger) {
			$ledger_has_rows = 1 if ($ledger->fetchrow_array);
			$ledger->finish();
		}
		my $damage_expr = &ktpDamageExpr($ledger_has_rows);

		my $aggregated = &execNonQuery("
			INSERT INTO ktp_match_stats
				(match_id, player_id, half, kills, deaths, headshots,
				 team_kills, suicides, damage, score)
			SELECT
				'$q_matchid', p.playerId, $half_num,
				COALESCE(k.kills, 0), COALESCE(d.deaths, 0),
				COALESCE(k.headshots, 0), COALESCE(tk.team_kills, 0),
				COALESCE(s.suicides, 0), $damage_expr, 0
			FROM ktp_match_players mp
			JOIN hlstats_Players p ON mp.player_id = p.playerId
			LEFT JOIN (
				SELECT killerId, COUNT(*) as kills, SUM(headshot) as headshots
				FROM hlstats_Events_Frags
				WHERE match_id = '$q_matchid' AND half = $half_num$since
				GROUP BY killerId
			) k ON p.playerId = k.killerId
			LEFT JOIN (
				SELECT victimId, COUNT(*) as deaths
				FROM hlstats_Events_Frags
				WHERE match_id = '$q_matchid' AND half = $half_num$since
				GROUP BY victimId
			) d ON p.playerId = d.victimId
			LEFT JOIN (
				SELECT killerId, COUNT(*) as team_kills
				FROM hlstats_Events_Teamkills
				WHERE match_id = '$q_matchid' AND half = $half_num$since
				GROUP BY killerId
			) tk ON p.playerId = tk.killerId
			LEFT JOIN (
				SELECT playerId, COUNT(*) as suicides
				FROM hlstats_Events_Suicides
				WHERE match_id = '$q_matchid' AND half = $half_num$since
				GROUP BY playerId
			) s ON p.playerId = s.playerId
			LEFT JOIN (
				SELECT attacker_id AS playerId, SUM(damage_capped) as damage
				FROM ktp_damage_events
				WHERE match_id = '$q_matchid' AND half = $half_num$ledger_since
				GROUP BY attacker_id
			) dmg ON p.playerId = dmg.playerId
			WHERE mp.match_id = '$q_matchid'
			ON DUPLICATE KEY UPDATE
				kills = VALUES(kills), deaths = VALUES(deaths),
				headshots = VALUES(headshots), team_kills = VALUES(team_kills),
				suicides = VALUES(suicides), damage = VALUES(damage)
		");

		$aggregation_failed = 1 if (!defined($aggregated));
		ktpPersistMatchScores($matchid, $half_num);
	}

	# A total summed over a half that never aggregated would hide the failure
	# from the unaggregated scan, so leave the match without one.
	&printEvent("SQL_ERROR", "doEvent_KTPMatchEnd: a half of $matchid failed to aggregate; "
		."no total written", 1) if ($aggregation_failed);

	# Insert total row (half=0) by summing per-half rows
	if (!$aggregation_failed && scalar(@halves) && $halves[0] != 0) {
		&execNonQuery("
			INSERT INTO ktp_match_stats
				(match_id, player_id, half, kills, deaths, headshots,
				 team_kills, suicides, damage, score)
			SELECT match_id, player_id, 0,
				SUM(kills), SUM(deaths), SUM(headshots),
				SUM(team_kills), SUM(suicides), SUM(damage), SUM(score)
			FROM ktp_match_stats
			WHERE match_id = '$q_matchid' AND half > 0
			GROUP BY match_id, player_id
			ON DUPLICATE KEY UPDATE
				kills = VALUES(kills), deaths = VALUES(deaths),
				headshots = VALUES(headshots), team_kills = VALUES(team_kills),
				suicides = VALUES(suicides), damage = VALUES(damage),
				score = VALUES(score)
		");
	}

	# Clean up score accumulator for this match
	delete $g_ktpScoreAccum{$matchid};

	# Update match end time for most recent record with this match_id
	&execNonQuery("
		UPDATE ktp_matches
		SET end_time = NOW()
		WHERE match_id = '$q_matchid'
		AND server_id = $server_id
		AND end_time IS NULL
		ORDER BY start_time DESC
		LIMIT 1
	");

	# Its own statement, so a database without the column still closes the interval.
	# A half whose match was played out keeps that: a later reset under the same id
	# would otherwise mark it abandoned, and a start on another map could take its row.
	&execNonQuery("
		UPDATE ktp_matches
		SET end_status = '".quoteSQL(ktpMatchEndStatus($end_status))."'
		WHERE match_id = '$q_matchid'
		AND server_id = $server_id
		AND (end_status IS NULL OR end_status NOT IN ('completed', 'score_unverified'))
	");
	$g_ktpLastBoundaryAt{$s_addr} = time();

	# Clear match context for this server
	if (defined($g_ktpMatchContext{$s_addr})) {
		&printEvent("KTP_DEBUG", "doEvent_KTPMatchEnd: Clearing match context for $s_addr (was match_id='$g_ktpMatchContext{$s_addr}{match_id}')", 1);
		delete $g_ktpMatchContext{$s_addr};
	}

	&printEvent("KTP", "Match ended: $matchid on $map (".ktpMatchEndStatus($end_status)
		.", per-half stats aggregated)", 1);

	return 1;
}

#
# KTP: Handle KTP_HALF_END event
# Sets accurate end_time for the half at the moment gameplay ends (scoreboard appears)
# This fires BEFORE map change/warmup, preventing warmup kills from being attributed to the half
#
sub doEvent_KTPHalfEnd
{
	my ($matchid, $map, $half, $event_epoch) = @_;

	return 0 if (!defined($matchid) || $matchid eq "");

	# Get server ID
	my $server_id = $g_servers{$s_addr}->{'id'};

	my $half_num = parseHalfNumber($half);

	&printEvent("KTP_DEBUG", "doEvent_KTPHalfEnd: Setting end_time for half $half_num of match $matchid", 1);

	# Set end_time for this specific half
	# This captures the actual moment gameplay ended, before warmup starts
	my $end_sql = &ktpBoundaryEndSql(
		&ktpBoundaryTimeSql($event_epoch, "KTP_HALF_END $matchid half $half_num"));
	&execNonQuery("
		UPDATE ktp_matches
		SET end_time = $end_sql
		WHERE match_id = '".quoteSQL($matchid)."'
		AND server_id = $server_id
		AND half = $half_num
		AND end_time IS NULL
	");

	# Scores are otherwise held in memory until KTP_MATCH_END, and a restart
	# before then loses every finished half's.
	ktpPersistMatchScores($matchid, $half_num);
	$g_ktpLastBoundaryAt{$s_addr} = time();

	# Clear match context so inter-half kills aren't tagged with match_id
	if (defined($g_ktpMatchContext{$s_addr})) {
		&printEvent("KTP_DEBUG", "doEvent_KTPHalfEnd: Clearing match context for inter-half gap", 1);
		delete $g_ktpMatchContext{$s_addr};
	}

	&printEvent("KTP", "Half ended: $matchid half $half_num on $map (end_time set, context cleared)", 1);

	return 1;
}

sub INT_handler
{
	my ($signal) = @_;
	print "SIG".($signal // "INT")." received. Flushing data and shutting down...\n";
	flushAll(1);
	exit(0);
}

sub HUP_handler
{
	print "SIGHUP received. Flushing data and reloading configuration...\n";
	&reloadConfiguration;
}
