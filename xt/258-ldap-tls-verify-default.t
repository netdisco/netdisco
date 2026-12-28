#!/usr/bin/env perl

# The shipped configuration sets verify under opts in the ldap setting, where both
# ldaps:// and StartTLS read it. A site's own ldap block is merged over that, so it
# must keep its servers and gain verify, and still be able to say none.

use strict;
use warnings;

use Test::More 0.88;
use File::Slurper 'write_text';
use File::Temp ();
use JSON::PP 'decode_json';

# the configuration as Netdisco loads it with this deployment.yml
sub ldap_setting {
  my $deployment = shift;
  my $envdir = File::Temp->newdir;
  write_text("$envdir/deployment.yml", $deployment);
  local $ENV{DANCER_ENVDIR} = "$envdir";
  local $ENV{DANCER_ENVIRONMENT} = 'deployment';
  delete local $ENV{NETDISCO_WITH_CONFIGURATION};

  my $script = 'use Test::File::ShareDir::Dist { "App-Netdisco" => "share/" };'
    .' use App::Netdisco; use Dancer; print "\nLDAP:", JSON::PP->new->encode(setting("ldap")), "\n";';
  open my $perl, '-|', $^X, (map {"-I$_"} @INC), '-MJSON::PP', '-e', $script
    or die "cannot run perl: $!";
  my ($json) = map { m/^LDAP:(.*)/ } <$perl>;
  close $perl;
  return decode_json($json);
}

is_deeply ldap_setting("domain_suffix: []\n"), { opts => { verify => 'require' } },
  'shippedConfig__site_without_ldap__has_only_verify_and_no_servers';

is_deeply ldap_setting(<<'YAML'),
ldap:
  servers: ['ldap.example.com']
  opts:
    debug: 3
  tls_opts:
    cafile: /ca.pem
YAML
  { servers => ['ldap.example.com'], opts => { debug => 3, verify => 'require' },
    tls_opts => { cafile => '/ca.pem' } },
  'shippedConfig__site_ldap_block__is_kept_and_gains_verify';

is_deeply ldap_setting(<<'YAML'),
ldap:
  servers: ['ldap.example.com']
  opts:
    verify: none
YAML
  { servers => ['ldap.example.com'], opts => { verify => 'none' } },
  'shippedConfig__site_sets_verify_none__overrides_the_default';

# the user management page offers LDAP when it has servers
use Template;
my $page = do { local (@ARGV, $/) = ('share/views/ajax/admintask/users.tt'); <> };
my ($has_ldap) = $page =~ m/^(\[%-? SET has_ldap .*)$/m;
foreach my $case (
  ["domain_suffix: []\n", 0, 'site_without_ldap'],
  ["ldap: {}\n", 0, 'empty_ldap'],
  ["ldap:\n  servers: []\n", 0, 'no_servers'],
  ["ldap:\n  servers: ['ldap.example.com']\n", 1, 'a_server'],
) {
  my ($yaml, $expected, $name) = @$case;
  Template->new->process(\"$has_ldap\[% has_ldap ? 1 : 0 %]", { settings => { ldap => ldap_setting($yaml) } }, \my $shown);
  is $shown, $expected, "usersPage__${name}__". ($expected ? 'offers_ldap' : 'does_not_offer_ldap');
}

# and RADIUS when it has a server: the shipped radius setting is not empty
my ($has_radius) = $page =~ m/^(\[%-? SET has_radius .*)$/m;
foreach my $case (
  [{}, 0, 'empty_radius'],
  [{ require_message_authenticator => 1 }, 0, 'shipped_radius'],
  [{ require_message_authenticator => 1, server => 'radius.example.com' }, 1, 'a_server'],
  [{ server => ['a.example.com', 'b.example.com'] }, 1, 'two_servers'],
) {
  my ($radius, $expected, $name) = @$case;
  Template->new->process(\"$has_radius\[% has_radius ? 1 : 0 %]", { settings => { radius => $radius } }, \my $shown);
  is $shown, $expected, "usersPage__${name}__". ($expected ? 'offers_radius' : 'does_not_offer_radius');
}

done_testing;
