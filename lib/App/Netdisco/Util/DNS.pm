package App::Netdisco::Util::DNS;

use strict;
use warnings;
use Dancer ':script';

use Net::DNS;
use Scalar::Util qw/blessed reftype/;
use NetAddr::IP::Lite ':lower';

use base 'Exporter';
our @EXPORT = ();
our @EXPORT_OK = qw/hostname_from_ip ipv4_from_hostname is_address_text is_host_text/;
our %EXPORT_TAGS = (all => \@EXPORT_OK);

=head1 NAME

App::Netdisco::Util::DNS

=head1 DESCRIPTION

A set of helper subroutines to support parts of the Netdisco application.

There are no default exports, however the C<:all> tag will export all
subroutines.

=head1 EXPORT_OK

=head2 hostname_from_ip( $ip, \%opts? )

Given an IP address (either IPv4 or IPv6), return the canonical hostname.

C<< %opts >> can override the various timeouts available in
L<Net::DNS::Resolver>:

=over 4

=item C<tcp_timeout>: 120 (seconds)

=item C<udp_timeout>: 30 (seconds)

=item C<retry>: 4 (attempts)

=item C<retrans>: 5 (timeout)

=back

Returns C<undef> if no PTR record exists for the IP.

=cut

sub hostname_from_ip {
  my ($ip, $opts) = @_;
  return unless $ip;
  my $skip = setting('dns')->{'no'};
  my $ETCHOSTS = setting('dns')->{'ETCHOSTS'};

  return if check_acl_no_ipaddr_only($ip, $skip);

  # check /etc/hosts file and short-circuit if found
  foreach my $name (reverse sort keys %$ETCHOSTS) {
      if ($ETCHOSTS->{$name}->[0]->[0] eq $ip) {
          return $name;
      }
  }

  my $res = Net::DNS::Resolver->new;
  $res->tcp_timeout($opts->{tcp_timeout} || 120);
  $res->udp_timeout($opts->{udp_timeout} || 30);
  $res->retry($opts->{retry} || 4);
  $res->retrans($opts->{retrans} || 5);
  my $query = $res->search($ip);

  if ($query) {
      foreach my $rr ($query->answer) {
          next unless $rr->type eq "PTR";
          return $rr->ptrdname;
      }
  }

  return undef;
}

=head2 is_address_text( $text )

True if C<$text> has the characters of an IP address, prefix or range alone.
Check this before passing text to L<NetAddr::IP>, which looks up anything else as
a host name.

=cut

sub is_address_text {
  my $text = shift;
  return ((defined $text
    and $text =~ m{\A(?:[0-9./-]+|[0-9a-f./-]*:[0-9a-f:./-]*)\z}i) ? 1 : 0);
}

=head2 is_host_text( $text )

True if C<$text> has the form of a host name or is an IP address: letters,
digits, dots, hyphens and underscores, beginning and ending with a letter or
digit, or an IPv6 address. Check this before writing a device's name to a file
which is read line by line or field by field.

=cut

sub is_host_text {
  my $text = shift;
  return 0 unless defined $text;
  return 1 if $text =~ m{\A[a-z0-9](?:[a-z0-9._-]*[a-z0-9])?\z}i;
  return (($text =~ m{\A[0-9a-f.]*:[0-9a-f:.]*\z}i and NetAddr::IP::Lite->new($text)) ? 1 : 0);
}

=head2 ipv4_from_hostname( $name, \%opts? )

Given a host name will return the first IPv4 address.

Takes the same C<%opts> as C<hostname_from_ip>, and without them uses the
resolver's own defaults. A web request should pass some, to keep it short.

Returns C<undef> if no A record exists for the name.

=cut

sub ipv4_from_hostname {
  my ($name, $opts) = @_;
  return undef unless $name;
  my $ETCHOSTS = setting('dns')->{'ETCHOSTS'};

  # check /etc/hosts file and short-circuit if found
  if (exists $ETCHOSTS->{$name} and $ETCHOSTS->{$name}->[0]->[0]) {
      my $ip = NetAddr::IP::Lite->new($ETCHOSTS->{$name}->[0]->[0]);
      return $ip->addr if $ip and $ip->bits == 32;
  }

  my $res   = Net::DNS::Resolver->new;
  foreach my $option (qw/tcp_timeout udp_timeout retry retrans/) {
      $res->$option($opts->{$option}) if $opts and $opts->{$option};
  }
  my $query = $res->search($name);

  if ($query) {
      foreach my $rr ($query->answer) {
          next unless $rr->type eq "A";
          return $rr->address;
      }
  }

  return undef;
}

