#!/usr/bin/env perl

# For a user without the admin role, a second copy of a waiting job is refused, and
# so is any job over nonadmin_job_limit.
#
# The table is faked with the few conditions that the check uses.
# The last cases build the SQL of the check from the schema classes, without a
# connection.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Web::AdminTask ();
use Dancer qw/:script !pass/;

config->{logger} = 'null';
is setting('nonadmin_job_limit'), 100, 'nonadmin_job_limit__as_shipped__is_100';

my ($user, $is_admin, @jobs, %put_off);

{ package FakeJobs;
  sub new { my $class = shift; return bless [@_], $class }
  sub resultset { return $_[0] }
  sub search {
    my ($self, $where) = @_;
    my @found = @$self;
    foreach my $key (keys %$where) {
      my $want = $where->{$key};
      (my $column = $key) =~ s/^me\.//;
      @found = grep {
          $key eq '-exists'    ? $put_off{ $_->{device} }
        : ref $want && $want->{-in} ? in($_->{$column}, $want->{-in})
        : ref $want && $want->{-not_in} ? !in($_->{$column}, $want->{-not_in})
        : ref $want            ? defined $_->{$column}
        : defined $want        ? defined $_->{$column} && $_->{$column} eq $want
        :                        !defined $_->{$column}
      } @found;
    }
    return FakeJobs->new(@found);
  }
  sub in { my ($value, $list) = @_; return scalar grep { $_ eq $value } @$list }
  # read again, as DBIx::Class does, so without a row that was updated since
  sub count { return scalar grep { $_->{status} eq 'queued' } @{ $_[0] } }
  sub get_column { return FakeColumn->new(map { $_->{ $_[1] } } @{ $_[0] }) }
  sub update { my ($self, $values) = @_; @$_{ keys %$values } = values %$values for @$self }
  package FakeColumn;
  sub new { my $class = shift; return bless [@_], $class }
  sub all { return @{ $_[0] } }
}

{
  no warnings qw/redefine prototype/;
  *App::Netdisco::Web::AdminTask::schema = sub { return FakeJobs->new(@jobs) };
  *App::Netdisco::Web::AdminTask::user_has_role = sub { return $is_admin };
  *App::Netdisco::Web::AdminTask::session = sub { return $user };
}

my $id = 0;
sub job {
  my ($device, $username, %other) = @_;
  return { job => ++$id, device => $device, username => $username, action => 'discover',
           status => 'queued', backend => undef, %other };
}

sub refusal { return App::Netdisco::Web::AdminTask::nonadmin_job_refusal(@_) }

$user = 'alice';
config->{nonadmin_job_limit} = 3;

@jobs = ();
is refusal('discover', '192.0.2.1'), undef, 'nonadmin_job_refusal__empty_queue__is_undef';

@jobs = (job('192.0.2.1', 'alice'));
is refusal('discover', '192.0.2.1'), 409, 'nonadmin_job_refusal__own_copy_waiting__is_409';
is refusal('arpnip', '192.0.2.1'), undef, 'nonadmin_job_refusal__other_action__is_undef';
is refusal('discover', '192.0.2.2'), undef, 'nonadmin_job_refusal__other_device__is_undef';

@jobs = (job('192.0.2.1', 'bob'));
is refusal('discover', '192.0.2.1'), 409, 'nonadmin_job_refusal__copy_of_other_user__is_409';

@jobs = (job('192.0.2.1', undef));
is refusal('discover', '192.0.2.1'), undef,
  'nonadmin_job_refusal__scheduled_copy_waiting__is_undef';

@jobs = (job('192.0.2.1', 'alice', backend => 'poller'));
is refusal('discover', '192.0.2.1'), undef, 'nonadmin_job_refusal__copy_is_running__is_undef';

@jobs = (job('192.0.2.1', 'alice'));
%put_off = ('192.0.2.1' => 1);
is refusal('discover', '192.0.2.1'), undef, 'nonadmin_job_refusal__copy_was_put_off__is_undef';
is $jobs[0]{status}, 'info', 'nonadmin_job_refusal__copy_was_put_off__takes_it_out_of_the_queue';

@jobs = (job('192.0.2.1', 'root'), map { job("192.0.2.$_", 'alice') } 2 .. 4);
is refusal('discover', '192.0.2.1'), 429, 'nonadmin_job_refusal__put_off_copy_and_at_the_limit__is_429';
is $jobs[0]{status}, 'queued', 'nonadmin_job_refusal__refused_at_the_limit__leaves_the_copy_queued';
@jobs = map { job("192.0.2.$_", 'alice') } 1 .. 3;
is refusal('discover', '192.0.2.1'), undef,
  'nonadmin_job_refusal__own_put_off_copy_and_at_the_limit__is_undef';
