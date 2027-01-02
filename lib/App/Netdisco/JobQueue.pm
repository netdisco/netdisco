package App::Netdisco::JobQueue;

use Dancer qw/:moose :syntax :script/;

BEGIN {
  $ENV{ND_QUEUE_ENGINE} ||=
    setting('workers') ? setting('workers')->{queue} : 'PostgreSQL';
}

use Module::Load ();
Module::Load::load
  'App::Netdisco::JobQueue::' . $ENV{ND_QUEUE_ENGINE} => ':all';

use base 'Exporter';
our @EXPORT = ();
our @EXPORT_OK = qw/
  jq_warm_thrusters
  jq_getsome
  jq_locked
  jq_queued
  jq_waiting
  jq_lock
  jq_defer
  jq_retry
  jq_complete
  jq_log
  jq_userlog
  jq_insert
  jq_delete
/;
our %EXPORT_TAGS = ( all => \@EXPORT_OK );

=head1 NAME

App::Netdisco::JobQueue

=head1 DESCRIPTION

Interface for Netdisco job queue.

There are no default exports, however the C<:all> tag will export all
subroutines.

=head1 EXPORT_OK

=head2 jq_getsome( $num, [ actions => \@actions, only => 1 ] )

Returns a list of randomly selected queued jobs, at most C<$num> of them. Jobs
are returned as objects which implement the Netdisco job instance interface
(see below).

With C<actions>, jobs for those actions are left out. With C<only> as well,
only jobs for those actions are returned. This is how the backend gives each
of its worker queues (see C<workers.queues>) its own jobs.

=head2 jq_locked()

Returns the list of jobs currently booked out to this processing node (denoted
by the local hostname). Jobs are returned as objects which implement the
Netdisco job instance interface (see below).

=head2 jq_queued( $job_type )

Returns a list of IP addresses of devices which currently have a job of the
given C<$job_type> queued (e.g. C<discover>, C<arpnip>, etc).

=head2 jq_waiting( $job_type )

As C<jq_queued>, but leaves out jobs that a backend has started.

=head2 jq_warm_thrusters()

Performs initialisation of the Job Queue backend.

=head2 jq_log()

Returns a list of the most recent jobs as defined in C<jobs_qdepth> from the
queue. Jobs are returned as objects which implement the Netdisco job instance
interface (see below).

=head2 jq_userlog( $user )

Returns a list of jobs which have been entered into the queue by the passed
C<$user>. Jobs are returned as objects which implement the Netdisco job
instance interface (see below).

=head2 jq_lock( $job )

Marks a job in the queue as booked out to this processing node (denoted by the
local hostname). The C<$job> parameter must be an object which implements the
Netdisco job instance interface (see below).

Returns true if successful else returns false.

=head2 jq_defer( $job )

Marks a job in the queue as available for taking. This is usually done after a
job is booked but the processing node changes its mind and decides to return
the job to the queue. The C<$job> parameter must be an object which implements
the Netdisco job instance interface (see below).

Returns true if successful else returns false.

=head2 jq_retry( @ips )

Lets each backend try the given devices again, where it has stopped after
C<max_deferrals> failed connections and the last one is at least a fourteenth
of C<retry_after> ago (half a day, by default). The jobs that are waiting for the
device may then run until one fails to connect. Does not add a job to the queue.

Returns the devices that this changed something for.

=head2 jq_complete( $job )

Marks a job as complete. The C<$job> parameter must be an object which
implements the Netdisco job instance interface (see below). The queue item's
status, log and finished fields will be updated from the passed C<$job>.

Returns true if successful else returns false.

=head2 jq_insert( \%job | [ \%job, \%job ...] )

Adds the passed jobs to the queue.

=head2 jq_delete( $id? )

If passed the ID of a job, deletes it from the queue. Otherwise deletes ALL
jobs from the queue.

=head1 Job Instance Interface

=head2 id (auto)

=head2 entered

=head2 started

=head2 finished

=head2 device

=head2 port

=head2 action

=head2 subaction or extra

=head2 status

=head2 username

=head2 userip

=head2 log

=head2 debug

=cut

true;
