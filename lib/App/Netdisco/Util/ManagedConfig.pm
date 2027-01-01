package App::Netdisco::Util::ManagedConfig;

use strict;
use warnings;

# config processing must be finished before the YAML copy is taken
use App::Netdisco::Configuration ();

use Dancer qw/:syntax :script/;
use Dancer::Plugin::DBIC 'schema';

use Storable 'dclone';
use Try::Tiny;

use base 'Exporter';
our @EXPORT_OK = qw/
  tenant_key
  acl_txn_do
  load_managed_config
  capture_yaml_settings
  yaml_setting
  is_reserved_group_name
  bare_acl_rule
/;

# kept here and not in CONFIG, so that dumpconfig and setting() only ever see
# what the code actually uses. declared with our so that tests can reset them.
our %YAML;      # setting name => clean copy of its YAML value
our $CAPTURED;  # true once %YAML has been taken in this process
our %CACHE;     # tenant key => { version => Int, overlay => HashRef }

=head1 NAME

App::Netdisco::Util::ManagedConfig - ACL Manager data loaded into the config

=head1 DESCRIPTION

The C<config_version> table holds one counter per scope. The C<acl> counter
goes up by one every time the ACL Manager writes, so a process can tell
whether its copy is stale with one cheap read.

Only writes made through L</"acl_txn_do( $coderef )"> bump it, so after
editing the ACL tables by hand restart C<netdisco-web> and
C<netdisco-backend>, or run:

  UPDATE config_version SET version = version + 1 WHERE scope = 'acl';

=head1 EXPORT_OK

=head2 tenant_key

Returns the current tenant, or C<netdisco> for the default tenant.

=cut

sub tenant_key { return (vars->{'tenant'} || 'netdisco') }

=head2 acl_txn_do( $coderef )

Runs C<$coderef> in a transaction on the current tenant's database, then bumps
the C<acl> counter in that same transaction. Returns nothing. If C<$coderef>
dies nothing is bumped and the error propagates.

=cut

sub acl_txn_do {
  my $code = shift;
  # the name the routes write through, not tenant_key(): for the default
  # tenant schema('netdisco') can be another connection than schema(undef),
  # and the route writes would then fall outside this transaction
  my $schema = schema(vars->{'tenant'});
  $schema->txn_do(sub { $code->(); _bump_config_version($schema) });
  return;
}

# Plain DBI rather than a resultset: this read happens on every request, and
# DBIC costs about 1 ms against 0.03 ms. Dies if the table or row is missing
# (database not yet upgraded); the caller decides what that means.
sub _read_config_version {
  my $tenant_key = shift;
  return schema($tenant_key)->storage->dbh_do(sub {
    my ($storage, $dbh, @bind) = @_;
    my ($version) = $dbh->selectrow_array(
      'SELECT version FROM config_version WHERE scope = ?', undef, @bind);
    return $version;
  }, 'acl');
}

sub _bump_config_version {
  my $schema = shift;
  $schema->storage->dbh_do(sub {
    my ($storage, $dbh, @bind) = @_;
    $dbh->do('UPDATE config_version SET version = version + 1 WHERE scope = ?',
      undef, @bind);
  }, 'acl');
  return;
}

=head2 load_managed_config

Brings the current tenant's ACL Manager roles and named groups into
C<portctl_by_role> and C<host_groups>, reading the ACL tables only if the
counter moved since the last load. The first call in a process takes the clean
YAML copy (see L</capture_yaml_settings>).

A failed database read never makes it die. It can die only while taking the
YAML copy, if one of the two settings is a hash holding something
L<Storable> can't copy, such as a code reference, which YAML can't express.
A value of either setting that isn't a hash at all counts as empty.

=cut

sub load_managed_config {
  capture_yaml_settings() unless $CAPTURED;
  my $tenant_key = tenant_key();
  _refresh($tenant_key);
  _apply($tenant_key);
  return;
}

# reads the tenant's counter and, if it moved, rebuilds the tenant's overlay
# from its ACL rows. a failed read drops the tenant's cache entry.
sub _refresh {
  my $tenant_key = shift;

  # a failed read (no database, or no config_version row because the schema
  # is not upgraded yet) counts as an empty ACL Manager, the way get_user_roles
  # in Web/Auth/Provider/DBIC.pm returns no roles when its query fails. the
  # failure is not cached, so the next call tries again.
  try {
    # the counter is read before the rows: a write that commits between the
    # two reads then leaves new rows stored under the old counter, which only
    # costs one more reload. reading the rows first could store old rows under
    # the new counter, and they would never be reloaded.
    my $version = _read_config_version($tenant_key);
    die "no acl row in config_version\n" unless defined $version;

    return if exists $CACHE{$tenant_key}
      and $CACHE{$tenant_key}->{version} == $version;

    $CACHE{$tenant_key} = {
      version => $version,
      overlay => _build_overlay($tenant_key, _read_acl_rows($tenant_key)),
    };
  }
  catch {
    delete $CACHE{$tenant_key};
  };

  return;
}

