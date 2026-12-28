package App::Netdisco::Util::Worker;

use Dancer ':syntax';
use App::Netdisco::JobQueue 'jq_insert';

use Encode 'encode';
use MIME::Base64 'encode_base64';

use Storable 'dclone';
use Data::Visitor::Tiny;

use base 'Exporter';
our @EXPORT = ('queue_hook', 'strip_bind_values');

sub queue_hook {
  my ($hook, $conf) = @_;

  unless ($conf->{'type'}) {
    warning sprintf ' hooks - missing type in hook config for event "%s", skipping', ($hook || '?');
    return 0;
  }

  unless (lc($conf->{'type'}) =~ m/^(?:http|exec)$/) {
    warning sprintf ' hooks - unknown hook type "%s" for event "%s", skipping', $conf->{'type'}, ($hook || '?');
    return 0;
  }

  my $hook_data = dclone (vars->{'hook_data'} || {});
  my $extra = { action_conf => dclone ($conf->{'with'} || {}),
                event_data  => dclone ($hook_data) };

  # remove scalar references which to_json cannot handle
  visit( $extra->{'event_data'}, sub {
    my ($key, $valueref) = @_;
    $$valueref = '' if ref $$valueref eq 'SCALAR';
  });

  # Extract device IP from hook_data for backend routing
  my $device_ip = $hook_data->{'ip'};

  my $job_spec = {
    action => ('hook::'. lc($conf->{'type'})),
    extra  => encode_base64( encode('UTF-8', to_json( $extra )), '' ),
  };

  # Include device parameter if available for proper backend routing
  $job_spec->{device} = $device_ip if defined $device_ip;

  jq_insert($job_spec);

  return 1;
}

# a database error as its first line and its statement, without the values
sub strip_bind_values {
  my $text = shift;
  return $text if !defined $text or ref $text;

  # a failed insert of many rows ends in a dump of one of them
  if ($text =~ m/ (?:at|in) populate slice:/) {
      my ($error) = split m/\n/, substr($text, 0, $-[0]), 2;
      $error =~ s/\s+\z//;
      return strip_bind_values($error) . ' [row not shown]';
  }

  my ($statement, $values) = ('[for Statement "', ' with ParamValues: ');
  my $from = index($text, $statement);
  return $text if $from < 0;

  my ($error) = split m/\n/, substr($text, 0, $from), 2;
  $error =~ s/\s+\z//;

  # a value may hold either marker, and then the statement cannot be told apart
  my $to = index($text, $values);
  $to = rindex($text, '"]') + 1 if $to < 0;
  return "$error [statement not shown]"
    if $to <= $from or index($text, $statement, $from + 1) >= 0
       or index($text, $values, $to + 1) >= 0;

  return $error .' '. substr($text, $from, $to - $from) .']';
}

true;
