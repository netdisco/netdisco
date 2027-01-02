package App::Netdisco::Util::Configuration;

use Dancer qw/:syntax :script/;

use Hash::Merge::Simple;
use MIME::Base64 'decode_base64';
use Try::Tiny;

use base 'Exporter';
our @EXPORT = ();
our @EXPORT_OK = qw/
  parse_params_to_config
  split_params_to_config
  keep_device_text
  snmp_charset_maps
  read_false_words_as_false
  dns_timeouts
/;
our %EXPORT_TAGS = (all => \@EXPORT_OK);

# k=v,k=v
my $PAIRS = qr/^(?:(?:[^=,]+)=(?:[^=,]+))(?:,(?:[^=,]+)=(?:[^=,]+))*$/;

=head1 CONFIGURATION OVERRIDE

Users can override or add to Netdisco configuration from the command line,
or in a job specification in a configured schedule or API-submitted job.
This in turn overrides the NETDISCO_WITH_CONFIGURATION environment variable.
A job from the web frontend or the API may not override the settings refused
by C<override_is_refused> in L<App::Netdisco::Util::JobAction>.

Configuration is provided to a Job in either the C<port> or C<subaction>
(C<extra>) slots. There is a way to provide configuration when these
slots are also used for job parameters.

Configuration can be provided directly as JSON, as simple "k1=v1,k2=v2"
format (where C<true> and C<false> become 1 and 0), or, when job parameters
are needed, in a JSON dictionary slot
"C<with>" alongside the job parameter in a dictionary slot "C<value>".

When configuration override is provided to BOTH the C<port> and C<subaction>
(C<extra>) slots the BEHAVIOUR IS UNDEFINED. Best to avoid doing that.

Note that earlier behaviour of providing a bare string as a C<device_auth>
tag hint is now unsupported and C<device_auth_tag_hint> setting can be
used instead.

Also note that this implementation precludes providing a dictionary as
the "extra" configuration to any action (as it will be interpreted and
consumed as configuration setting overrides). Lists and strings remain
supported.

For example:

=over 4

=item * C<undef> (changed to empty string if subaction)

=item * C<unchanged>

=item * C<"unchanged">

=item * C<'"unchanged"'>

=item * C<[{"mac": "string", "port": "string"}]>

=item * C<{"mac": "string", "port": "string"}> (unsupported)

=item * C<{"value": [{"mac": "string", "port": "string"}]}>

=item * C<{"value": {"mac": "string", "port": "string"}}>

=item * C<{"value": '{"mac": "string", "port": "string"}'}>

=item * C<{"value": "unchanged", "with": {"snmptimeout": 5000000}}>

=item * C<{"value": "unchanged", "with": '{"snmptimeout": 5000000}'}>

=item * C<{"value": "unchanged", "with": 'snmptimeout=5000000'}>

=item * C<{"snmptimeout": 5000000}>

=item * C<'{"snmptimeout": 5000000}'>

=item * C<snmptimeout=5000000>

=item * C<{"value": "unchanged", "with": "FAILS"}> (unsupported)

=item * C<{"value": "unchanged", "with": ["FAILS"]}> (unsupported)

=back

=head1 snmp_charset_maps( $raw )

Returns the C<snmp_charset> setting as a list of maps from ACL to a list of
charset names, from any of the forms it may be written in: a charset name, a
map whose values are a name or a list, or a list of those maps. Undef,
references and empty names are dropped. Returns C<< [ { 'group:__ANY__' => [] } ] >>
when nothing is left.

=cut

sub snmp_charset_maps {
  my $raw = shift;
  my @maps = (ref [] eq ref $raw) ? @$raw : ($raw);
  my @normalized;

  foreach my $map (@maps) {
    $map = { 'group:__ANY__' => $map } if defined $map and q{} eq ref $map;
    next unless ref {} eq ref $map;
    push @normalized, { map { ($_ => _charset_list($map->{$_})) } keys %$map };
  }

  return scalar @normalized ? \@normalized : [ { 'group:__ANY__' => [] } ];
}

sub _charset_list {
  my ($value) = @_;
  my @names = (ref [] eq ref $value) ? @$value : ($value);
  return [ grep { defined and q{} eq ref $_ and length } @names ];
}

=head1 parse_params_to_config

Takes a defined value, works out what has been provided. If there is
configuration to override it applies that. If there is a residual value
to return, it returns that, otherwise returns undef.

=cut

sub parse_params_to_config {
  my ($actual_value, $overrides) = split_params_to_config(shift);
  merge_into_configuration($overrides) if $overrides;
  return $actual_value;
}

=head1 split_params_to_config

Works out what has been provided as C<parse_params_to_config> does, but
applies nothing. Returns the residual value and a hashref of the
configuration overrides, or undef when there are none.

=cut

