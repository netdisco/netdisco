package App::Netdisco::Backend::Job;

use Dancer qw/:moose :syntax !error !params/;
use aliased 'App::Netdisco::Worker::Status';

use App::Netdisco::Util::Configuration
  qw/parse_params_to_config split_params_to_config keep_device_text/;
use App::Netdisco::Util::JobAction 'override_is_refused';
use App::Netdisco::Util::ManagedConfig 'load_managed_config';
use Hash::Util::FieldHash 'fieldhash';

use Moo;
use Term::ANSIColor qw(:constants :constants256);
use namespace::clean;

foreach my $slot (qw/
      job
      entered
      started
      finished
      device
      port
      action
      only_namespace
      subaction
      status
      username
      userip
      log
      device_key
      backend
      job_priority
      is_cancelled
      is_offline

      _current_phase
    /) {

  has $slot => (
    is => 'rw',
  );
}

has '_statuslist' => (
  is => 'rw',
  default => sub { [] },
);

around BUILDARGS => sub {
  my ( $orig, $class, @arguments ) = @_;
  my $args = $arguments[0];
  die "strange arguments to Job->new()" unless ref {} eq ref $args;

  if ($args->{action} and $args->{action} =~ m/^(\w+)::(\w+)$/i) {
      $args->{action} = $1;
      $args->{only_namespace} = $2;
  }

  $args->{subaction} = q{}
    if ! defined $args->{subaction};

  $arguments[0] = $args;
  return $class->$orig(@arguments);
};

=head1 METHODS

=head2 apply_config_overrides

Applies any configuration overrides carried in C<port> or C<subaction> to
this process's configuration, leaving the residual value in their place.
Only the first call on a job does anything. Dies, applying nothing, when the
job came from the web frontend or the API and C<refused_overrides> refuses it.

=cut

# kept off the object: py_worklet hands every job key to Python's
# JobManager, which rejects keys it does not know
fieldhash my %overrides_applied;

# Not done in BUILDARGS: a queued job is built in the backend manager and run
# in a poller, a separate process, so overrides applied while building it
# changed only the manager's configuration, and never reached the poller.
sub apply_config_overrides {
  my $job = shift;

  # a residual value can itself parse as an override
  return if $overrides_applied{$job}++;

  # jobs from the web frontend and the API always have a client address
  my $refusal = (defined $job->userip ? $job->refused_overrides({
    map {($_ => $job->$_)} qw/action port subaction/ }) : undef);
  die "$refusal\n" if $refusal;

  # The Poller calls this before Runner::run, to keep overrides out of the
  # process title, and Runner::run's own call is then a no-op. Loading
  # anywhere later than here would overwrite the overrides applied below.
  load_managed_config();

  # a port name, location or contact may have an = in it. Here, as every route
  # to the queue ends here, and after the refusal above, which reads the job
  # as it was sent.
  $job->subaction( keep_device_text($job->action, $job->subaction) );

  foreach my $field (_override_fields($job->action)) {
      $job->$field( parse_params_to_config($job->$field) )
        if defined $job->$field;
  }

  $job->subaction(q{})
    if ! defined $job->subaction;
}

=head2 carries_config_overrides( \%spec )

Class method. True when C<%spec> holds configuration overrides. It is read as
it was sent, so pairs that C<keep_device_text> would keep as text count too.
Also true when one of the fields C<apply_config_overrides> reads holds a
reference or a null character. Takes the same keys as C<jq_insert>, where
C<extra> is an alias for C<subaction>.

=cut

sub carries_config_overrides {
  my ($class, $spec) = @_;
  my %value = (port => $spec->{port},
               subaction => ($spec->{extra} || $spec->{subaction}));

  return scalar grep { _may_hold_overrides($value{$_}) }
                     _override_fields($spec->{action});
}

# a reference or a null character is not stored as it was sent
sub _may_hold_overrides {
  my $value = shift;
  return false unless defined $value;
  return true if ref $value or $value =~ m/\0/;
  return defined ((split_params_to_config($value))[1]);
}

# hook and custom field jobs keep their subaction as data, and so does the
# scheduler job, whose subaction is the schedule entry it walks; its extra
# overrides apply to the jobs it queues, not to itself
sub _override_fields {
  my $action = shift;
  return ('port',
    (($action and $action !~ m/^(?:hook|cf_|scheduler$)/) ? 'subaction' : ()));
}

=head2 refused_overrides( \%spec )

Class method. Returns a message naming the settings which C<%spec> overrides
and a job from the web frontend or the API may not, or undef if there are
none. Takes the same keys as C<carries_config_overrides>. The settings are
listed in L<App::Netdisco::Util::JobAction>.

Every route that queues a job calls this, so that the user sees the message.
The backend calls it again on the stored job.

=cut

