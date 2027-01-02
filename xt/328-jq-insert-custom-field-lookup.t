#!/usr/bin/env perl

# A custom field job is written to the device or port row as it is queued.
# jq_insert looks that row up by column name, with the device and port as text.
# The device is the one get_device gives for that text, as the role and field
# checks of the routes are made on that device.

use strict;
use warnings;
no warnings 'once';

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use JSON::PP ();
use App::Netdisco;
use App::Netdisco::JobQueue::PostgreSQL ();
use Dancer qw/:script !pass/;

no warnings 'redefine'; # Dancer turns every warning back on
config->{logger} = 'null';
config->{defanged_admin} = 'admin';
config->{_inline_actions} = ['cf_owner'];
config->{custom_fields} = { device => [{ name => 'owner' }], device_port => [{ name => 'owner' }] };

my (@finds, @updates);
{ package FakeRow;
  sub make_column_dirty { return }
  sub update { push @updates, $_[1]; return $_[0] }
  sub discard_changes { return $_[0] }
  package FakeSchema;
  sub txn_do { return $_[1]->() }
  sub resultset { return bless { name => $_[1] }, 'FakeRows' }
  package FakeRows;
  sub find { my $self = shift; push @finds, [$self->{name}, @_]; return bless {}, 'FakeRow' }
}
*App::Netdisco::JobQueue::PostgreSQL::schema = sub { return bless {}, 'FakeSchema' };

# address sent => [ address of the device that get_device gives, whether stored ]
my (%resolves_to, @resolved);
{ package FakeDevice;
  sub ip { return $_[0]->{ip} }
  sub in_storage { return $_[0]->{stored} }
}
*App::Netdisco::JobQueue::PostgreSQL::get_device = sub {
  my $sent = shift;
  push @resolved, $sent;
  my ($ip, $stored) = @{ $resolves_to{$sent} || [$sent, 1] };
  return bless { ip => $ip, stored => $stored }, 'FakeDevice';
};

sub lookup {
  my %job = @_;
  @finds = @updates = @resolved = ();
  my $queued = App::Netdisco::JobQueue::PostgreSQL::jq_insert({ action => 'cf_owner', subaction => 'me', %job });
  return ($queued, @finds);
}

my %shapes = (
  plain_string => sub { '192.0.2.1' },
  array_ref    => sub { ['192.0.2.1'] },
  hash_ref     => sub { { '-ident' => 'x' } },
  json_true    => sub { JSON::PP::true },
);

foreach my $shape (sort keys %shapes) {
  my $value = $shapes{$shape}->();

  subtest "jqInsert__device_is_${shape}__finds_device_by_text" => sub {
    my ($queued, @calls) = lookup(device => $value);
    ok $queued, 'queued';
    is scalar @calls, 1, 'one lookup';
    my ($table, @args) = @{ $calls[0] };
    is $table, 'Device', 'in the device table';
    is_deeply \@args, [{ ip => "$value" }], 'by ip, as text';
    is_deeply [grep { ref } map { values %$_ } grep { ref eq 'HASH' } @args], [], 'no reference in a value';
    is scalar @updates, 1, 'one update';
  };

  subtest "jqInsert__port_is_${shape}__finds_port_by_text" => sub {
    my ($queued, @calls) = lookup(device => '192.0.2.1', port => $value);
    ok $queued, 'queued';
    is scalar @calls, 1, 'one lookup';
    my ($table, @args) = @{ $calls[0] };
    is $table, 'DevicePort', 'in the port table';
    is_deeply \@args, [{ port => "$value", ip => '192.0.2.1' }], 'by port and ip, as text';
    is_deeply [grep { ref } map { values %$_ } grep { ref eq 'HASH' } @args], [], 'no reference in a value';
  };

  subtest "jqInsert__device_of_port_job_is_${shape}__finds_port_by_text" => sub {
    my (undef, @calls) = lookup(device => $value, port => 'Gi0/1');
    is scalar @calls, 1, 'one lookup';
    my (undef, @args) = @{ $calls[0] };
    is_deeply \@args, [{ port => 'Gi0/1', ip => "$value" }], 'by port and ip, as text';
    is_deeply [grep { ref } map { values %$_ } grep { ref eq 'HASH' } @args], [], 'no reference in a value';
  };
}

subtest 'jqInsert__port_called_0__writes_to_the_port' => sub {
  my (undef, @calls) = lookup(device => '192.0.2.1', port => '0');
  is_deeply \@calls, [[ 'DevicePort', { port => '0', ip => '192.0.2.1' } ]], 'not to the device';
};

%resolves_to = ('192.0.2.9' => ['192.0.2.1', 1], '192.0.2.77' => ['192.0.2.77', 0]);

subtest 'jqInsert__device_is_address_listed_by_another_device__writes_to_the_device_checked' => sub {
  my ($queued, @calls) = lookup(device => '192.0.2.9');
  ok $queued, 'queued';
  is_deeply \@calls, [[ 'Device', { ip => '192.0.2.1' } ]], 'the row is that of the device get_device gives';
  is scalar @updates, 1, 'one update';
};

subtest 'jqInsert__port_on_address_listed_by_another_device__writes_to_the_device_checked' => sub {
  my ($queued, @calls) = lookup(device => '192.0.2.9', port => 'Gi0/1');
  ok $queued, 'queued';
  is_deeply \@calls, [[ 'DevicePort', { port => 'Gi0/1', ip => '192.0.2.1' } ]],
    'the port row is on the device get_device gives';
};

subtest 'jqInsert__device_is_not_stored__writes_nothing' => sub {
  my ($queued, @calls) = lookup(device => '192.0.2.77');
  ok !$queued, 'not queued';
  is_deeply [ @calls, @updates ], [], 'no row is looked up or written';
};

subtest 'jqInsert__device_is_a_reference__gives_get_device_text' => sub {
  lookup(device => ['192.0.2.1']);
  is_deeply [grep { ref } @resolved], [], 'no reference reaches get_device';
};

done_testing;
