#!/usr/bin/env perl

# Some switches leave the chassis entPhysicalName empty (ExtremeXOS X435,
# snmp-info#718), so a Device Details column built from device_module.name
# alone was blank for them. The chassis description is the fallback. Not
# fixed in SNMP::Info: the Modules tab prints "description (name)", so a
# copied name would show the model twice there.

use strict;
use warnings;

use Test::More 0.88;
use YAML::XS ();

my $config = YAML::XS::LoadFile('share/config.yml');
my %reports = map { $_->{tag} => $_ } @{ $config->{system_reports} };

foreach my $tag (qw/deviceinventory devicesmissingmodeloros/) {
  subtest "${tag}__chassis_name_empty__device_details_falls_back_to_description" => sub {
    my $query = $reports{$tag}{query};
    ok $query, 'the report exists' or return;
    like $query,
      qr/dm\.class = 'chassis' THEN COALESCE\(NULLIF\(dm\.name, ''\), dm\.description\)/,
      'device_details uses the name, or the description when the name is empty';
    unlike $query, qr/THEN dm\.name\s*$/m, 'no bare dm.name left';
  };
}

done_testing;
