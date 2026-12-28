#!/usr/bin/env perl

# A worker limited to a device by its host name makes every discover look that name
# up in DNS. The configuration that ships must not name a host of someone else.

use strict;
use warnings;

use Test::More 0.88;
use YAML::XS ();

my $config = YAML::XS::LoadFile('share/config.yml');
my @settings = qw/worker_plugins extra_worker_plugins python_worker_plugins extra_python_worker_plugins/;

sub flat { return map { ref [] eq ref $_ ? flat(@$_) : $_ } grep { defined } @_ }

foreach my $setting (@settings) {
  my @names = ();
  foreach my $entry (grep { ref {} eq ref $_ } @{ $config->{$setting} || [] }) {
    foreach my $options (grep { ref {} eq ref $_ } values %$entry) {
      push @names, grep { m/\A!?[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,}\z/i } flat(@{$options}{qw/only no/});
    }
  }
  is_deeply \@names, [], "${setting}__as_shipped__names_no_host";
}

ok((scalar grep { not ref $_ and $_ eq 'linter.main' } @{ $config->{python_worker_plugins} }),
  'python_worker_plugins__as_shipped__still_has_the_other_worklets');

done_testing;
