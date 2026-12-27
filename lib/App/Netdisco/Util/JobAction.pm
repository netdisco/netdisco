package App::Netdisco::Util::JobAction;

use strict;
use warnings;

use base 'Exporter';
our @EXPORT = ();
our @EXPORT_OK = qw/
  action_is_refused
  override_is_refused
/;
our %EXPORT_TAGS = (all => \@EXPORT_OK);

=head1 NAME

App::Netdisco::Util::JobAction

=head1 DESCRIPTION

Job actions which the web frontend and the API will not queue, and settings
which a job queued by them may not override.

There are no default exports, however the C<:all> tag will export all
subroutines.

=head1 EXPORT_OK

=head2 action_is_refused( $action )

Returns true if C<$action> names a worker intended to be run only with
C<netdisco-do> on the backend host, where the caller already holds the
privilege queueing it would otherwise confer.

=cut

my %refused_action = map {($_ => 1)} qw/
  hook scheduler psql getapikey password dumpconfig dumpinfocache show
/;

# the backend keys its workers on the lowercased action ahead of the
# namespace, so the same shape decides what is refused
sub action_is_refused {
  my $action = lc(shift || '');
  # not a valid name
  return 1 if $action =~ m/\0/;
  my ($base) = split m/::/, $action;
  return (($base and exists $refused_action{$base}) ? 1 : 0);
}

=head2 override_is_refused( $name )

Returns true if a job from the web frontend or the API may not override the
setting C<$name>. C<netdisco-do> and the configured schedule may override any
setting.

=cut

# Settings that belong to the administrator of the backend host. Add any new one
# that names a command, code, a file or credentials. The last two lines are
# Dancer's own. Those read only at startup need no entry.
my %refused_override = map {($_ => 1)} qw/
  get_credentials get_community device_auth net_snmp_options
  hooks rancid graph mibhome mibdirs
  worker_plugins extra_worker_plugins
  python_worker_plugins extra_python_worker_plugins
  extra_python_worker_package_namespace
  plugins engines logger log_file log_path serializer session template
  confdir envdir environment
/;

sub override_is_refused {
  my $name = shift;
  return ((defined $name and exists $refused_override{$name}) ? 1 : 0);
}

1;