sub split_params_to_config {
  my $orig_value = shift;
  return (undef, undef) unless defined $orig_value;

  # value via "schedule:" deployment.yml would already be a Perl struct
  my $struct = (ref $orig_value ne q{} or $orig_value =~ m/^[e.0-9]+$/)
    ? $orig_value
    : try { from_json($orig_value) };
    # reminder: from_json of a "" string returns the string,
    # unquoted string throws error, and unquoted number returns a number.
    # so struct could still be a string, or struct reference, or undef on parse error
  my $came_from_json = (((defined $struct)
    and (ref $orig_value eq q{}) and ($struct ne $orig_value)) ? true : false);

  # case when value is a struct but not config (hashref), just leave it alone
  if ((ref $struct ne q{}) and (ref $struct ne ref {})) {
      return ($orig_value, undef);
  }

  # case when value is an empty string
  if (($orig_value eq q{}) or (defined $struct and $struct eq q{})) {
      return (q{}, undef);
  }

  # finally, we have either a lengthy string or a struct
  my $value = ((defined $struct)
    ? $struct
    : $orig_value);

  # if a lengthy string, it could be k=v config
  if (ref $value eq q{}) {
      if ($value =~ $PAIRS) {
          $value = parse_config_string_to_dict($value);

      }
      else {
          # try to decode base64
          my $decoded = try { from_json(decode_base64($value)) }; # might explode
          if (defined $decoded and ref {} eq ref $decoded) {
              return split_params_to_config($decoded);
          }
          # some other use of subaction (file ref, log comment, etc)
          else {
              return ($value, undef);
          }
      }
  }

  # now value is a hashref, look for with/value setup
  my $actual_value = undef;

  if (exists $value->{value}) {
      # if JSON was thawed from the value, refreeze it
      my $inner = delete $value->{value};
      $actual_value = (((ref $inner ne q{}) and $came_from_json)
        ? to_json($inner) : $inner);
  }

  $value = $value->{'with'} if exists $value->{'with'};
  # we can recurse to decode a stringified JSON 'with'
  my $overrides = ((ref $value eq ref {})
    ? $value : (split_params_to_config($value))[1]);

  return ($actual_value,
    ((ref $overrides eq ref {} and scalar keys %$overrides) ? $overrides : undef));
}

=head1 keep_device_text( $action, $extra )

Returns C<$extra> as C<parse_params_to_config> should read it for C<$action>.
The extra of a C<portname>, C<location> or C<contact> job is text for the
device, but text such as C<Studio=A> reads as a configuration override, which
left no text and emptied the field on the device. For those actions, pairs
which hold no C<value> are returned as an explicit value, which carries no
overrides. All else is returned unchanged, including JSON and
C<value=text,snmptimeout=1>.

=cut

sub keep_device_text {
  my ($action, $extra) = @_;
  return $extra unless $action and $action =~ m/^(?:portname|location|contact)$/;
  return $extra if not defined $extra or ref $extra;

  my $json = try { from_json($extra) };
  my $text = (defined $json ? $json : $extra);
  return $extra if ref $text or $text !~ $PAIRS
    or defined ((split_params_to_config($text))[0]);

  # ASCII, because split_params_to_config reads JSON as UTF-8 bytes
  return to_json({ value => $text }, { ascii => 1 });
}

sub parse_config_string_to_dict {
  my $extra = shift;
  return {} unless
    $extra and (ref $extra eq q{}) and $extra =~ m/=/;

  # must be key1=val1,key2=val2
  my $dict = {};
  my @kvs = split m/,/, $extra;
  foreach my $kv (@kvs) {
      next unless $kv;
      die "bad syntax for subaction, missing =\n" unless $kv =~ m/=/;
      my ($k, $v) = split m/=/, $kv, 2;
      # true and false are words here, so give them their value
      $v = (lc $1 eq 'true' ? 1 : 0) if $v =~ m/^\s*(true|false)\s*$/i;
      $dict->{$k} = $v;
  }

  return $dict;
}

sub merge_into_configuration {
    my $newconfig = shift;
    die "bad configuration format\n" unless ref $newconfig eq ref {};
    my $SETTINGS = config();
    $SETTINGS = Hash::Merge::Simple::merge( $SETTINGS, $newconfig );
    set($_ => $SETTINGS->{$_}) for keys %$newconfig;
}

=head2 read_false_words_as_false( \%config, \%shipped )

YAML reads C<no>, C<off> and a quoted C<false> as text, which would count as
true. For each setting that is true or false in C<%shipped> (the shipped
C<config.yml>, loaded so that its true and false values are
C<JSON::PP::Boolean>), such a word in C<%config> is replaced by 0.

Returns the names of the settings changed, sorted.

=cut

sub read_false_words_as_false {
  my ($config, $shipped) = @_;
  my @changed = ();

  foreach my $name (sort keys %{ $shipped || {} }) {
      next unless ref $shipped->{$name} eq 'JSON::PP::Boolean';
      my $value = $config->{$name};
      next unless defined $value and not ref $value
        and $value =~ m/^(?:no|off|false)$/i;

      $config->{$name} = 0;
      push @changed, $name;
  }

  return @changed;
}

=head2 dns_timeouts( $raw )

Returns the C<timeouts> entry of the C<dns> setting as a list reference, from
a number of seconds or a list of them. Returns undef when it is empty or holds
anything but numbers above zero.

=cut

sub dns_timeouts {
  my $raw = shift;
  my @timeouts = (ref [] eq ref $raw) ? @$raw : ($raw);

  foreach my $timeout (@timeouts) {
      return undef unless defined $timeout and not ref $timeout
        and $timeout =~ m/^[0-9]+(?:\.[0-9]+)?$/ and $timeout > 0;
  }

  return scalar @timeouts ? \@timeouts : undef;
}

true;
