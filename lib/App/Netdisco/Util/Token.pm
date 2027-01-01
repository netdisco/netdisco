package App::Netdisco::Util::Token;

use strict;
use warnings;

use Crypt::URandom ();

use base 'Exporter';
our @EXPORT = ();
our @EXPORT_OK = qw/ random_token is_old_session_key ensure_session_key /;
our %EXPORT_TAGS = (all => \@EXPORT_OK);

=head1 NAME

App::Netdisco::Util::Token

=head1 DESCRIPTION

Mints session and API authentication secrets.

There are no default exports, however the C<:all> tag will export all
subroutines.

=head1 EXPORT_OK

=head2 random_token

Returns a 64 character lowercase hexadecimal string from L<Crypt::URandom>,
a different value on every call.

=cut

sub random_token {
  return unpack 'H*', Crypt::URandom::urandom(32);
}

=head2 is_old_session_key( $key )

True for a session key in the older, 32 character format.

=cut

sub is_old_session_key {
  my $key = shift;
  return (defined $key and $key =~ m/^[0-9a-f]{32}$/) ? 1 : 0;
}

=head2 ensure_session_key( $sessions )

Stores a key for web session cookies if there is none, or if the stored one is
in the older format. Returns C<replaced> in the latter case, otherwise C<kept>.

=cut

sub ensure_session_key {
  my $sessions = shift;
  my $row = $sessions->find_or_create(
    {id => 'dancer_session_cookie_key', a_session => random_token()},
    {key => 'primary'},
  );
  return 'kept' unless is_old_session_key($row->get_column('a_session'));

  $row->update({a_session => random_token()});
  return 'replaced';
}

1;
