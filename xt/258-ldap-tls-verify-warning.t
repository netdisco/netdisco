#!/usr/bin/env perl

# Net::LDAP checks no server certificate unless verify is set, and a coming
# release ships "verify: require" under opts in the ldap setting. Until then
# a site using LDAP over TLS without choosing verify is warned at startup,
# once per path in use. The text names the key and the one line to add
# under it, never a whole ldap: block: appended to a deployment.yml that
# already has one, a second ldap: key replaces the first and drops servers.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use App::Netdisco;
use Dancer qw/:syntax !pass/;
use YAML::XS ();
use App::Netdisco::Util::Web qw/ldap_tls_startup_warnings/;

my $starttls_text = 'LDAP server certificates are not checked for StartTLS: the ldap setting in deployment.yml has no verify under opts. A future Netdisco release ships "verify: require" under opts, and a server whose certificate fails the check is then skipped. To check them now, add the line "verify: require" under opts, and "cafile: /path/to/ca.pem" under tls_opts (written as tls_opts: on its own line, not tls_opts: {}) if the server\'s CA is not in the system CA store. To keep them unchecked and silence this warning, add "verify: none" under opts instead.';

my $ldaps_text = 'LDAP server certificates are not checked for ldaps:// servers: the ldap setting in deployment.yml has no verify under opts. A future Netdisco release ships "verify: require" under opts, and a server whose certificate fails the check is then skipped. To check them now, add the line "verify: require" under opts, and "cafile: /path/to/ca.pem" under opts if the server\'s CA is not in the system CA store. To keep them unchecked and silence this warning, add "verify: none" under opts instead.';

sub warnings_for {
  setting('ldap' => shift);
  return [ ldap_tls_startup_warnings() ];
}

subtest 'ldapTlsStartupWarnings__no_ldap_setting__returns_nothing' => sub {
  is_deeply warnings_for(undef), [], 'unset';
  is_deeply warnings_for({}), [], 'the shipped empty hash';
};

subtest 'ldapTlsStartupWarnings__ldap_without_tls__returns_nothing' => sub {
  is_deeply warnings_for({ servers => ['ldap.example.com'] }), [],
    'plain LDAP has no certificate to check';
};

subtest 'ldapTlsStartupWarnings__tls_opts_without_verify__warns_for_starttls' => sub {
  is_deeply warnings_for({ servers => ['ldap.example.com'], opts => { debug => 3 },
    tls_opts => {} }), [$starttls_text];
};

subtest 'ldapTlsStartupWarnings__tls_opts_with_verify_none__returns_nothing' => sub {
  is_deeply warnings_for({ servers => ['ldap.example.com'], tls_opts => { verify => 'none' } }), [];
};

subtest 'ldapTlsStartupWarnings__tls_opts_with_verify_require__returns_nothing' => sub {
  is_deeply warnings_for({ servers => ['ldap.example.com'], tls_opts => { verify => 'require' } }), [];
};

subtest 'ldapTlsStartupWarnings__tls_opts_without_verify_but_opts_verify_set__returns_nothing' => sub {
  is_deeply warnings_for({ servers => ['ldap.example.com'], opts => { verify => 'require' },
    tls_opts => {} }), [], 'StartTLS takes verify from opts';
  is_deeply warnings_for({ servers => ['ldap.example.com'], opts => { verify => 'none' },
    tls_opts => {} }), [], 'an explicit none is a choice, not a warning';
};

subtest 'ldapTlsStartupWarnings__ldaps_server_without_opts_verify__warns_for_ldaps' => sub {
  is_deeply warnings_for({ servers => ['ldaps://ldap.example.com'], opts => { debug => 3 } }),
    [$ldaps_text];
};

subtest 'ldapTlsStartupWarnings__opts_scheme_ldaps_without_verify__warns_for_ldaps' => sub {
  is_deeply warnings_for({ servers => ['ldap.example.com'], opts => { scheme => 'ldaps' } }),
    [$ldaps_text];
};

subtest 'ldapTlsStartupWarnings__ldaps_with_tls_opts_only__warns_for_ldaps_not_starttls' => sub {
  is_deeply warnings_for({ servers => ['ldaps://ldap.example.com'], opts => {},
    tls_opts => { verify => 'require' } }), [$ldaps_text],
    'StartTLS is never tried on an ldaps:// session, and opts has no verify';
  is_deeply warnings_for({ servers => ['ldaps://ldap.example.com'], opts => {},
    tls_opts => {} }), [$ldaps_text], 'no StartTLS warning when no server uses StartTLS';
};

subtest 'ldapTlsStartupWarnings__both_paths_unset__warns_once_per_path' => sub {
  is_deeply warnings_for({ servers => ['ldap.example.com', 'ldaps://ldap2.example.com'],
    opts => {}, tls_opts => {} }), [$starttls_text, $ldaps_text];
};

subtest 'ldapTlsStartupWarnings__without_opts_key__says_to_add_opts' => sub {
  my ($text) = @{ warnings_for({ servers => ['ldap.example.com'], tls_opts => {} }) };
  like $text, qr/To check them now, add an "opts:" line under ldap, then the line "verify: require" under it, and "cafile/,
    'the opt-in creates opts first';
  like $text, qr/silence this warning, add an "opts:" line under ldap, then "verify: none" under it instead\.\z/,
    'so does the opt-out';
};

# the warning's own advice, applied to a deployment.yml the way a person
# would: one line under the key it names
subtest 'ldapTlsStartupWarnings__suggested_line_added_under_existing_block__parses_and_keeps_servers' => sub {
  my $with_opts = <<'YAML';
ldap:
  servers:
    - ldap.example.com
  base: "dc=example,dc=com"
  opts:
    debug: 3
  tls_opts: {}
YAML
  (my $edited = $with_opts) =~ s/^(  opts:\n)/$1    verify: require\n/m;
  my $ldap = YAML::XS::Load($edited)->{ldap};
  is_deeply $ldap->{servers}, ['ldap.example.com'], 'servers survives';
  is $ldap->{opts}{verify}, 'require', 'verify is set';
  is $ldap->{opts}{debug}, 3, 'the other opts survive';
  is_deeply warnings_for($ldap), [], 'and the warning stops';

  (my $without_opts = $with_opts) =~ s/^  opts:\n    debug: 3\n//m;
  ($edited = $without_opts) =~ s/^(ldap:\n)/$1  opts:\n    verify: none\n/m;
  $ldap = YAML::XS::Load($edited)->{ldap};
  is_deeply $ldap->{servers}, ['ldap.example.com'], 'servers survives adding opts';
  is_deeply warnings_for($ldap), [], 'verify: none silences it';
};

subtest 'ldapServerIsLdaps__url_and_scheme__decides_the_path' => sub {
  my $is_ldaps = \&App::Netdisco::Util::Web::_ldap_server_is_ldaps;
  ok  $is_ldaps->('ldaps://ldap.example.com', {}), 'ldaps:// URL';
  ok  $is_ldaps->('LDAPS://ldap.example.com', {}), 'scheme is case-insensitive';
  ok !$is_ldaps->('ldap://ldap.example.com', { scheme => 'ldaps' }), 'a URL scheme wins over opts';
  ok  $is_ldaps->('ldap.example.com', { scheme => 'ldaps' }), 'bare host takes opts scheme';
  ok !$is_ldaps->('ldap.example.com', {}), 'bare host defaults to ldap';
};

done_testing;
