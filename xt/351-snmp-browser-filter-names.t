#!/usr/bin/env perl

# The SNMP browser applies a filter named in the request only when it is one
# the Filter list offers, which is the subnames in snmp_filter. Any other name
# is treated as though none was given. The rows are served from memory, so no
# database is needed.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; $ENV{HARNESS_ACTIVE} = 1 }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Web;
use Dancer ':tests';
use MIME::Base64 ();
use JSON::PP ();

config->{logger} = 'null';

my @LISTED = ('SNMP::Info::munge_mac', 'SNMP::Info::munge_null');
my ($stored_value, $stored_filter);

package MemoryRows;
sub new { return bless {}, $_[0] }
sub search { return $_[0] }
sub get_column { return $_[0] }
sub all { return @LISTED }
sub value { return JSON::PP->new->encode([ MIME::Base64::encode_base64($stored_value, '') ]) }
sub get_columns { return (oid => '.1.3.6.1.2.1.2.2.1.6', leaf => 'ifPhysAddress') }
sub subname { return $stored_filter }
sub snmp_filter { return ($stored_filter ? $_[0] : undef) }
sub find { return $_[0] }

package MemorySchema;
sub resultset { return MemoryRows->new }

package main;

{
  no warnings 'redefine';
  *App::Netdisco::Web::Plugin::Device::SNMP::schema = sub { return bless {}, 'MemorySchema' };
}

sub node {
  my ($value, $filter, $munge) = @_;
  ($stored_value, $stored_filter) = ($value, $filter);
  my $stash = App::Netdisco::Web::Plugin::Device::SNMP::_snmp_node_stash(
    '192.0.2.1', '.1.3.6.1.2.1.2.2.1.6', $munge);
  chomp(my $shown = $stash->{node}->{value});
  return ($shown, $stash->{munge});
}

my $MAC = pack('H*', '001122334455');
my ($plain) = node($MAC, undef, undef);

subtest 'snmp_node__filter_in_the_list__applied' => sub {
  my ($shown, $munge) = node($MAC, undef, 'SNMP::Info::munge_mac');
  is $shown, '"00:11:22:33:44:55"', 'the value is filtered';
  is $munge, 'SNMP::Info::munge_mac', 'and the filter is shown as chosen';
};

subtest 'snmp_node__no_filter_asked_for__stored_filter_applied' => sub {
  my ($shown, $munge) = node($MAC, 'SNMP::Info::munge_mac', undef);
  is $shown, '"00:11:22:33:44:55"', 'the value is filtered';
  is $munge, 'SNMP::Info::munge_mac', 'and the filter is shown as chosen';
};

subtest 'snmp_node__name_not_in_the_list__value_shown_unfiltered' => sub {
  my ($shown, $munge) = node($MAC, undef, 'SNMP::Info::CiscoStpExtensions::oct2str');
  is $shown, $plain, 'the value is as though no filter was asked for';
  is $munge, undef, 'and no filter is shown as chosen';
};

subtest 'snmp_node__name_that_only_begins_a_listed_one__value_shown_unfiltered' => sub {
  my ($shown, $munge) = eval { node($MAC, undef, 'SNMP::Info::munge_ma') };
  is $@, '', 'no filter of that name is called';
  is $shown, $plain, 'the value is as though no filter was asked for';
  is $munge, undef, 'and no filter is shown as chosen';
};

subtest 'snmp_node__name_not_in_the_list__stored_filter_applied' => sub {
  my ($shown, $munge) = node($MAC, 'SNMP::Info::munge_mac', 'SNMP::Info::CiscoStpExtensions::oct2str');
  is $shown, '"00:11:22:33:44:55"', 'the stored filter is applied';
  is $munge, 'SNMP::Info::munge_mac', 'and shown as chosen';
};

done_testing;