sub refused_overrides {
  my ($class, $spec) = @_;
  my %value = (port => $spec->{port},
               subaction => ($spec->{extra} || $spec->{subaction}));

  my @values = map { $value{$_} } _override_fields($spec->{action});

  my %refused = map  {($_ => 1)}
                grep { override_is_refused($_) }
                map  { keys %{ (split_params_to_config(_as_queued($_)))[1] || {} } }
                     @values;
  return undef unless scalar keys %refused;

  return sprintf 'A job from the web or API may not override: %s. Remove that'
    .' from the port, extra or value, or run the job with netdisco-do on the'
    .' backend host. Text written as name=value is read as a setting.',
    join ', ', sort keys %refused;
}

# the value as the queue stores it
sub _as_queued {
  my $value = shift;
  return { %$value } if ref {} eq ref $value; # copied, as parsing alters it
  $value = _as_array_text($value) if ref [] eq ref $value;
  $value =~ s/\0.*//s if defined $value;
  return $value;
}

sub _as_array_text {
  my $list = shift;
  my @items = map { (ref [] eq ref $_) ? _as_array_text($_)
                  : (defined $_) ? '"'. (s/(["\\])/\\$1/gr) .'"' : 'NULL' } @$list;
  return '{'. (join ',', @items) .'}';
}

=head2 display_name

An attempt to make a meaningful written statement about the job.

=cut

sub display_name {
  my $job = shift;
  return join ' ',
    $job->action,
    ($job->device || ''),
    ($job->port || '');
}

=head2 cancel

Log a status and prevent other stages from running.

=cut

sub cancel {
  my ($job, $msg) = @_;
  $msg ||= 'unknown reason for cancelled job';
  $job->is_cancelled(true);
  return Status->error($msg);
}

=head2 best_status

Find the best status so far. The process is to track back from the last worker
and find the highest scoring status, skipping the check phase.

=cut

sub best_status {
  my $job = shift;
  my $cur_level = 0;
  my $cur_status = '';

  foreach my $status (reverse @{ $job->_statuslist }) {
    next if $status->phase
      and $status->phase !~ m/^(?:early|main|store|late)$/;

    if ($status->level >= $cur_level) {
      $cur_level = $status->level;
      $cur_status = $status->status;
    }
  }

  return $cur_status;
}

=head2 finalise_status

Find the best status and log it into the job's C<status> and C<log> slots.

=cut

sub finalise_status {
  my $job = shift;
  # use DDP; p $job->_statuslist;

  # fallback
  $job->status('error');
  $job->log('failed to report from any worker!');

  my $max_level = 0;

  foreach my $status (reverse @{ $job->_statuslist }) {
    next if $status->phase
      and $status->phase !~ m/^(?:check|early|main|user|store|late)$/;

    # done() from check phase should not be the action's done()
    next if $status->phase eq 'check' and $status->is_ok;

    # for done() we want the latest log message
    # for error() (and others) we want the earliest log message

    if (($max_level != Status->done()->level and $status->level >= $max_level)
        or ($status->level > $max_level)) {

      $job->status( $status->status );
      $job->log( $status->log );
      $max_level = $status->level;
    }
  }
}

=head2 check_passed

Returns true if at least one worker during the C<check> phase flagged status
C<done>.

=cut

sub check_passed {
  my $job = shift;
  return true if 0 == scalar @{ $job->_statuslist };

  foreach my $status (@{ $job->_statuslist }) {
    return true if
      (($status->phase eq 'check') and $status->is_ok);
  }
  return false;
}

=head2 enter_phase( $phase )

Pass the name of the phase being entered.

=cut

sub enter_phase {
  my ($job, $phase) = @_;

  $job->_current_phase( $phase );
  debug BRIGHT_CYAN, "//// ", uc($phase), ' \\\\\\\\ ', GREY10, 'phase', RESET;
}

=head2 add_status

Passed an L<App::Netdisco::Worker::Status> will add it to this job's internal
status cache. Phase slot of the Status will be set to the current phase.

=cut

sub add_status {
  my ($job, $status) = @_;
  return unless ref $status eq 'App::Netdisco::Worker::Status';
  $status->phase( $job->_current_phase || '' );
  push @{ $job->_statuslist }, $status;
  if ($status->log) {
      debug GREEN, "\N{LEFTWARDS BLACK ARROW} ", BRIGHT_GREEN, '(', $status->status, ') ', GREEN, $status->log, RESET;
  }
}

=head1 ADDITIONAL COLUMNS

Columns which exist in this class but are not in
L<App::Netdisco::DB::Result::Admin> class.

=head2 id

Alias for the C<job> column.

=cut

sub id { (shift)->job }

=head2 extra

Alias for the C<subaction> column.

=cut

sub extra { (shift)->subaction }

=head2 only_namespace

Action command from the user can be an action name or the action name plus one
child namespace in the form: "C<action::child>". This slot stores the C<child>
component of the command so that C<action> is backwards compatible with
Netdisco.

=head2 job_priority

When selecting jobs from the database, some types of job are higher priority -
usually those submitted in the web interface by a user, and those making
changes (writing to) the device. This slot stores a number which is the
priority of the job and is used by L<MCE> when managing its job queue.

=cut

true;