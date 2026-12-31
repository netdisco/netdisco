#!/usr/bin/env perl

# A host name looked up for a web request is looked up with short resolver
# timeouts, and the job queue API stops looking names up after ten seconds.
#
# No name is resolved here: the resolver, and the lookup as each caller
# imported it, are replaced. The clock that the API reads is moved by hand.

use strict;
use warnings;

my $clock_offset;
BEGIN {
  $ENV{DANCER_ENVDIR} = '/dev/null';
  $clock_offset = 0;
  *CORE::GLOBAL::time = sub () { return CORE::time() + $clock_offset };
}

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use App::Netdisco::Web::Auth::Provider::DBIC;
use App::Netdisco::Util::DNS ();
use Dancer ':tests';
use Dancer::Test;

config->{logger} = 'null';

# after Dancer, which turns every warning on
no warnings qw/once redefine/;

my %SHORT = (retry => 2, retrans => 1, udp_timeout => 3, tcp_timeout => 3);

package FakeResolver;
our %set;
sub new { return bless {}, shift }
sub search { return undef }
sub AUTOLOAD {
  my ($self, $value) = @_;
  my $option = our $AUTOLOAD =~ s/.*:://r;
  $set{$option} = $value unless $option eq 'DESTROY';
}

package FakeUser;
sub new { return bless {}, shift }
sub username { return 'someone' }
sub port_control { return 1 }
sub admin { return 1 }
sub portctl_roles { return [] }

# every search finds nothing
package FakeRows;
sub new { return bless {}, shift }
sub resultset { return $_[0] }
sub has_rows { return 0 }
sub AUTOLOAD { return $_[0] }

package main;

my (@looked_up, $lookup_takes, @queued, %params);
my $lookup = sub { push @looked_up, [@_]; $clock_offset += $lookup_takes; return '192.0.2.7' };

*Net::DNS::Resolver::new = sub { return FakeResolver->new };
*App::Netdisco::Web::Auth::Provider::DBIC::validate_api_token = sub { return FakeUser->new };
*App::Netdisco::Web::Auth::Provider::DBIC::get_user_details = sub { return FakeUser->new };
*Dancer::Plugin::Auth::Extensible::logged_in_user = sub { return FakeUser->new };
*Dancer::Plugin::Auth::Extensible::user_roles =
  sub { my @roles = qw/api api_admin/; return wantarray ? @roles : [@roles] };
*App::Netdisco::Web::API::Queue::jq_insert = sub { push @queued, @{ $_[0] }; return 1 };
*App::Netdisco::Web::API::Queue::ipv4_from_hostname = $lookup;
*App::Netdisco::Web::Plugin::Search::Node::ipv4_from_hostname = $lookup;
*App::Netdisco::Web::Plugin::Search::Node::schema = sub { return FakeRows->new };
*App::Netdisco::Web::Plugin::Search::Node::param = sub { return $params{ $_[0] } };
*App::Netdisco::Web::Plugin::Search::Node::template = sub { die "no rows to show\n" };

# the cookie jar is not reset between requests by Dancer::Test
sub queue_jobs {
  my ($takes, @devices) = @_;
  (@looked_up, @queued) = ();
  ($clock_offset, $lookup_takes) = (0, $takes);
  Dancer::Cookies->init;
  return dancer_response(POST => '/api/v1/queue/jobs', {
    headers => [ 'Authorization' => 'token',
                 'Accept' => 'application/json',
                 'Content-Type' => 'application/json' ],
    body    => to_json([ map {{ action => 'discover', device => $_ }} @devices ]),
  });
}

subtest 'ipv4_from_hostname__with_options__sets_them_on_the_resolver' => sub {
  %FakeResolver::set = ();
  App::Netdisco::Util::DNS::ipv4_from_hostname('sw1.example.net', {%SHORT});
  is_deeply \%FakeResolver::set, \%SHORT, 'each of them';

  %FakeResolver::set = ();
  App::Netdisco::Util::DNS::ipv4_from_hostname('sw1.example.net');
  is_deeply \%FakeResolver::set, {}, 'and none without';
};

subtest 'queue_jobs__device_by_name__is_looked_up_with_short_timeouts' => sub {
  my $res = queue_jobs(0, 'sw1.example.net', '192.0.2.1');
  is $res->status, 200, 'accepted';
  is_deeply \@looked_up, [ ['sw1.example.net', \%SHORT] ], 'the name alone, with the options';
  is_deeply [ map { $_->{device} } @queued ], ['192.0.2.7', '192.0.2.1'], 'queued by address';
};

subtest 'queue_jobs__lookups_within_ten_seconds__are_all_made' => sub {
  my $res = queue_jobs(3, map {"sw$_.example.net"} 1 .. 3);
  is $res->status, 200, 'accepted';
  is scalar @looked_up, 3, 'each name';
  is scalar @queued, 3, 'each job';
};

subtest 'queue_jobs__lookups_past_ten_seconds__are_refused' => sub {
  my $res = queue_jobs(6, map {"sw$_.example.net"} 1 .. 4);
  is $res->status, 400, 'bad request';
  like $res->content, qr/took too long, send addresses instead/, 'saying what to send';
  is scalar @looked_up, 2, 'no lookup after the limit';
  is scalar @queued, 0, 'nothing queued';
};

subtest 'search_node__name_with_no_rows__is_looked_up_with_short_timeouts' => sub {
  @looked_up = ();
  %params = (q => 'host1');
  is App::Netdisco::Web::Plugin::Search::Node::_search_node(), undef, 'no rows';
  is_deeply \@looked_up, [ ['host1', \%SHORT] ], 'once, with the options';
};

done_testing;
