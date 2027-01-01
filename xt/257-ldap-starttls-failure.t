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
  sub error { $_[0]->{error} || 'fake failure' }
  sub error_name { $_[0]->{name} || 'LDAP_OTHER' }
  sub entries { @{ $_[0]->{entries} } }
}
{ package Test::FakeLDAP;
  our (@calls, %tls_code, %tls_error, %tls_croak, %disconnected, %tls_args, %bind_result);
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
      return Test::FakeMsg->new(code => $tls_code{ $self->{server} } || 0,
        error => $tls_error{ $self->{server} });
  }
  sub bind {
      my ($self, $dn) = @_;
      push @calls, "bind $self->{server} " . ($dn // 'anonymous');
      return Test::FakeMsg->new(%{ $bind_result{ $dn // 'anonymous' } || {} });
  }
  sub search {
      my $self = shift;
      push @calls, "search $self->{server}";
      return Test::FakeMsg->new(entries => ['uid=found,ou=people']);
  }
  sub unbind { }
  sub disconnect { $disconnected{ $_[0]->{server} }++ }
}

our (%connect_fails, %connect_croak, %connect_args);
{ no warnings 'redefine';
  *Net::LDAP::new = sub {
    my ($class, $server, %args) = @_;
    $connect_args{$server} = \%args;
    die "$connect_croak{$server} at Net/LDAP.pm line 200.\n" if $connect_croak{$server};
    if ($connect_fails{$server}) { $@ = $connect_fails{$server}; return undef }
    return Test::FakeLDAP->new($server);
  };
}

my $provider = bless {}, 'App::Netdisco::Web::Auth::Provider::DBIC';
set logger => 'capture';
set log => 'error';
my $trap = Dancer::Logger::Capture->trap;

sub logged_errors { return map { $_->{message} } grep { $_->{level} eq 'error' } @{ $trap->read } }

sub ldap_login {
    my (%conf) = @_;
    @Test::FakeLDAP::calls = ();
    %Test::FakeLDAP::tls_code = %{ delete $conf{tls_fails} || {} };
    %Test::FakeLDAP::tls_croak = %{ delete $conf{tls_croaks} || {} };
    %Test::FakeLDAP::tls_error = %{ delete $conf{tls_errors} || {} };
    %Test::FakeLDAP::bind_result = %{ delete $conf{binds} || {} };
    %connect_fails = %{ delete $conf{connect_fails} || {} };
    %connect_croak = %{ delete $conf{connect_croaks} || {} };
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

# opts is undef when a site's "opts:" has nothing under it
foreach my $case (
  ['neither_has_verify',  { opts => { debug => 3 },      tls_opts => {} },                  'require'],
  ['opts_is_null',        { opts => undef,               tls_opts => {} },                  'require'],
  ['verify_is_null',      { opts => { verify => undef }, tls_opts => { verify => undef } }, 'require'],
  ['verify_is_unknown',   { opts => { verify => 'yes' }, tls_opts => {} },                  'require'],
  ['tls_verify_is_unknown', { opts => { verify => 'none' }, tls_opts => { verify => 1 } },  'require'],
  ['verify_in_capitals',  { opts => { verify => 'NONE' }, tls_opts => {} },                 'NONE'],
) {
  my ($name, $conf, $expected) = @$case;
  ldap_login(%$conf, servers => ['ldap1']);
  is $Test::FakeLDAP::tls_args{ldap1}{verify}, $expected, "ldapSession__${name}__start_tls_gets_$expected";
  my $unknown = ($name =~ m/unknown/ ? 1 : 0);
  is scalar(grep { m/can be none, optional or require/ } logged_errors()), $unknown,
    "ldapSession__${name}__". ($unknown ? 'logs_the_values' : 'logs_nothing');

  ldap_login(%$conf, servers => ['ldaps://ldap1']);
  is $connect_args{'ldaps://ldap1'}{verify},
    ($name eq 'tls_verify_is_unknown' ? 'none' : $expected), "ldapSession__${name}__ldaps_gets_the_verify_of_opts";
}

ldap_login(servers => ['ldaps://[2001:db8::1]:636', 'ldap1'], connect_fails => { 'ldaps://[2001:db8::1]:636' => 'no' });
is $connect_args{'ldaps://[2001:db8::1]:636'}{sslserver}, '2001:db8::1',
  'ldapSession__ipv6_address__is_checked_without_brackets';
ok !exists $connect_args{ldap1}{sslserver}, 'ldapSession__host_name__is_left_to_net_ldap';

subtest 'ldapSession__opts_verify_set__does_not_change_the_setting' => sub {
  ldap_login(opts => { verify => 'require' }, tls_opts => {});
  is_deeply setting('ldap')->{tls_opts}, {}, 'tls_opts in the setting is not written to';
};

# A failed check names the lines that fix it, as many sites meet the shipped
# default only when a login fails.
my $CERTIFICATE = 'SSL connect attempt failed error:0A000086:SSL routines::certificate verify failed';
my $HOSTNAME    = 'SSL connect attempt failed error: hostname verification failed';

foreach my $case (
  ['verify_from_opts', { opts => { verify => 'require' }, tls_opts => {} }, $CERTIFICATE,
    'set "cafile: /path/to/ca.pem" under tls_opts', 'set "verify: none" under opts in the ldap setting.'],
  ['verify_from_tls_opts', { opts => { verify => 'require' }, tls_opts => { verify => 'require' } }, $CERTIFICATE,
    'set "cafile: /path/to/ca.pem" under tls_opts', 'set "verify: none" under tls_opts in the ldap setting.'],
  ['wrong_host_name', { opts => { verify => 'require' }, tls_opts => {} }, $HOSTNAME,
    'is not for "ldap1". Use a name from the certificate in "servers", or set "sslserver" under tls_opts',
    'set "verify: none" under opts in the ldap setting.'],
  ['wrong_sslserver', { opts => {}, tls_opts => { sslserver => 'other' } }, $HOSTNAME,
    'is not for "other".', 'set "verify: none" under opts in the ldap setting.'],
) {
  my ($name, $conf, $reason, $why, $off) = @$case;
  ldap_login(%$conf, servers => ['ldap1'], tls_fails => { ldap1 => 1 }, tls_errors => { ldap1 => $reason });
  my @errors = logged_errors();
  is scalar @errors, 1, "ldapSession__start_tls_fails_on_${name}__logs_one_error";
  like $errors[0], qr/^LDAP StartTLS with ldap1 failed, server skipped: \Q$reason\E\. /,
    "ldapSession__start_tls_fails_on_${name}__names_the_server_and_reason";
  like $errors[0], qr/\Q$why\E/, "ldapSession__start_tls_fails_on_${name}__names_the_line_to_set";
  like $errors[0], qr/\Q$off\E\z/, "ldapSession__start_tls_fails_on_${name}__names_the_line_to_turn_it_off";
}

ldap_login(servers => ['ldaps://ldap.example.com:636'], opts => { verify => 'require' }, tls_opts => undef,
  connect_fails => { 'ldaps://ldap.example.com:636' => $CERTIFICATE });
is_deeply [logged_errors()], ["LDAP connection to ldaps://ldap.example.com:636 failed, server skipped: $CERTIFICATE."
  .' If the certificate has not expired, set "cafile: /path/to/ca.pem" under opts to the CA that signed it, or add'
  .' that CA to the system CA store. To turn the check off, set "verify: none" under opts in the ldap setting.'],
  'ldapSession__ldaps_certificate_fails__logs_how_to_fix_it';

ldap_login(servers => ['ldaps://ldap.example.com:636'], opts => { verify => 'require' }, tls_opts => undef,
  connect_fails => { 'ldaps://ldap.example.com:636' => $HOSTNAME });
like +(logged_errors())[0], qr/is not for "ldap\.example\.com".* set "sslserver" under opts/,
  'ldapSession__ldaps_host_name_fails__names_the_host_without_scheme_or_port';

ok ldap_login(tls_opts => undef, connect_fails => { ldap1 => 'Connection refused' }),
  'ldapSession__first_server_refuses__uses_the_next';
is_deeply [logged_errors()], ['LDAP connection to ldap1 failed, server skipped: Connection refused'],
  'ldapSession__first_server_refuses__logs_the_reason_and_no_advice';

ok ldap_login(tls_opts => undef, connect_croaks => { ldap1 => 'Setting client public key but not client private key' }),
  'ldapSession__connect_croaks_on_bad_opts__uses_the_next';
is_deeply [logged_errors()],
  ['LDAP connection to ldap1 failed, server skipped: Setting client public key but not client private key'],
  'ldapSession__connect_croaks_on_bad_opts__logs_the_reason_without_the_perl_line';

# A server that rejects the client certificate under TLS 1.3 says so only at the
# bind, and that is logged. A wrong password is not.
my $dn = 'uid=alice,ou=people';
my %reset = (code => 82, name => 'LDAP_LOCAL_ERROR', error => 'Connection reset by peer');
ok !ldap_login(servers => ['ldap1'], binds => { $dn => { code => 49, name => 'LDAP_INVALID_CREDENTIALS' } }),
  'matchWithLdap__wrong_password__is_refused';
is_deeply [logged_errors()], [], 'matchWithLdap__wrong_password__logs_nothing';

ldap_login(servers => ['ldap1'], binds => { $dn => \%reset });
is_deeply [logged_errors()], ['LDAP bind with ldap1 failed: Connection reset by peer (LDAP_LOCAL_ERROR)'],
  'matchWithLdap__bind_cut_off__logs_the_server_and_reason';

ldap_login(servers => ['ldap.example.com:3389'], binds => { $dn => \%reset },
  tls_opts => { verify => 'require', clientcert => '/c.crt', clientkey => '/c.key' });
like +(logged_errors())[0], qr{the server may have rejected that certificate.* -connect ldap\.example\.com:3389 -starttls ldap -cert /c\.crt -key /c\.key\z},
  'matchWithLdap__bind_cut_off_with_client_certificate__says_how_to_check_it';

ldap_login(servers => ['ldaps://ldap1'], binds => { $dn => \%reset },
  tls_opts => { clientcert => '/c.crt', clientkey => '/c.key' });
unlike +(logged_errors())[0], qr/clientcert/,
  'matchWithLdap__ldaps_bind_cut_off__does_not_blame_a_start_tls_option';

ldap_login(servers => ['ldap1'], binds => { $dn => { code => 48, name => 'LDAP_INAPPROPRIATE_AUTH' } },
  tls_opts => { clientcert => '/c.crt', clientkey => '/c.key' });
unlike +(logged_errors())[0], qr/clientcert/,
  'matchWithLdap__bind_answered_with_an_error__does_not_blame_the_client_certificate';

ldap_login(servers => ['ldap1'], proxy_user => 'cn=proxy', proxy_pass => 'x', binds => { 'cn=proxy' => \%reset });
like +(logged_errors())[0], qr/^LDAP proxy bind with ldap1 failed: Connection reset by peer/,
  'ldapSearch__proxy_bind_cut_off__logs_it_as_the_proxy_bind';
ldap_login(servers => ['ldap1'], proxy_user => 'anonymous', binds => { anonymous => \%reset });
like +(logged_errors())[0], qr/^LDAP anonymous bind with ldap1 failed/,
  'ldapSearch__anonymous_bind_cut_off__logs_it_as_the_anonymous_bind';

done_testing;
