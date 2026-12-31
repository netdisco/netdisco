package App::Netdisco::Web::Plugin::Search::Device;

use Dancer ':syntax';
use Dancer::Plugin::DBIC;
use Dancer::Plugin::Auth::Extensible;

use List::MoreUtils ();

use App::Netdisco::Web::Plugin;

my @DEFAULT_FIELDS = qw/ip dns name location model os_ver serial chassis_id/;

# the last known good SNMP read community is a credential, so it is never
# offered to a caller, whatever they ask for
my %SECRET_FIELDS = map {$_ => 1} qw/snmp_comm/;

# not a Device column: it is selected from the joined community table
my $AUTH_TAG_FIELD = 'device_auth_tag';

# Postgres folds an unquoted identifier to lower case over ASCII alone, and
# its lexer takes only ASCII whitespace around one, so a name is matched the
# way the database would have read it and no more widely
sub _folded_name {
    my $name = shift;
    $name =~ s/\A[ \t\n\r\f\x0B]+//;
    $name =~ s/[ \t\n\r\f\x0B]+\z//;
    $name =~ tr/A-Z/a-z/;
    return $name;
}

# the same as split /\s*,\s*/, in time proportional to the length
sub _split_on_commas {
    my @parts = split /,/, shift, -1;
    s/\s+\z// for @parts[0 .. $#parts - 1];
    s/\A\s+// for @parts[1 .. $#parts];
    pop @parts while @parts and not length $parts[-1];
    return @parts;
}

# resolve the caller's "fields" into a SELECT list, or nothing at all if it
# names anything which is not a selectable Device column
sub _requested_fields {
    my ($result_source, $fields) = @_;

    my @selectable = grep { ! $SECRET_FIELDS{$_} } $result_source->columns;
    my %canonical = map {(_folded_name($_) => $_)} @selectable, $AUTH_TAG_FIELD;

    my @asked = $fields eq 'all' ? @selectable
              : $fields          ? _split_on_commas($fields)
              :                    @DEFAULT_FIELDS;

    my $want_tag = List::MoreUtils::any { $_ eq $AUTH_TAG_FIELD } @asked;
    my @labels = grep { $_ ne $AUTH_TAG_FIELD } @asked;

    return if List::MoreUtils::any { ! $canonical{ _folded_name($_) } } @labels;

    # each field keeps for its key the name the caller sent, which the label
    # form holds on the perl side, while the database is only ever asked for
    # the column that name matched
    my @cols = map {
        my $column = $canonical{ _folded_name($_) };
        ($_ eq $column) ? $column : { $_ => "me.$column" }
    } @labels;

    # a "fields" which is given but names no column of its own selected every
    # column before this list existed, so it still selects every one it may
    return {
      columns  => (@cols ? \@cols : $fields ? \@selectable : [@DEFAULT_FIELDS]),
      want_tag => $want_tag,
    };
}

register_search_tab({
    tag => 'device',
    label => 'Device',
    provides_csv => 1,
    api_endpoint => 1,
    api_parameters => [
      q => {
        description => 'Partial match of Device contact, serial, chassis ID, module serials, location, name, description, dns, or any IP alias. Optional if "limit" and "offset" are both given, to return all devices.',
      },
      name => {
        description => 'Partial match of the Device name',
      },
      location => {
        description => 'Partial match of the Device location',
      },
      dns => {
        description => 'Partial match of any of the Device IP aliases',
      },
      ip => {
        description => 'IP or IP Prefix within which the Device must have an interface address',
      },
      description => {
        description => 'Partial match of the Device description',
      },
      mac => {
        description => 'MAC Address of the Device or any of its Interfaces',
      },
      model => {
        description => 'Exact match of the Device model',
      },
      os => {
        description => 'Exact match of the Device operating system',
      },
      os_ver => {
        description => 'Exact match of the Device operating system version',
      },
      vendor => {
        description => 'Exact match of the Device vendor',
      },
      layers => {
        description => 'OSI Layer which the device must support',
      },
      matchall => {
        description => 'If true, all fields (except "q") must match the Device',
        type => 'boolean',
        default => 'false',
      },
      fields => {
        description => 'Comma-separated list of fields to return. Default: ip,dns,name,location,model,os_ver,serial,chassis_id. Any Device table column except snmp_comm is valid (e.g. vendor,os,layers,last_discover,last_macsuck,last_arpnip), and any other name is an error. Each field is returned under the name you gave it. Use "all" for every column except snmp_comm, which is never returned. Extra join: device_auth_tag.',
      },
      seeallcolumns => {
        description => 'Deprecated, use fields=all instead. If true and "fields" is not given, all columns of the Device will be shown.',
        type => 'boolean',
        default => 'false',
      },
      limit => {
        description => 'Maximum number of devices to return. Required, along with "offset", if neither "q" nor any filter parameter is given.',
      },
      offset => {
        description => 'Number of devices to skip (for paging). Default: 0.',
      },
    ],
});