%put_off = ();

@jobs = (job('192.0.2.1', 'root', subaction => 'snmptimeout=9'));
is refusal('discover', '192.0.2.1'), undef, 'nonadmin_job_refusal__copy_with_options__is_another_job';

@jobs = map { job("192.0.2.$_", 'alice') } 1 .. 3;
is refusal('discover', '192.0.2.9'), 429, 'nonadmin_job_refusal__at_the_limit__is_429';
$user = 'bob';
is refusal('discover', '192.0.2.9'), undef, 'nonadmin_job_refusal__limit_of_other_user__is_undef';
$is_admin = 1;
is refusal('discover', '192.0.2.1'), undef, 'nonadmin_job_refusal__admin__is_undef';
$is_admin = 0;

@jobs = map { job("192.0.2.$_", 'bob', action => 'portcontrol') } 1 .. 5;
is refusal('discover', '192.0.2.9'), undef, 'nonadmin_job_refusal__port_changes__do_not_count';

config->{nonadmin_job_limit} = 0;
@jobs = map { job("192.0.2.$_", 'bob') } 1 .. 5;
is refusal('discover', '192.0.2.9'), undef, 'nonadmin_job_refusal__zero__is_no_limit';

# what each query of the check asks: its SQL and its bound values
my @asked;
{
  # (the version check is what would connect)
  my $schema = App::Netdisco::DB->connect('dbi:Pg:dbname=none', undef, undef, { ignore_version => 1 });
  my $note = sub { my ($sql, @bind) = @{ ${ $_[0]->as_query } }; push @asked, [$sql, map { $_->[1] } @bind] };
  no warnings 'redefine';
  local *App::Netdisco::Web::AdminTask::schema = sub { return $schema };
  local *DBIx::Class::ResultSetColumn::all = sub { $note->(@_); return (7, 9) };
  local *DBIx::Class::ResultSet::count = sub { $note->(@_); return 2 };
  local *DBIx::Class::ResultSet::update = sub { $note->(@_); return 1 };

  $user = 'alice';
  config->{nonadmin_job_limit} = 3;
  config->{nonadmin_actions} = [qw/discover arpnip/];
  is refusal('discover', '192.0.2.1'), undef, 'nonadmin_job_refusal__real_schema__builds_each_query';
}

sub asks {
  my ($query, $name, $values, @parts) = @_;
  my ($sql, @bound) = @{ $query || [''] };
  foreach my $part (@parts) {
    # however the SQL is spaced
    my $pattern = join '\s*', map { quotemeta } split m/ /, $part;
    like $sql, qr/ FROM admin me WHERE .*$pattern/, "nonadmin_job_refusal__${name}__has $part";
  }
  is_deeply \@bound, $values, "nonadmin_job_refusal__${name}__binds_these_values";
}

my @same = ('action = ?', 'device = ?', 'me.backend IS NULL', 'port IS NULL', 'status = ?',
            'subaction IS NULL', 'username IS NOT NULL');
asks($asked[0], 'copies_put_off', ['discover', '192.0.2.1', 'queued'], @same,
  'EXISTS (SELECT 1 FROM device_skip ds WHERE ds.device = me.device AND ds.last_defer >= me.entered)');
asks($asked[1], 'copies_waiting', ['discover', '192.0.2.1', 'queued'], @same);
unlike $asked[1][0], qr/EXISTS/, 'nonadmin_job_refusal__copies_waiting__counts_those_put_off_too';
asks($asked[2], 'jobs_of_the_user', ['discover', 'arpnip', 7, 9, 'queued', 'alice'],
  'action IN ( ?, ? )', 'job NOT IN ( ?, ? )', 'me.backend IS NULL', 'status = ?', 'username = ?');
asks($asked[3], 'copies_taken_out', [7, 9, 'queued'],
  'backend IS NULL', 'job IN ( ?, ? )', 'status = ?');
is scalar @asked, 4, 'nonadmin_job_refusal__real_schema__asks_four_times';

my $source = do { open my $fh, '<', $INC{'App/Netdisco/Web/AdminTask.pm'} or die $!; local $/; <$fh> };
my ($routes) = ($source =~ m/^if \(setting\('enable_nonadmin_actions'\)\) \{(.*?)^\}/ms);
is scalar(() = $routes =~ m/nonadmin_job_refusal\(/g), 2,
  'nonadmin_routes__ajax_and_post__both_check_the_limit';

my $script = do { open my $fh, '<', 'share/public/javascripts/netdisco.js' or die $!; local $/; <$fh> };
like $script, qr/status === $_\)/, "netdisco_js__refusal_${_}__has_its_own_message" for 409, 429;

done_testing;
