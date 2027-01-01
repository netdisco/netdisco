#!/usr/bin/env perl

# psql and the Python worklets get the TLS options in the database DSN, through the
# environment.

use strict;
use warnings;

BEGIN {
  delete @ENV{ grep { m/^PG|^NETDISCO_DB/ } keys %ENV };
  $ENV{DANCER_ENVDIR} = '/dev/null';
  $ENV{PGHOST} = 'db.example.com;sslmode=verify-full;sslrootcert=/etc/ssl/ca.pem';
}

use Test::More 0.88;
use App::Netdisco;

use App::Netdisco::Util::DatabaseTLS 'database_tls_env';

my %tls = database_tls_env();
is $ENV{PGHOST}, 'db.example.com', 'configuration__host_with_options__exports_the_host';
is_deeply \%tls, { PGSSLMODE => 'verify-full', PGSSLROOTCERT => '/etc/ssl/ca.pem' },
  'databaseTlsEnv__options_in_the_dsn__are_returned';
is_deeply [ grep { m/^PGSSL/ } keys %ENV ], [],
  'configuration__tls_options__stay_out_of_connections_to_other_databases';

done_testing;
