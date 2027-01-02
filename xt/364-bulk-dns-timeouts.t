#!/usr/bin/env perl

# The timeouts of the bulk reverse lookups were replaced by the options in
# resolv.conf, because the system settings were loaded after them. The Docker
# compose file sets one try of one second, so a slow or lost reply left the
# DNS name empty (#1880). dns.timeouts sets them.
#
# No name server is asked. AnyEvent's own resolver runs, with its system
# settings and its sending replaced.

use strict;
use warnings;

use File::Temp ();
use File::Spec::Functions 'catfile';

my $envdir;
sub write_environment {
  open my $env, '>', catfile("$envdir", 'testing.yml') or die "cannot write the test environment file: $!";
  print $env @_;
  close $env;
}

BEGIN {
  $envdir = File::Temp->newdir(CLEANUP => 1);
  write_environment("dns:\n  timeouts: [1, 3]\n");
  $ENV{DANCER_ENVDIR} = "$envdir";
  $ENV{DANCER_ENVIRONMENT} = 'testing';
}

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Util::FastResolver 'hostnames_resolve_async';
use App::Netdisco::Util::Configuration 'dns_timeouts';
use AnyEvent;
use AnyEvent::DNS;
use AnyEvent::Socket ();
use Dancer qw/:script !pass/;

config->{logger} = 'null';
my $loaded = setting('dns')->{timeouts};
config->{dns} = { no => [], ETCHOSTS => {} };
delete $ENV{PERL_ANYEVENT_RESOLV_CONF};

my $RESOLV_CONF = "nameserver 192.0.2.53\noptions timeout:1 attempts:1\n";

sub load_at_once { $_[0]->parse_resolv_conf($RESOLV_CONF) }

# as AnyEvent does when IO::AIO is installed
sub load_from_the_loop {
  my $resolver = shift;
  $resolver->_config_begin;
  my $timer; $timer = AE::timer 0.01, 0, sub {
    undef $timer;
    $resolver->parse_resolv_conf($RESOLV_CONF);
    $resolver->_config_done;
  };
}

# the [server, timeout] tries each lookup would make
sub tries_for {
  my ($os_config, @args) = @_;
  my @tries;
  no warnings 'redefine';
  local $AnyEvent::DNS::RESOLVER;
  local *AnyEvent::DNS::os_config = $os_config;
  local *AnyEvent::DNS::_exec = sub {
    my ($self, $req) = @_;
    push @tries, [ map {[ AnyEvent::Socket::format_address($_->[0]), $_->[1] ]} @{ $self->{retry} } ];
    $self->_free_id($req->[2], 0);
    $req->[1]->();
  };
  hostnames_resolve_async([ map {{ ip => "192.0.2.$_" }} 1, 2 ], @args);
  return \@tries;
}

my @default = map {[ '192.0.2.53', $_ ]} 2, 5, 5;

subtest 'hostnamesResolveAsync__resolv_conf_sets_timeouts__uses_its_own' => sub {
  is_deeply tries_for(\&load_at_once), [ (\@default) x 2 ], 'three tries of the system name server';
};

subtest 'hostnamesResolveAsync__settings_load_later__uses_its_own' => sub {
  is_deeply tries_for(\&load_from_the_loop), [ (\@default) x 2 ], 'three tries of the system name server';
};

subtest 'hostnamesResolveAsync__caller_gives_timeouts__uses_them' => sub {
  is_deeply tries_for(\&load_at_once, [2]), [ ([[ '192.0.2.53', 2 ]]) x 2 ], 'one try of two seconds';
};

subtest 'hostnamesResolveAsync__timeouts_configured__uses_them' => sub {
  is_deeply $loaded, [1, 3], 'deployment.yml replaces the shipped list';
  local config->{dns}->{timeouts} = $loaded;
  is_deeply tries_for(\&load_at_once), [ ([ map {[ '192.0.2.53', $_ ]} 1, 3 ]) x 2 ], 'the configured tries';
  is_deeply tries_for(\&load_at_once, [2]), [ ([[ '192.0.2.53', 2 ]]) x 2 ], 'timeouts from the caller still win';
};

subtest 'hostnamesResolveAsync__configured_timeouts_not_usable__uses_the_default' => sub {
  local config->{dns}->{timeouts} = ['soon'];
  is_deeply tries_for(\&load_at_once), [ (\@default) x 2 ], 'the default tries';
};

subtest 'dnsTimeouts__each_form__is_a_list_or_undef' => sub {
  is_deeply dns_timeouts(5), [5], 'one number';
  is_deeply dns_timeouts([0.5, 2]), [0.5, 2], 'a list';
  is dns_timeouts($_->[1]), undef, $_->[0]
    for ['unset', undef], ['empty list', []], ['zero', [0]], ['negative', [-1]],
        ['text', ['2s']], ['empty text', ''], ['nested', [[2]]], ['map', { a => 1 }];
};

subtest 'configuration__timeouts_not_usable__warns' => sub {
  my $program = 'use Test::File::ShareDir::Dist { "App-Netdisco" => "share/" };'
    .' use App::Netdisco; print "loaded\n"';
  my $messages_for = sub {
    write_environment("logger: console\nlog: warning\ndns:\n  timeouts: $_[0]\n");
    my $command = join ' ', map {quotemeta} $^X, (map {"-I$_"} grep { !ref } @INC), '-e', $program;
    open my $child, '-|', "$command 2>&1" or die "cannot run perl: $!";
    return join '', <$child>;
  };

  my $bad = $messages_for->('[]');
  like $bad, qr/^loaded$/m, 'an empty list does not stop the program';
  like $bad, qr/"timeouts" in "dns" must be a list of seconds/, 'it warns';

  my $good = $messages_for->('[2, 5]');
  like $good, qr/^loaded$/m, 'a good list loads';
  unlike $good, qr/"timeouts" in "dns"/, 'without a warning';
};

done_testing;
