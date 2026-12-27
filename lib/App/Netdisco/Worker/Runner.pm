package App::Netdisco::Worker::Runner;

use Dancer qw/:moose :syntax/;
use Dancer::Plugin::DBIC 'schema';

use App::Netdisco::Util::CustomFields;
use App::Netdisco::Transport::Python ();
use App::Netdisco::Util::Device 'get_device';
use App::Netdisco::Util::Worker 'strip_bind_values';
use App::Netdisco::Util::SNMPText 'reset_snmp_charsets_cache';
use App::Netdisco::Util::Permission qw/acl_matches acl_matches_only/;
use aliased 'App::Netdisco::Worker::Status';

use Try::Tiny;
use Time::HiRes ();
use Module::Load ();
use Scope::Guard 'guard';
use Storable 'dclone';
use Scalar::Util 'refaddr';
use Sys::SigAction 'timeout_call';

use Moo::Role;
use namespace::clean;

with 'App::Netdisco::Worker::Loader';
# all of device_auth while a job runs, as the setting then holds only what suits
# the device of the job
our $UNREDUCED_DEVICE_AUTH;

has 'job' => ( is => 'rw' );
has 'deadline' => ( is => 'rw' );
has 'timed_out' => ( is => 'rw' );

# mixin code to run workers loaded via plugins
sub run {
  my ($self, $job) = @_;

  die 'cannot reuse a worker' if $self->job;
  die 'bad job to run()'
    unless ref $job eq 'App::Netdisco::Backend::Job';

  $job->apply_config_overrides;
  $self->job($job);
  reset_snmp_charsets_cache();

  # DBICx::Sugar caches a schema under the name asked for, so a worker that
  # asks for 'netdisco' before undef gets two connections and can wait on its
  # own locks (#1782). Backend only: in the web a tenant changes every URL.
  var(tenant => 'netdisco') unless vars->{'tenant'};

  $job->device( get_device($job->device) )
    unless scalar grep {$job->action eq $_} @{ setting('job_targets_prefix') };
  $self->load_workers();

  # clean up and finalise job status when we exit
  my $statusguard = guard {
    if (var('live_python')) {
      try { App::Netdisco::Transport::Python->runner->finish };
      try { App::Netdisco::Transport::Python->runner->kill_kill };
      try { unlink App::Netdisco::Transport::Python->context->filename };
    }
    $job->finalise_status;
  };

  my @newdeviceauthconf = ();
  my @deviceauthconf = @{ dclone (setting('device_auth') || []) };

  local $UNREDUCED_DEVICE_AUTH = \@deviceauthconf;

  # reduce device_auth by only/no and device_auth_tag_hint
  if (ref $job->device) {
    foreach my $stanza (@deviceauthconf) {
      my $no   = (exists $stanza->{no}   ? $stanza->{no}   : undef);
      my $only = (exists $stanza->{only} ? $stanza->{only} : undef);

      next if $no and acl_matches($job->device, $no);
      next if $only and not acl_matches_only($job->device, $only);

      push @newdeviceauthconf, dclone $stanza;
    }

    # per-device action but no device creds available
    return $job->add_status( Status->defer('deferred job with no device creds') )
      if 0 == scalar @newdeviceauthconf && $self->transport_required;

    # if there is a device_auth_tag_hint then promote it to the front
    if (my $tag_hint = setting('device_auth_tag_hint')) {
        my @hint_matches = grep { $_->{tag} and $_->{tag} eq $tag_hint } @newdeviceauthconf;
        my @not_matches  = grep { ! ($_->{tag} and $_->{tag} eq $tag_hint) } @newdeviceauthconf;
        @newdeviceauthconf = (@hint_matches, @not_matches) if scalar @hint_matches;
    }
  }

  # back up and restore device_auth
  my $deviceauthguard = guard { set(device_auth => \@deviceauthconf) };
  set(device_auth => \@newdeviceauthconf);

  my $runner = sub {
    my ($self, $job) = @_;
    # roll everything back if we're testing
    my $txn_guard = $ENV{ND2_DB_ROLLBACK}
      ? schema('netdisco')->storage->txn_scope_guard : undef;

    # run check phase and if there are workers then one MUST be successful
    $self->run_workers('workers_check');

    # run other phases
    if ($job->check_passed or $ENV{ND2_WORKER_ROLL_CALL}) {
      $self->run_workers("workers_${_}") for qw/early main user store late/;
    }
  };

  my $maxtime = ((defined setting($job->action .'_timeout'))
    ? setting($job->action .'_timeout') : setting('workers')->{'timeout'});

  # add some slack to timeout if the device is new and needs auth walkthrough
  $maxtime += (40 * scalar @newdeviceauthconf) if ref $job->device and not $job->device->in_storage;

  if ($maxtime) {
    debug sprintf '%s: running with timeout %ss', $job->action, $maxtime;
    $self->deadline(time + $maxtime);
    if (timeout_call($maxtime, $runner, ($self, $job)) or $self->timed_out) {
      debug sprintf '%s: timed out!', $job->action;
      $job->add_status( Status->error("job timed out after $maxtime sec") );
    }
  }
  else {
    debug sprintf '%s: running with no timeout', $job->action;
    $runner->($self, $job);
  }
}

sub run_workers {
  my $self = shift;
  my $job = $self->job or die error 'no job in worker job slot';

  my $set = shift
    or return $job->add_status( Status->error('missing set param') );
  return unless ref [] eq ref $self->$set and 0 < scalar @{ $self->$set };

  (my $phase = $set) =~ s/^workers_//;
  $job->enter_phase($phase);

  foreach my $worker (@{ $self->$set }) {
    # also when a worker caught the timeout
    $self->timed_out(1) if $self->deadline and time >= $self->deadline;
    last if $self->timed_out;

    try { $job->add_status( $worker->($job) ) }
    catch {
      # the job timeout ends the job; recorded as one worker's error, the
      # next workers would run on with no timeout left
      die $_ if ref $_ and refaddr($_) == refaddr(Sys::SigAction::TIMEDOUT());

      # stringify: DBIx::Class dies with an object, and jq_complete stores
      # the job's log only when it is a plain string
      my $error = strip_bind_values("$_");
      debug "-> $error" if $error;

      # the timeout itself, which run() reports
      if ($self->deadline and time >= $self->deadline) {
        $self->timed_out(1);
        return;
      }
      $job->add_status( Status->error($error) );
    };
  }
}

true;
