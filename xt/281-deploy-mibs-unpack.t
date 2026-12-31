#!/usr/bin/env perl

use strict;
use warnings;

use Test::More 0.88;
use Archive::Extract;
use Archive::Tar;
use Archive::Tar::Constant 'SYMLINK';
use File::Copy ();
use File::Path ();
use File::Slurper qw/read_binary write_binary/;
use File::Spec::Functions qw/catfile updir/;
use File::Temp ();
use FindBin;
use Path::Class;
use Text::Balanced 'extract_bracketed';

$Archive::Extract::PREFER_BIN = 1; # as the script sets it

# deploy_mibs unpacks the MIBs archive aside and installs its MIBs folder only,
# because the parent of mibhome is usually the Netdisco home directory. The sub
# is taken from the source, as in xt/227, because the script prompts. The
# stand-ins below keep it off the network and the database.

my $script = catfile($FindBin::Bin, updir(), 'bin', 'netdisco-deploy');
open my $fh, '<', $script or die "cannot read $script: $!";
my $source = do { local $/; <$fh> };
close $fh;

sub sub_body {
  my $name = shift;
  return unless $source =~ /^\s*sub\s+\Q$name\E\s*(?=\{)/mg;
  my ($body) = extract_bracketed(substr($source, pos($source)), '{}');
  return $body;
}

our ($archive, @commands);

package FakeHTTP {
  sub new { return bless {}, shift }
  sub get { return { url => 'https://192.0.2.1/releases/tag/4.999' } }
  sub mirror {
    my ($self, $url, $file) = @_;
    File::Slurper::write_binary("$file", $main::archive);
    return { success => 1 };
  }
}

package FakeSchema {
  sub resultset { return $_[0] }
  sub count { return 1 }
}

package DeployUnderTest {
  use Path::Class;
  use subs 'system';
  our ($home, $verify_SSL);
  sub color { return '' }
  sub schema { return bless {}, 'FakeSchema' }
  sub system { push @main::commands, "@_"; return 0 }
}

my $body = sub_body('deploy_mibs') // '';
$body =~ s/\bHTTP::Tiny\b/FakeHTTP/g;
my $loaded = $body
  && eval "package DeployUnderTest; use strict; use feature 'say'; our (\$home, \$verify_SSL); sub deploy_mibs $body; 1";
BAIL_OUT("cannot load deploy_mibs: $@") unless $loaded;

# a reference is the target of a link
sub archive_of {
  my %content = @_;
  my $tar = Archive::Tar->new;
  foreach my $name (sort keys %content) {
    my $is_link = ref $content{$name};
    $tar->add_data($name, ($is_link ? '' : $content{$name}),
      ($is_link ? { type => SYMLINK, linkname => ${ $content{$name} } } : ()));
  }
  my $tmp = File::Temp->new(SUFFIX => '.tar.gz');
  $tar->write($tmp->filename, COMPRESS_GZIP);
  return read_binary($tmp->filename);
}

# a home directory with a program and the MIBs of an earlier release
sub deploy {
  my $bytes = shift;
  local $archive = $bytes;
  my $tmp = File::Temp->newdir();
  File::Path::make_path("$tmp/perl5/bin", "$tmp/netdisco-mibs/cisco");
  write_binary("$tmp/perl5/bin/netdisco-do", 'installed');
  write_binary("$tmp/netdisco-mibs/VERSION", '4.998');
  write_binary("$tmp/netdisco-mibs/cisco/OLD-MIB", 'old');

  local $DeployUnderTest::home = "$tmp";
  @commands = ();
  my $out = '';
  open my $capture, '>', \$out or die $!;
  my $previous = select $capture;
  my $lived = eval { DeployUnderTest::deploy_mibs(dir("$tmp", 'netdisco-mibs')); 1 };
  my $error = $@;
  select $previous;
  close $capture;
  ok $lived, 'does not die' or diag $error;

  my %found;
  dir("$tmp")->recurse(callback => sub {
    my $entry = shift;
    return if $entry->is_dir;
    $found{ $entry->relative("$tmp")->as_foreign('Unix')->stringify }
      = (-l "$entry" ? 'a link' : read_binary("$entry"));
  });
  return ($out, \%found);
}

subtest 'deploy_mibs__release_archive__replaces_the_mibs_folder' => sub {
  # the ./ is how the netdisco-mibs release workflow names the members
  my ($out, $found) = deploy(archive_of(
    'netdisco-mibs-4.999/./VERSION'        => '4.999',
    'netdisco-mibs-4.999/./cisco/NEW-MIB'  => 'new'));

  is_deeply $found, {
    'perl5/bin/netdisco-do'       => 'installed',
    'netdisco-mibs/VERSION'       => '4.999',
    'netdisco-mibs/cisco/NEW-MIB' => 'new',
  }, 'the new MIBs replace the old ones, and nothing else is left behind';
  like $out, qr/MIBs update complete\./;
  is_deeply \@commands, ['netdisco-do loadmibs --quiet'], 'the object table is loaded';
};

subtest 'deploy_mibs__archive_has_other_files__installs_only_the_mibs' => sub {
  my ($out, $found) = deploy(archive_of(
    'netdisco-mibs-4.999/VERSION' => '4.999',
    'perl5/bin/netdisco-do'       => 'from the archive',
    'other/file'                  => 'from the archive'));

  is_deeply $found, {
    'perl5/bin/netdisco-do' => 'installed',
    'netdisco-mibs/VERSION' => '4.999',
  }, 'the installed program is unchanged and the other files are not kept';
  like $out, qr/MIBs update complete\./;
};

subtest 'deploy_mibs__archive_has_no_mibs_folder__installs_nothing' => sub {
  my %archives = (
    'no folder'           => { 'perl5/bin/netdisco-do' => 'from the archive' },
    'a link in its place' => { 'netdisco-mibs-4.999' => \'../perl5' },
  );

  foreach my $name (sort keys %archives) {
    my ($out, $found) = deploy(archive_of(%{ $archives{$name} }));
    is_deeply $found, {
      'perl5/bin/netdisco-do'       => 'installed',
      'netdisco-mibs/VERSION'       => '4.998',
      'netdisco-mibs/cisco/OLD-MIB' => 'old',
    }, "$name: everything is as it was";
  }
};

done_testing;
