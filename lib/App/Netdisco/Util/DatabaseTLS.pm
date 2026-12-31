package App::Netdisco::Util::DatabaseTLS;

use Dancer ':syntax';

use base 'Exporter';
our @EXPORT = ();
our @EXPORT_OK = qw/database_tls_env/;
our %EXPORT_TAGS = (all => \@EXPORT_OK);

=head1 NAME

App::Netdisco::Util::DatabaseTLS

=head1 EXPORT_OK

=head2 database_tls_env()

Returns environment variables (such as C<PGSSLMODE>) for the TLS options in the
DSN of the default database, for a program that connects to it by itself.

Set them for that program only. libpq reads them in this process too, where
they would apply to tenant and external databases that have other needs.

=cut

sub database_tls_env {
  my $dsn = eval { setting('plugins')->{DBIC}->{'default'}->{dsn} } || '';
  my %env = ();
  foreach my $option (qw/sslmode sslrootcert sslcert sslkey sslcrl/) {
      $env{'PG'. uc $option} = $1
        if $dsn =~ m/(?:^|[:;])\s*$option\s*=\s*([^;]+)/;
  }
  return %env;
}

true;
