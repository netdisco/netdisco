#!/usr/bin/env perl

# The route for the Swagger UI files answers a missing file with an empty 404.

use strict;
use warnings;

BEGIN {
  require Cwd;
  $ENV{DANCER_ENVDIR} = '/dev/null';
  $ENV{DANCER_PUBLIC} ||= Cwd::getcwd() . '/share/public';

  # or it would use whatever database this host has
  require DBI;
  no warnings qw/once redefine/;
  *DBI::connect = sub { die "no database in this test\n" };
}

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Web;
use HTTP::Request ();
use HTTP::Message::PSGI ();
use Plack::Util ();
use Dancer qw/:script !pass/;

my $app = Plack::Util::load_psgi('bin/netdisco-web-fg');
config->{logger} = 'null';
config->{show_errors} = 1;
config->{device_auth} = [{ tag => 'x', community => 's3cret' }];

sub get_page {
  my $env = HTTP::Request->new(GET => "http://netdisco.example$_[0]")->to_psgi;
  $env->{REMOTE_ADDR} = '192.0.2.1';
  my $response = $app->($env);
  my $body = $response->[2];
  $body = join '', (ref [] eq ref $body ? @$body : do { local $/; readline $body });
  return ($response->[0], $body);
}

foreach my $path (qw{no-such-file no/such/file.js ../config.yml %2e%2e/%2e%2e/config.yml
                     ../../lib swagger-ui.css/x css/..}, '.') {
  my ($status, $body) = get_page("/swagger-ui/$path");
  is $status, 404, "swagger_ui__${path}__is_not_found";
  is $body, '', "swagger_ui__${path}__has_an_empty_body";
}

my ($status, $body) = get_page('/swagger-ui/swagger-ui.css');
is $status, 200, 'swagger_ui__shipped_file__is_sent';
cmp_ok length $body, '>', 1000, 'swagger_ui__shipped_file__has_its_content';

done_testing;