# to avoid circular dependency with App::Netdisco::Util::Permission
# supports IP addresses and CIDR blocks only

# as %IN_GROUP in Util::Permission: a group that refers back to itself
# matches nothing where it recurs
our %IN_GROUP;

my $MAPPED_IPV4 = NetAddr::IP::Lite->new('::ffff:0:0/96');

sub check_acl_no_ipaddr_only {
  my ($thing, $config) = @_;
  return 0 unless defined $thing and defined $config;

  my $real_ip = $thing;
  if (blessed $thing) {
    $real_ip = ($thing->can('alias') ? $thing->alias : (
      $thing->can('ip') ? $thing->ip : (
        $thing->can('addr') ? $thing->addr : $thing )));
  }
  return 0 if !defined $real_ip
    or blessed $real_ip; # class we do not understand

  $config  = [$config] if ref '' eq ref $config;
  if (ref [] ne ref $config) {
    error "error: acl is not a single item or list (cannot compare to $real_ip)";
    return 0;
  }
  my $all  = (scalar grep {$_ eq 'op:and'} @$config);

  # common case of using plain IP in ACL, so string compare for speed
  my $find = (scalar grep {not reftype $_ and $_ eq $real_ip} @$config);
  return 1 if $find and not $all;

  my $addr = NetAddr::IP::Lite->new($real_ip) or return 0;
  # as in Util::Permission: IPv4 items apply to an IPv4-mapped address
  my $mapped = undef;
  if ($addr->bits == 128 and $MAPPED_IPV4->contains($addr)) {
      $mapped = NetAddr::IP::Lite->new(join '.', unpack 'C4', substr $addr->aton, 12);
  }

  INLIST: foreach (@$config) {
      my $item = $_; # must copy so that we can modify safely
      next INLIST if !defined $item or $item eq 'op:and';

      my $neg = ($item =~ s/^!//);

      if ($item =~ m/^group:(.+)$/) {
          my $group = $1;
          # an unknown group matches nothing; reading must not write into config
          my $rules = (setting('host_groups') || {})->{$group} || [];

          my $match = 0;
          if (not $IN_GROUP{$group}) {
              local $IN_GROUP{$group} = 1;
              $match = check_acl_no_ipaddr_only($thing, $rules);
          }

          if ($neg xor $match) {
            return 1 if not $all;
          }
          else {
            return 0 if $all;
          }
          next INLIST;
      }

      if ($item =~ m/[:.]([a-f0-9]+)-([a-f0-9]+)$/i) {
          my $first = $1;
          my $last  = $2;

          my $is_v6 = ($item =~ m/:/);
          my $test  = ((not $is_v6 and $mapped) ? $mapped : $addr);
          my $bits  = ($is_v6 ? 128 : 32);
          next INLIST if $test->bits != $bits and not $all;

          ($first, $last) = (hex $first, hex $last) if $is_v6;
          (my $header = $item) =~ s/[:.][^:.]+$//;

          # the whole range decides, and only then is the item negated
          my $in_range = 0;
          foreach my $part ($first .. $last) {
              my $ip = NetAddr::IP::Lite->new($is_v6
                ? sprintf('%s:%x/128', $header, $part) : "${header}.${part}/32") or next;
              next unless $ip == $test;
              $in_range = 1;
              last;
          }

          if ($neg xor $in_range) {
            return 1 if not $all;
          }
          else {
            return 0 if $all;
          }
          next INLIST;
      }

      # could be something in error, and IP/host is only option left
      next INLIST if ref $item;

      my $ip = NetAddr::IP::Lite->new($item)
        or next INLIST;
      my $test = (($mapped and $ip->bits == 32) ? $mapped : $addr);
      next INLIST if $ip->bits != $test->bits and not $all;

      if ($neg xor ($ip->contains($test))) {
        return 1 if not $all;
      }
      else {
        return 0 if $all;
      }
      next INLIST;
  }

  return ($all ? 1 : 0);
}

1;
