#!/usr/bin/env perl

# The bulk reverse lookups time out by the event loop's clock, which is only
# as fresh as the loop's last run. A job that worked for a while first, as
# discover and arpnip do, started them on a clock that was already past a
# short timeout (Docker sets one try of one second), and the first lookups,
# up to dns.max_outstanding of them, came back empty at once. Likely #1880.
#
# No name server is asked. A resolver object stands in for the real one: it
# answers at once, and gives up after one second by the loop's clock.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Util::FastResolver 'hostnames_resolve_async';
use AnyEvent;
use AnyEvent::DNS;
use Dancer qw/:script !pass/;

config->{logger} = 'null';
config->{dns} = { no => [], ETCHOSTS => {} };

{
  package OneSecondResolver;
  sub new { return bless {}, shift }
  sub timeout { }
  sub wait_for_slot { $_[1]->($_[0]) }
  sub resolve {
    my $callback = pop;
    pipe my $reader, my $writer or die "pipe: $!";
    syswrite $writer, 'x';
    my ($reply, $expiry);
    my $finish = sub { undef $reply; undef $expiry; close $_ for $reader, $writer; $callback->(@_) };
    $reply  = AE::io $reader, 0, sub { $finish->(['', 'ptr', 'in', 60, 'host.example.com']) };
    $expiry = AE::timer 1, 0, sub { $finish->() };
  }
}

sub names_for {
  local $AnyEvent::DNS::RESOLVER = OneSecondResolver->new;
  return [ map { $_->{dns} } @{ hostnames_resolve_async([ map {{ ip => "192.0.2.$_" }} 1, 2 ]) } ];
}

subtest 'hostnamesResolveAsync__caller_worked_before__finds_the_names' => sub {
  AnyEvent->now_update;
  select undef, undef, undef, 1.2;   # the job's own work, with the loop idle
  is_deeply names_for(), [ ('host.example.com') x 2 ], 'both names';
};

subtest 'hostnamesResolveAsync__slow_address_checks__finds_the_names' => sub {
  no warnings 'redefine';
  local *App::Netdisco::Util::FastResolver::acl_matches
    = sub { select undef, undef, undef, 1.2; return 0 };
  # the first lookup must not wait out the check of the second address
  is_deeply names_for(), [ ('host.example.com') x 2 ], 'both names';
};

subtest 'hostnamesResolveAsync__no_addresses__returns_the_empty_list' => sub {
  is_deeply hostnames_resolve_async([]), [], 'nothing to look up';
};

done_testing;
