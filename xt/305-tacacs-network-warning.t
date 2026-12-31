#!/usr/bin/env perl

# The web app warns at startup when a TACACS+ server is on another host.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Util::Web 'tacacs_startup_warning';
use Dancer qw/:script !pass/;

config->{logger} = 'null';
my $unavailable;
{ no warnings 'redefine'; *App::Netdisco::Util::Web::tacacs_unavailable = sub { return $unavailable } }

# as Configuration.pm leaves the setting for one server, and for several
sub server { return [Host => $_[0], Key => 's3cret', Port => 'tacacs', Timeout => 15] }
sub warned { config->{tacacs} = shift; return tacacs_startup_warning() }

is warned({}), undef, 'tacacs_startup_warning__not_configured__is_undef';
is warned([]), undef, 'tacacs_startup_warning__no_servers__is_undef';
is warned(server($_)), undef, "tacacs_startup_warning__server_${_}__is_undef"
  for qw/localhost 127.0.0.1 127.1.2.3 ::1/;

like warned(server('192.0.2.5')), qr/does not protect its replies.*path to 192\.0\.2\.5,/,
  'tacacs_startup_warning__one_server__names_it';
like warned([server('192.0.2.5'), server('localhost'), server('aaa.example')]),
  qr/path to 192\.0\.2\.5, aaa\.example, such/,
  'tacacs_startup_warning__several_servers__names_those_on_the_network';
like warned(server('127.0.0.1.example')), qr/127\.0\.0\.1\.example/,
  'tacacs_startup_warning__name_that_starts_like_loopback__is_named';
unlike warned(server('192.0.2.5')), qr/s3cret/, 'tacacs_startup_warning__any__leaves_out_the_key';

$unavailable = 'it is not installed';
is warned(server('192.0.2.5')), 'TACACS+ is configured, but it is not installed',
  'tacacs_startup_warning__module_missing__says_that_first';

done_testing;
