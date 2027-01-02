#!/usr/bin/env perl

# #1918: the statistics counted each port that has an access point as one
# access point, so one with two uplinks, or seen from two switches, was
# counted twice.
#
# The count is checked against rows for documentation addresses, in a
# transaction that is rolled back. Without a database only the query text is.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} ||= '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Util::Statistics ();
use Dancer::Plugin::DBIC 'schema';

sub waps { return App::Netdisco::Util::Statistics::_wap_count_query(shift) }

# never connects, but a join is only written out for a schema with a storage
my ($sql) = @{ ${ waps(App::Netdisco::DB->connect('dbi:Pg:')) } };
like $sql, qr/COUNT\(\s*DISTINCT\b.*remote_id/i, 'wapCount__query__counts_neighbor_ids';
like $sql, qr/WHERE\b.*remote_is_wap/i, 'wapCount__query__only_access_points';

my $schema = eval {
  my $s = schema('netdisco');
  $s->storage->dbh_do(sub { $_[1]->do('SELECT 1 FROM device_port LIMIT 0') });
  $s;
};

SKIP: {
  skip 'no usable netdisco database', 6 if not $schema;

  my $count = sub {
    my ($query, @bind) = @{ ${ waps($schema) } };
    return $schema->storage->dbh_do(sub {
      return ($_[1]->selectrow_array("SELECT $query", undef, map { $_->[1] } @bind))[0];
    });
  };

  my $added_by = sub {
    my $before = $count->();
    foreach my $row (@_) {
      my ($ip, $port, $id, $is_wap) = @$row;
      $schema->resultset('DevicePort')->create({ ip => $ip, port => $port, remote_id => $id });
      $schema->resultset('DevicePortProperties')->create({ ip => $ip, port => $port, remote_is_wap => $is_wap });
    }
    return $count->() - $before;
  };

  eval {
    $schema->txn_do(sub {
      is $added_by->(['192.0.2.1', 'Gi1', 'xt380-ap1', 1], ['192.0.2.1', 'Gi2', 'xt380-ap1', 1]), 1,
        'wapCount__two_uplinks__is_one';
      is $added_by->(['192.0.2.2', 'Gi1', 'xt380-ap1', 1]), 0, 'wapCount__seen_from_another_switch__is_still_one';
      is $added_by->(['192.0.2.2', 'Gi2', 'xt380-ap2', 1]), 1, 'wapCount__another_access_point__is_counted';
      is $added_by->(['192.0.2.2', 'Gi3', undef, 1], ['192.0.2.2', 'Gi4', '', 1]), 2,
        'wapCount__no_id__counts_each_port';
      is $added_by->(['192.0.2.2', 'Gi5', 'xt380-switch', 0]), 0, 'wapCount__other_neighbor__is_not_counted';
      die "rollback\n";
    });
  };
  like $@, qr{rollback}, 'wapCount__rows__were_rolled_back';
}

done_testing;
