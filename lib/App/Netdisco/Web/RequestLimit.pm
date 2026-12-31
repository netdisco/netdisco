package App::Netdisco::Web::RequestLimit;

use Dancer ':syntax';

use base 'Exporter';
our @EXPORT_OK = 'request_limit';

my $MAX_FIELDS = 10_000;

=head1 NAME

App::Netdisco::Web::RequestLimit

=head1 DESCRIPTION

Refuses a request body which is over C<request_size_limits> before Dancer reads
it. The web server has saved the body by then, so a proxy in front of it should
have a limit too.

=head1 request_limit( $app )

A Plack middleware. Answers 413 to a request over the limit, which is C<api>
megabytes for JSON sent to the API, and C<default> megabytes for all else.
Also to a form of more than 10,000 fields.

=cut

sub request_limit {
  my $app = shift;

  return sub {
    my $env = shift;
    # chunked requests have a length too, as Starman reads them first
    my $size = do { no warnings 'numeric'; ($env->{CONTENT_LENGTH} || 0) + 0 };

    # the web path and /t/tenant may both come before it
    my $is_api  = (($env->{PATH_INFO} || '') =~ m{/api/});
    my $is_json = (($env->{CONTENT_TYPE} || '') =~ m{^application/json\b}i);
    my $limit   = _limit_for($is_api && $is_json ? 'api' : 'default');

    my $too_big = ($limit and $size > $limit * 1024 * 1024);
    return $app->($env)
      if not $too_big and not ($limit and $size and _has_too_many_fields($env));

    my $message = ($too_big
      ? sprintf('The request is over the limit of %s MB (request_size_limits).', $limit)
      : "The form has more than $MAX_FIELDS fields.");
    $message .= ' Send JSON with Content-Type: application/json for the higher API limit.'
      if $too_big and $is_api and not $is_json;

    return [ 413,
      [ 'Content-Type' => ($is_api ? 'application/json' : 'text/plain') ],
      [ $is_api ? to_json({ error => $message }) : $message ] ];
  };
}

# without keeping the body, and leaving it to be read again
sub _has_too_many_fields {
  my $env = shift;
  my $input = $env->{'psgi.input'};
  my $type  = $env->{CONTENT_TYPE} || '';
  return 0 if $type =~ m{^application/json\b}i or not eval { $input->can('seek') };

  my ($fields, $lines) = (0, 0);
  while ($input->read(my $chunk, 65536)) {
    $fields += ($chunk =~ tr/&;//);
    $lines  += ($chunk =~ tr/\n//);
  }
  $input->seek(0, 0);

  # a multipart form has four lines or more for each field
  return $type =~ m{^multipart/}i ? $lines > 4 * $MAX_FIELDS
       : $type =~ m{urlencoded}i  ? $fields > $MAX_FIELDS
       : 0;
}

sub _limit_for {
  my $limits = setting('request_size_limits');
  my $limit = (ref {} eq ref $limits ? $limits->{ (shift) } : undef);
  return (defined $limit and $limit =~ m/^[0-9]+$/) ? $limit : 0;
}

true;