# the tags that device_auth has now
sub _current_auth_tags {
    return map {( $_->{tag} => 1 )}
           grep { ref {} eq ref $_ and defined $_->{tag} and length $_->{tag} }
           @{ setting('device_auth') || [] };
}

# only a tag that device_auth has now is shown
sub _keep_current_auth_tags {
    my %current = _current_auth_tags();
    foreach my $row (@_) {
        next unless defined $row->{device_auth_tag};
        $row->{device_auth_tag} = undef unless $current{ $row->{device_auth_tag} };
    }
    return;
}

# device with various properties or a default match-all
get '/ajax/content/search/device' => require_login sub {
    my $has_opt = List::MoreUtils::any { param($_) }
      qw/name location dns ip description model os os_ver vendor layers mac/;

    my $fields = param('fields') || (param('seeallcolumns') ? 'all' : '');

    my $rs_columns = schema(vars->{'tenant'})->resultset('Device');
    my $select = _requested_fields( $rs_columns->result_source, $fields );
    send_error( 'Unknown field requested in "fields" - only Device table'
      .' columns, except snmp_comm, and device_auth_tag may be asked for', 400 )
      if ! $select;

    $rs_columns = $rs_columns->columns( $select->{columns} );
    $rs_columns = $rs_columns->search(undef, {
      join => 'community',
      # not the tag of an entry that has only a community
      '+columns' => [{ device_auth_tag =>
        \'CASE WHEN community.snmp_auth_tag_read = me.snmp_comm THEN NULL ELSE community.snmp_auth_tag_read END' }],
    }) if $select->{want_tag};

    my $rs;
    if ($has_opt) {
        $rs = $rs_columns->search_by_field( scalar params );
    }
    elsif (param('q')) {
        $rs = $rs_columns->search_fuzzy( param('q') );
    }
    elsif (defined param('limit') and defined param('offset')) {
        $rs = $rs_columns->search(undef, { order_by => [qw/me.dns me.ip/] });
    }
    else {
        send_error( 'Missing query - provide "q", a filter parameter,'
          .' or both "limit" and "offset"', 400 );
    }

    my $limit  = param('limit');
    my $offset = param('offset');

    if ($limit or $offset) {
        # paginate on device ip before with_times/with_module_serials: combining
        # LIMIT with the module_serials has_many join forces DBIC to wrap the
        # query in a subquery, which cannot re-express with_times' raw-SQL
        # computed columns (eg. me.creation) in the outer SELECT, and crashes
        my @page_ips = $rs->search(undef, {
          columns => ['ip'],
          ($limit  ? (rows   => int($limit))  : ()),
          ($offset ? (offset => int($offset)) : ()),
        })->get_column('ip')->all;
        return unless @page_ips;

        $rs = $rs_columns->search({ 'me.ip' => { -in => \@page_ips } },
                                   { order_by => [qw/me.dns me.ip/] });
    }

    my @results = $rs->with_times->with_module_serials # must come after search_fuzzy
                     ->hri->all;
    return unless scalar @results;

    # deduplicate the results as no longer distinct after with_module_serials
    my %seen = ();
    @results = grep { ! $seen{$_->{ip}}++ } @results;
    _keep_current_auth_tags(@results) if $select->{want_tag};

    # flatten device serial, device chassis_id, and module serial(s), and deduplicate
    map {$_->{module_serials} = [ List::MoreUtils::uniq
                                  sort
                                  grep {length}
                                  grep {defined} (
                                    $_->{serial},
                                    $_->{chassis_id},
                                    ( map { $_->{serial} }
                                          @{ $_->{module_serials} } )
                                  )
                                ]} @results;

    if ( request->is_ajax ) {
        my $json = to_json( \@results );
        template 'ajax/search/device.tt', { results => $json }, { layout => 'noop' };;
    }
    else {
        header( 'Content-Type' => 'text/comma-separated-values' );
        template 'ajax/search/device_csv.tt', { results => \@results, }, { layout => 'noop' };
    }
};

1;
