#!/usr/bin/env perl

# router.db has one device on each line, with its fields split by a
# delimiter. The makerancidconf job and the older netdisco-rancid-export
# script write a device there only under a host name or an address, and log
# the devices they leave out. The database is faked; both write real files.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };
use File::Temp 'tempdir';
use File::Slurper qw/read_text write_text/;

use App::Netdisco;
use Dancer qw/:script !pass/;
use Dancer::Plugin::DBIC ();
use App::Netdisco::Util::DNS 'is_host_text';
use App::Netdisco::Worker::Plugin::MakeRancidConf;

config->{logger} = 'null';

{
  package FakeDevice;
  use overload '""' => sub { $_[0]{ip} }, fallback => 1;
  sub ip { return $_[0]{ip} }
  sub dns { return $_[0]{dns} }
  sub name { return $_[0]{name} }
  sub vendor { return $_[0]{vendor} || 'cisco' }
  sub model { return 'c9300' }
  sub get_column { return 0 }

  package FakeDevices;
  sub search { return bless { rows => [ main::devices() ] }, 'FakeDevices' }
  sub next { return shift @{ $_[0]{rows} } }
  sub all { return @{ $_[0]{rows} } }

  package FakeSchema;
  sub resultset { return bless {}, 'FakeDevices' }

  package FakeJob;
  sub new { return bless {}, shift }
  sub is_cancelled { return 0 }
  sub is_offline { return 0 }
  sub only_namespace { return }
  sub device { return }
}

sub devices {
  return map { bless {%$_}, 'FakeDevice' } (
    { ip => '192.0.2.1', dns => 'core1.example.com', name => 'core1' },
    { ip => '192.0.2.2', dns => undef, name => 'access_2-b' },
    { ip => '192.0.2.3', dns => undef, name => "sw3\nsw9" },
    { ip => '192.0.2.4', dns => undef, name => 'sw4;b' },
    { ip => '192.0.2.5', dns => undef, name => 'closet switch' },
    { ip => '192.0.2.6', dns => "sw6.example.com\n", name => 'sw6' },
    { ip => '192.0.2.7', dns => undef, name => 'Lobby AP 3', vendor => 'ubiquiti' },
  );
}

subtest 'is_host_text__names_and_addresses__accepts_only_those' => sub {
  ok is_host_text($_), "accepts $_"
    for 'core1', 'core1.example.com', 'access_2-b', 'A', '192.0.2.1', '2001:db8::1', '::1';
  ok !is_host_text($_), 'refuses ' . to_json($_, { allow_nonref => 1 })
    for undef, '', "sw3\n", "sw3\nsw4", 'sw4;b', 'closet switch', '-sw', 'sw.', "sw\t", 'sw#1', 'a:b:c', '2001:db8::/32';
};

# returns the job status, the lines of router.db and what was logged
sub makerancidconf {
  my ($conf, $cvsroot) = (tempdir(CLEANUP => 1), tempdir(CLEANUP => 1));
  write_text("$conf/rancid.types.base", "cisco;login;clogin\n");
  local config->{rancid} = { rancid_conf => $conf, rancid_cvsroot => $cvsroot,
    by_ip => ['192.0.2.1'], by_hostname => ['192.0.2.6'] };
  local config->{domain_suffix} = '.example.com';

  my @logged;
  no warnings 'redefine';
  local *App::Netdisco::Worker::Plugin::MakeRancidConf::schema = sub { return bless {}, 'FakeSchema' };
  local *App::Netdisco::Worker::Plugin::MakeRancidConf::debug = sub { push @logged, @_ };
  local *App::Netdisco::Worker::Plugin::MakeRancidConf::warning = sub { push @logged, @_ };

  my $worker = vars->{workers}->{makerancidconf}->{main}->{_base_}->{0}->[0];
  my $status = $worker->(FakeJob->new);
  my @lines = grep { not m/^#/ } split m/\n/, read_text("$cvsroot/default/router.db");
  return ($status, \@lines, \@logged);
}

subtest 'makerancidconf__name_is_not_a_host_name__leaves_the_device_out' => sub {
  my ($status, $lines, $logged) = makerancidconf();
  is $status->status, 'done', 'the job is done';
  is_deeply $lines, ['192.0.2.1;cisco;up', 'access_2-b;cisco;up'],
    'router.db has a line for each device with a host name or address, and no other';
  my @left_out = grep { m/its name is not a host name or address/ } @$logged;
  is scalar @left_out, 4, 'each device left out is logged';
  like $left_out[0], qr/192\.0\.2\.3: its name is not a host name or address/,
    'by its address';
};

subtest 'makerancidconf__vendor_is_not_exported_and_name_is_not_a_host_name__logs_the_vendor_only' => sub {
  my ($status, $lines, $logged) = makerancidconf();
  my @about_device = grep { m/192\.0\.2\.7/ } @$logged;
  is scalar @about_device, 1, 'one line for the device';
  like $about_device[0], qr/ubiquiti doesn't exist in rancid's vendor list/, 'about its vendor';
  unlike $about_device[0], qr/host name/, 'and not about its name';
};

subtest 'rancid_export_script__name_is_not_a_host_name__leaves_the_device_out' => sub {
  my $home = tempdir(CLEANUP => 1);
  mkdir "$home/other";
  local config->{use_legacy_rancidexport} = 1;
  local config->{rancid} = { rancid_home => $home, delimiter => ';', groups => {} };
  local config->{domain_suffix} = '.example.com';
  # the script looks for its own libraries without this
  local $ENV{PERL_LOCAL_LIB_ROOT} = ($ENV{PERL_LOCAL_LIB_ROOT} || 'set');

  my @warnings;
  no warnings 'redefine';
  local *Dancer::Plugin::DBIC::schema = sub { return bless {}, 'FakeSchema' };
  local $SIG{__WARN__} = sub { push @warnings, @_ };

  {
    package RancidExportScript;
    do './bin/netdisco-rancid-export';
    die $@ if $@;
  }

  my @lines = split m/\n/, read_text("$home/other/router.db");
  is_deeply \@lines, ['core1.example.com;cisco;up', 'access_2-b;cisco;up'],
    'router.db has a line for each device with a host name or address, and no other';
  is scalar(grep { m/its name is not a host name or address/ } @warnings), 5,
    'each device left out is logged';
};

done_testing;
