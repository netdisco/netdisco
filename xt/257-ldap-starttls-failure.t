#!/usr/bin/env perl

# With tls_opts set, a bind must happen only on a session that StartTLS
# secured. When StartTLS fails, that server is skipped: no bind, and the
# next server is tried. Both the login bind and the proxy search bind. An
# ldaps:// session is TLS already, so StartTLS is not attempted on it.
#
# Net::LDAP is replaced by a fake that records each call, so the order of
# start_tls and bind is proven by the log rather than by a directory server.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use Dancer qw/setting set/;
use Dancer::Logger::Capture;
use App::Netdisco::Web::Auth::Provider::DBIC;

{ package Test::FakeMsg;
  sub new { my ($c, %a) = @_; return bless { code => 0, entries => [], %a }, $c }
  sub code { $_[0]->{code} }
  sub error { 'fake failure' }
  sub entries { @{ $_[0]->{entries} } }
}
{ package Test::FakeLDAP;
  our (@calls, %tls_code, %tls_croak, %disconnected, %tls_args);
  sub new { my ($c, $server) = @_; return bless { server => $server }, $c }
  sub socket {
      my $self = shift;
      return bless {}, ($self->{server} =~ m{^ldaps://} ? 'IO::Socket::SSL' : 'IO::Socket::IP');
  }
  sub start_tls {
      my ($self, %args) = @_;
      push @calls, "start_tls $self->{server}";
      $tls_args{ $self->{server} } = \%args;
      die "$tls_croak{ $self->{server} } at Net/LDAP.pm line 1200.\n"
        if $tls_croak{ $self->{server} };
      return Test::FakeMsg->new(code => $tls_code{ $self->{server} } || 0);
  }
  sub bind {
      my ($self, $dn) = @_;
      push @calls, "bind $self->{server} " . ($dn // 'anonymous');
      return Test::FakeMsg->new;
  }
  sub search {
      my $self = shift;
      push @calls, "search $self->{server}";
      return Test::FakeMsg->new(entries => ['uid=found,ou=people']);
  }
  sub unbind { }
  sub disconnect { $disconnected{ $_[0]->{server} }++ }
}

{ no warnings 'redefine';
  *Net::LDAP::new = sub { shift; return Test::FakeLDAP->new(@_) };
}

my $provider = bless {}, 'App::Netdisco::Web::Auth::Provider::DBIC';
set logger => 'capture';
set log => 'error';
my $trap = Dancer::Logger::Capture->trap;

sub ldap_login {
    my (%conf) = @_;
    @Test::FakeLDAP::calls = ();
    %Test::FakeLDAP::tls_code = %{ delete $conf{tls_fails} || {} };
    %Test::FakeLDAP::tls_croak = %{ delete $conf{tls_croaks} || {} };
    %Test::FakeLDAP::disconnected = ();
    %Test::FakeLDAP::tls_args = ();
    $trap->read;
    setting('ldap' => {
      servers     => ['ldap1', 'ldap2'],
      user_string => 'uid=%USER%',
      base        => 'ou=people',
      tls_opts    => { verify => 'require' },
      %conf,
    });
    return $provider->match_with_ldap('secret', 'alice');
}

subtest 'matchWithLdap__start_tls_fails_on_every_server__binds_nowhere_and_fails' => sub {
  my $ok = ldap_login(tls_fails => { ldap1 => 1, ldap2 => 1 });
  ok !$ok, 'the login fails';
  is_deeply \@Test::FakeLDAP::calls, ['start_tls ldap1', 'start_tls ldap2'],
    'no bind is attempted on either server';
};

subtest 'matchWithLdap__start_tls_fails_on_the_first_server__binds_on_the_next' => sub {
  my $ok = ldap_login(tls_fails => { ldap1 => 1 });
  ok $ok, 'the login succeeds';
  is_deeply \@Test::FakeLDAP::calls,
    ['start_tls ldap1', 'start_tls ldap2', 'bind ldap2 uid=alice,ou=people'],
    'the bind happens only on the server whose StartTLS succeeded';
};

subtest 'matchWithLdap__start_tls_succeeds__binds_after_it' => sub {
  my $ok = ldap_login();
  ok $ok, 'the login succeeds';
  is_deeply \@Test::FakeLDAP::calls,
    ['start_tls ldap1', 'bind ldap1 uid=alice,ou=people'], 'StartTLS, then bind';
};

subtest 'matchWithLdap__no_tls_opts__binds_without_start_tls' => sub {
  my $ok = ldap_login(tls_opts => undef);
  ok $ok, 'the login succeeds';
  is_deeply \@Test::FakeLDAP::calls, ['bind ldap1 uid=alice,ou=people'],
    'a site without tls_opts is unchanged';
};

subtest 'matchWithLdap__an_ldaps_server_with_tls_opts__binds_without_start_tls' => sub {
  my $ok = ldap_login(servers => ['ldaps://ldap1']);
  ok $ok, 'the login succeeds, as it did before StartTLS failures were checked';
  is_deeply \@Test::FakeLDAP::calls, ['bind ldaps://ldap1 uid=alice,ou=people'],
    'a session that is already TLS is not asked to start TLS again';
};

subtest 'ldapSearch__start_tls_fails_on_every_server__never_binds_the_proxy_user' => sub {
  my $ok = ldap_login(tls_fails => { ldap1 => 1, ldap2 => 1 },
    proxy_user => 'cn=proxy', proxy_pass => 'proxysecret');
  ok !$ok, 'the login fails';
  ok !(grep { m/^bind / } @Test::FakeLDAP::calls),
    'neither the proxy user nor the user is bound'
    or diag explain \@Test::FakeLDAP::calls;
};

subtest 'ldapSearch__start_tls_fails_on_the_first_server__searches_on_the_next' => sub {
  my $ok = ldap_login(tls_fails => { ldap1 => 1 },
    proxy_user => 'cn=proxy', proxy_pass => 'proxysecret');
  ok $ok, 'the login succeeds';
  is_deeply [grep { m/^(bind|search) / } @Test::FakeLDAP::calls],
    ['bind ldap2 cn=proxy', 'search ldap2', 'bind ldap2 uid=found,ou=people'],
    'the proxy bind, the search and the user bind all use the secured server';
};

# Net::LDAP croaks inside start_tls on some tls_opts mistakes, such as
# clientcert without clientkey. That must skip the server, not fail the
# request, and the log must point at tls_opts.
subtest 'matchWithLdap__start_tls_croaks_on_bad_tls_opts__skips_the_server_and_names_tls_opts' => sub {
  my $ok = ldap_login(tls_croaks =>
    { ldap1 => 'Setting client public key but not client private key' });
  ok $ok, 'the login succeeds on the next server';
  is_deeply \@Test::FakeLDAP::calls,
    ['start_tls ldap1', 'start_tls ldap2', 'bind ldap2 uid=alice,ou=people'],
    'no bind on the server whose StartTLS croaked';
  ok $Test::FakeLDAP::disconnected{ldap1}, 'the croaked session is closed';
  my @errors = map { $_->{message} } grep { $_->{level} eq 'error' } @{ $trap->read };
  is scalar @errors, 1, 'one error is logged' or diag explain \@errors;
  like $errors[0], qr/ldap1.*Setting client public key but not client private key/,
    'the log names the server and the Net::LDAP reason';
  like $errors[0], qr/tls_opts/, 'the log points at the tls_opts setting';
  unlike $errors[0], qr/ line \d+/, 'the log drops the Perl file and line';
};

subtest 'ldapSearch__start_tls_croaks_on_every_server__never_binds_and_fails' => sub {
  my $ok = ldap_login(proxy_user => 'cn=proxy', proxy_pass => 'proxysecret',
    tls_croaks => { ldap1 => 'Cannot check CRL without having CA certificates',
                    ldap2 => 'Cannot check CRL without having CA certificates' });
  ok !$ok, 'the login fails';
  ok !(grep { m/^bind / } @Test::FakeLDAP::calls), 'nothing is bound'
    or diag explain \@Test::FakeLDAP::calls;
};

subtest 'matchWithLdap__start_tls_fails__logs_the_server_and_reason' => sub {
  ldap_login(tls_fails => { ldap1 => 1 });
  my @errors = map { $_->{message} } grep { $_->{level} eq 'error' } @{ $trap->read };
  is scalar @errors, 1, 'one error is logged' or diag explain \@errors;
  like $errors[0], qr/StartTLS with ldap1 failed, server skipped: fake failure/,
    'the existing refusal message is unchanged';
};

# StartTLS reads verify from opts when tls_opts has none, so one line under
# opts covers both StartTLS and ldaps://; tls_opts still wins for StartTLS.
subtest 'ldapSession__tls_opts_without_verify_and_opts_verify_require__start_tls_gets_require' => sub {
  ldap_login(opts => { verify => 'require' }, tls_opts => { cafile => '/ca.pem' });
  is_deeply $Test::FakeLDAP::tls_args{ldap1}, { verify => 'require', cafile => '/ca.pem' };
};

subtest 'ldapSession__tls_opts_verify_none_and_opts_verify_require__start_tls_gets_none' => sub {
  ldap_login(opts => { verify => 'require' }, tls_opts => { verify => 'none' });
  is_deeply $Test::FakeLDAP::tls_args{ldap1}, { verify => 'none' };
};

subtest 'ldapSession__neither_has_verify__start_tls_gets_no_verify' => sub {
  ldap_login(opts => { debug => 3 }, tls_opts => {});
  is_deeply $Test::FakeLDAP::tls_args{ldap1}, {}, 'Net::LDAP keeps its own default';
};

subtest 'ldapSession__opts_verify_set__does_not_change_the_setting' => sub {
  ldap_login(opts => { verify => 'require' }, tls_opts => {});
  is_deeply setting('ldap')->{tls_opts}, {}, 'tls_opts in the setting is not written to';
};

done_testing;