# writes the clean YAML copy merged with the tenant's overlay into CONFIG; ACL
# Manager entries replace YAML ones of the same name. with no overlay (a failed
# read) this is the YAML alone, so a worker never keeps stale database roles,
# or those of the last request's tenant.
sub _apply {
  my $tenant_key = shift;

  my $overlay = exists $CACHE{$tenant_key}
    ? $CACHE{$tenant_key}->{overlay}
    : { portctl_by_role => {}, host_groups => {} };

  # new top-level hashes every time, so a job's override merged into the last
  # apply never carries into the next one
  my $yaml_roles = $YAML{'portctl_by_role'} || {};
  config->{'portctl_by_role'} = {
    (map { ($_ => ($yaml_roles->{$_} || '!group:__ANY__')) } keys %$yaml_roles),
    %{ $overlay->{'portctl_by_role'} },
  };
  config->{'host_groups'} = {
    %{ $YAML{'host_groups'} || {} },
    %{ $overlay->{'host_groups'} },
  };

  return;
}

=head2 capture_yaml_settings

Takes the clean copy of the YAML values that the ACL Manager adds to, replacing
any copy taken before. A value that isn't a hash is taken as an empty hash.

L</load_managed_config> and L</"yaml_setting( $name )"> call this themselves the first
time either runs in a process, so nothing else needs to. Tests call it again
after setting new YAML values.

It is taken then, not as this module loads, so that site web plugins (which
C<Web.pm> loads later) and values a test sets before its first request or job
are in the copy.

=cut

sub capture_yaml_settings {
  foreach my $name (qw/portctl_by_role host_groups/) {
    my $value = setting($name);
    # every request and job applies this copy, so a mistyped value such as
    # portctl_by_role: [] must not make all of them die, discovery included
    $YAML{$name} = ((ref $value eq 'HASH') ? dclone($value) : {});
  }
  $CAPTURED = 1;
  return;
}

=head2 yaml_setting( $name )

Returns the clean YAML copy of C<portctl_by_role> or C<host_groups>, without
anything from the ACL Manager. Takes the copy first if this process hasn't yet.

=cut

sub yaml_setting {
  capture_yaml_settings() unless $CAPTURED;
  return $YAML{ $_[0] };
}

=head2 is_reserved_group_name( $name )

True for a name a host ACL may not take, because it would replace a group
Netdisco relies on: the C<__NAME__> groups such as C<__ANY__> that
C<share/config.yml> ships, and the C<synthesized_group_> names this module
makes for each ACL row.

=cut

sub is_reserved_group_name {
  my $name = shift;
  return 0 unless defined $name;
  return (($name =~ m/^__.+__$/) or ($name =~ m/^synthesized_group_/)) ? 1 : 0;
}

=head2 bare_acl_rule( $acl_name )

The rule of an ACL that has no rule of its own, as an ACL cannot be empty: any
address. For an ACL of the default tenant that an API token is limited to
(C<token_acl>) it is no address.

=cut

sub bare_acl_rule {
  my $name = shift;
  # tokens are checked against the ACLs of the default tenant only
  return 'group:__ANY__' if tenant_key() ne 'netdisco';
  my $held = schema('netdisco')->resultset('User')
    ->search({ token_acl => $name })->count;
  return ($held ? '!group:__ANY__' : 'group:__ANY__');
}

# host_host ACLs are not read: nothing uses them as config
sub _read_acl_rows {
  my $tenant_key = shift;
  return schema($tenant_key)->resultset('AccessControlListName')->search(
    { 'me.acl_type' => [qw/host host_port/] },
    { prefetch => { mappings => [qw/left_acl right_acl/] },
      order_by => [qw/me.acl_name mappings.id/] },
  )->all;
}

# synthesized group names carry the tenant because ACL ids from different
# tenant databases can clash
sub _build_overlay {
  my ($tenant_key, @rows) = @_;
  my (%roles, %groups);

  foreach my $name (@rows) {
    my $is_role = ($name->acl_type eq 'host_port');

    # a host ACL named __ANY__ replaced the shipped group with a reference to
    # itself (a new ACL's first rule is group:__ANY__), and check_acl never
    # returned. the ACL Manager refuses these names; this keeps out any saved
    # before it did. a role of that name touches no group, so it still loads.
    next if not $is_role and is_reserved_group_name($name->acl_name);

    # an ACL with no rows still replaces a YAML entry of the same name, and
    # matches nothing
    if ($is_role) { $roles{ $name->acl_name } = {} }
    else          { $groups{ $name->acl_name } = [] }

    foreach my $map ($name->mappings->all) {
      my $left  = $map->left_acl;
      my $group = sprintf('synthesized_group_%s_%s', $tenant_key, $left->id);
      $groups{$group} = $left->rules;

      if ($is_role) {
        my $right = $map->right_acl;
        $roles{ $name->acl_name }->{"group:$group"} = ($right ? $right->rules : undef);
      }
      else {
        push @{ $groups{ $name->acl_name } }, "group:$group";
      }
    }
  }

  return { portctl_by_role => \%roles, host_groups => \%groups };
}

1;
