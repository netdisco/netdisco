#!/usr/bin/env perl

# The object API trims a port name and each name of "include" in time
# proportional to its length, and reads each relation of "include" once
# however often it is named.
#
# These are the helpers alone: the routes need a login and a database.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use Try::Tiny;

{
  no warnings 'redefine';
  *App::Netdisco::Web::API::Objects::send_error = sub { die "refused $_[1]\n" };
}

sub port_param { return App::Netdisco::Web::API::Objects::_port_param(@_) }

# the names, or what the request was refused with
sub includes {
  my @asked = @_;
  return try { [ App::Netdisco::Web::API::Objects::_node_includes(@asked) ] } catch { $_ };
}

# One pass over this takes a few milliseconds, and a scan that starts again at
# each character of the run takes many times the limit.
my $run   = ' ' x 400_000;
my $limit = 2;

sub cpu_seconds {
  my $code = shift;
  my $started = (times)[0];
  $code->();
  return (times)[0] - $started;
}

subtest 'port_param__whitespace_at_the_ends__is_trimmed' => sub {
  is port_param(' Gi1/0/1 '), 'Gi1/0/1', 'plain';
  is port_param('%20Gi1%2F0%2F1%09'), 'Gi1/0/1', 'escaped';
  is port_param('Port  1'), 'Port  1', 'kept inside';
  is port_param(undef), '', 'no name';
};

subtest 'port_param__long_run_of_whitespace__is_trimmed_in_one_pass' => sub {
  my $got;
  my $spent = cpu_seconds(sub { $got = port_param("a${run}a") });
  ok $got eq "a${run}a", 'unchanged';
  cmp_ok $spent, '<', $limit, 'CPU seconds spent';
};

subtest 'node_includes__names_with_whitespace__are_trimmed' => sub {
  is_deeply includes(' ips , wireless'), [qw/ips wireless/], 'around the names';
  is_deeply includes('ips,,'), ['ips'], 'empty names';
  is_deeply includes(undef), [], 'no parameter';
  is includes('ips,oui'), "refused 400\n", 'a name that is not a relation';
};

subtest 'node_includes__long_run_of_whitespace__is_trimmed_in_one_pass' => sub {
  my $got;
  my $spent = cpu_seconds(sub { $got = includes("ips,a${run}a") });
  is $got, "refused 400\n", 'refused';
  cmp_ok $spent, '<', $limit, 'CPU seconds spent';
};

subtest 'node_includes__name_repeated__is_returned_once' => sub {
  is_deeply includes('ips,wireless, ips,ips,wireless'), [qw/ips wireless/],
    'in the order first named';
  is_deeply includes(join ',', ('netbios') x 10_000), ['netbios'], 'many times';
};

done_testing;
