#!/usr/bin/env -S perl -wT

# 2026-05-26 Sylvain Robitaille: version 1.0?

#  This script attempts to provide the same functionality on
#  Slackware Linux systems as is provided by the anitya script
#  found at https://github.com/fedora-infra/anitya.  That is
#  to say that it queries the software release database at
#  https://release-monitoring.org/ for the latest versions of
#  the software packages that it is configured to report on (note
#  that this script prioritizes known stable versions of software,
#  rather than nightly builds or development releases; I make no
#  promises that this is either similar to or different from how
#  the anitya script behaves), and compares them to the versions
#  installed on one or more local Slackware Linux systems (assuming
#  that the software is installed using Slackware's usual package
#  installation tools, and thus is recorded in /var/log/packages.
#  See https://slackbuilds.org/ for a collection of software build
#  scripts that will build Slackware-like packages of third-party
#  software).  A report is generated when the local versions are
#  found to be out of date.  The intention is to run this from cron
#  on a weekly or monthly basis (even daily seems likely to be overly
#  frequent), giving the system administrator a reasonable chance of
#  keeping locally installed software upt to date.
#
#  THE RATIONALE:
#  Managing numerous third-party software packages installed across a
#  multi-node network is a classic systems administration challenge.
#  Keeping up with new releases quickly becomes unscalable.
#  This script attempts to address that by leveraging the work
#  of Release-Monitoring.org, backed by the Fedora community, its
#  database being actively kept up-to-date by automation and thousands
#  of packagers.
#
#  Anitya is the open-source backend project backing Fedora's
#  upstream tracking. It monitors thousands of project homepages,
#  GitHub, GitLab, and PyPI, mapping them to distribution packages.
#  We can query their API to track the latest release of software
#  packages we want to stay up to date with, formatting the result
#  into a clean text report when versions drift.  When we run from
#  cron, this report will be sent by email to the invoking user.
#
#  SOME CAVEATS:
#  API Name Syncing: Ensure the package name strings used in the
#  configuration file (see below) match exactly how they are registered
#  on Release-Monitoring.org. For example, if a tool is logged under
#  a slightly different name on the platform than the local Slackware
#  package log name, this script likely won't be able to track it.
#  Since we're expecting to deal here with locally built packages
#  for locally installed software, the local system administrator
#  does have some control over the package names ...
#
#  First-Run Sync: The very first time the script runs, it may find
#  quite a few discrepancies if your systems are significantly out
#  of date. Once you bring your core apps up to speed, your weekly /
#  monthly morning email should drop down to just a few crisp lines
#  whenever an actual update drops.
#
#  THE CONFIGURATION FILE:
#  find the line below matching "my $conf_file = ..." and adjust the
#  path to the configuration file for your systems.
#
#  Use short hostnames (assumed to be on the local network, though FQDNs
#  should also work with a minor adjustment to the script), followed
#  by a space-separated list of software packages to monitor on each.
#  The package list is permitted to span multiple lines as outlined
#  in the following example.  Also as demonstrated in the example,
#  shell-style comments and blank lines are permissible.
#
#  # Master Server
#  hostone    package1 package2 package3
#             package4 package5
#             package6
#  
#  # Secondary Node
#  hosttwo    package7 package8


# --- GLOBAL SETTINGS ---
my $DEBUG = 0; # Set to 1 to echo network and parsing logs to
               # terminal. Set to 0 for silent cron runs.

# Clean the Environment Path for Taint compliance
$ENV{'PATH'} = '/bin:/usr/bin:/usr/local/bin';
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};

use strict;
use warnings;
use HTTP::Tiny;
use JSON::PP;
use Sys::Hostname;
use version 0.77;

# Automatically determine the local short hostname
my ($self_hostname) = split(/\./, hostname);

my $conf_file = "./software_monitor.conf";

# Subroutine to evaluate local/remote versions natively from Slackware
# package logs
sub get_local_version {
    my ($host, $package) = @_;
    my $cmd;
    
    # untaint:
    if ( $host =~ /^([\w_\-\.]+)$/ ) { $host = $1 };
    if ( $package =~ /^([\w_\-\.]+)$/ ) { $package = $1 };

    # Isolate the target short hostname to see if it matches the current machine
    my ($target_short_host) = split(/\./, $host);
    
    if ($target_short_host eq $self_hostname) {
        $cmd = "ls /var/log/packages/$package-* 2>/dev/null";
    } else {
        $cmd = "ssh -o ConnectTimeout=5 $host \"ls /var/log/packages/$package-*\" 2>/dev/null";
    }
    # untaint:
    if ( $cmd =~ /^([\w_\-\.\*\/]+)$/ ) { $cmd = $1; }
    
    my $output = `$cmd`;
    return undef unless $output;
    
    # Parse the directory stream layout 
    my ($first_line) = split("\n", $output);
    my @path_parts = split("/", $first_line);
    my $filename = $path_parts[-1];
    chomp($filename);
    
    # Slackware layout extraction: name-version-arch-build
    my $version_part = substr($filename, length($package) + 1);
    my @parts = split("-", $version_part);
    
    if (scalar @parts >= 3) {
        pop @parts; # Discard build
        pop @parts; # Discard arch
        return join("-", @parts); # Clean version string
    }
    return undef;
}

open(my $fh, '<', $conf_file) or die "Could not open config file '$conf_file': $!";

my %systems;
my %unique_packages;
my $current_host = '';

# Step 1: Parse the configuration file (supporting indented multiline
# continuation)
while (my $line = <$fh>) {
    chomp($line);
    $line =~ s/#.*//; # Strip comments
    next if $line =~ /^\s*$/; # Skip completely blank lines
    
    # Check if the line starts with whitespace (continuation line)
    if ($line =~ /^\s+(.+)/) {
        my $package_string = $1;
        if ($current_host) {
            my @pkgs = split(' ', $package_string);
            push @{$systems{$current_host}}, @pkgs if @pkgs;
            $unique_packages{$_} = 1 foreach @pkgs;
        }
    } else {
        # Standard line declaring a host followed by packages
        my ($host, @pkgs) = split(' ', $line);
        if ($host) {
            $current_host = $host; # Update tracking context for
                                   # subsequent lines
            if (@pkgs) {
                push @{$systems{$current_host}}, @pkgs;
                $unique_packages{$_} = 1 foreach @pkgs;
            }
        }
    }
}
close($fh);

# Step 2: Query the Anitya API for each unique package name, noting
# its latest stable version number and homepage if we can find it.
#
my $http = HTTP::Tiny->new(timeout => 5);
my $json = JSON::PP->new;
my %upstream_cache;

foreach my $package (keys %unique_packages) {
    print "[DEBUG] Processing tracking queue for package: '$package'\n" if $DEBUG;

    my $escaped = HTTP::Tiny->www_form_urlencode({ pattern => $package });
    my $anitya_url = "https://release-monitoring.org";
    my $search_endpoint = $anitya_url . '/api/projects/?' . $escaped;

    print "   -> Querying search mapping via: $search_endpoint\n" if $DEBUG;
    my $search_response = $http->get($search_endpoint);

    if ($search_response->{success}) {
        my $search_data = $json->decode($search_response->{content});
        if ($search_data->{projects} && scalar @{$search_data->{projects}} > 0) {
            my $target_id = undef;
            
            # Step A: Isolate the identifier by matching names explicitly
            foreach my $p (@{$search_data->{projects}}) {
                if ($p->{name} eq $package) {
                    $target_id = $p->{id};
                    print "   -> Exact string name match found! Internal ID assigned: $target_id\n" if $DEBUG;
                    last;
                }
            }
            
            # Fall back to the first array index if no perfect name match is found
            unless (defined $target_id) {
                $target_id = $search_data->{projects}[0]{id};
                print "   -> No perfect name match. Falling back to first array index ID: $target_id\n" if $DEBUG;
            }
            
            # Step B: Securely pull authoritative details using the unique ID endpoint
            if ($target_id) {
                my $detail_endpoint = $anitya_url . '/api/project/' . $target_id;
                print "   -> Requesting precise details via: $detail_endpoint\n" if $DEBUG;

                my $detail_response = $http->get($detail_endpoint);
                
                if ($detail_response->{success}) {
                    my $detail_data = $json->decode($detail_response->{content});
                    
                    # 1. Determine the target version (checking stable arrays first)
                    my $target_version = undef;
                    if ($detail_data->{stable_versions} && scalar @{$detail_data->{stable_versions}} > 0) {
                        $target_version = $detail_data->{stable_versions}[0];
                        print "   -> [DEBUG] 'stable_versions' found. Using latest stable: '$target_version'\n" if $DEBUG;
                    } else {
                        $target_version = $detail_data->{version};
                        print "   -> [DEBUG] No stable array. Falling back to default version: '$target_version'\n" if $DEBUG;
                    }
                 
                    # 2. Assign to cache variables if a version string exists
                    if ($target_version) {
                        $upstream_cache{$package} = {
                            version  => $target_version,
                            homepage => $detail_data->{homepage} || 'No homepage link'
                        };
                        print "   -> Successfully cached version: '" . $detail_data->{version} . "'\n" if $DEBUG;
                    }
                } else {
                    print "   [DEBUG] Detail call failed for ID $target_id. HTTP Status: $detail_response->{status}\n" if $DEBUG;
                }
            } else {
                print "   [DEBUG] Matched '$package' but failed to get an id\n" if $DEBUG;
            }
        } else {
            print "   [DEBUG] No results returned from pattern search for '$package'\n" if $DEBUG;
        }
    } else {
        print "   [DEBUG] Search API request failed entirely. HTTP Status: $search_response->{status}\n" if $DEBUG;
    }
}

# Step 3: Run comparisons using the cached variables
my %report_output;
my $has_updates = 0;

foreach my $host (sort keys %systems) {
    foreach my $package (@{$systems{$host}}) {
        unless (exists $upstream_cache{$package}) {
            print "[DEBUG] Skipping $package on $host: No upstream API cache data found.\n" if $DEBUG;
            next;
        }
        
        # These are cached from upstream
        my $latest_ver = $upstream_cache{$package}{version};
        my $homepage   = $upstream_cache{$package}{homepage};
        
        # get the locally installed version
        my $local_ver = get_local_version($host, $package);
        unless ($local_ver) {
            print "[DEBUG] Skipping $package on $host: Not found in /var/log/packages/ layout.\n" if $DEBUG;
            next; 
        }
        
        # 1. Normalize both strings by dropping a leading 'v' or 'V' character if present
        $local_ver  =~ s/^[vV]//;
        $latest_ver =~ s/^[vV]//;
        # Special case for package "lshw" which seems to have
        # leading "B." in its version string, but is noted on the
        # release-monitoring database with only the version number:
        if ( $package eq "lshw" ) {
            $local_ver  =~ s/^B\.//;
        }
        
        if ($DEBUG) {
            print "[DEBUG] Evaluating '$package' on host '$host':\n";
            print "   Local  Footprint: '$local_ver'\n";
            print "   Remote Upstream:  '$latest_ver'\n";
        }

        # 2. Safely parse and compare the versions
        # See https://perldoc.perl.org/version for how this works,
        # but it does ...
        my $is_older = 0;
        eval {
            my $v_local   = version->parse($local_ver);
            my $v_latest  = version->parse($latest_ver);
            
            if ($v_local < $v_latest) {
                $is_older = 1;
            }
        };

        # Fallback: If version objects fail on a strange alpha/rc
        # string layout, drop back to standard safe string inequality
        # to ensure you don't miss an update.  Note that in this case
        # we're tetsing only for the version strings not being equal;
        # otherwise we fall into the trap of string comparisons where
        # "1.12.0" is less than "1.2.3";
        if ($@) {
            print "   [DEBUG] Version parsing failed for $package ($local_ver vs $latest_ver). Using standard string check.\n" if $DEBUG;
            $is_older = ($local_ver ne $latest_ver);
        }
        
        # 3. Queue the update if the local footprint is officially behind upstream
        if ($is_older) {
            print "   MISMATCH DETECTED! Adding to morning alert queue.\n" if $DEBUG;
            $has_updates = 1;
            push @{$report_output{$host}}, {
                name      => $package,
                installed => $local_ver,
                upstream  => $latest_ver,
                url       => $homepage
            };
        } else {
            print "   Match clean. App is up to date.\n" if $DEBUG;
        }
    }
}

# Step 4: Emit report on stdout.
if ($has_updates) {
    print "= LOCAL SOFTWARE UPSTREAM VERSIONS REPORT =\n\n";
    foreach my $host (sort keys %report_output) {
        print "SYSTEM: " . uc($host) . "\n";
        print "-" x 40 . "\n";
        foreach my $item (@{$report_output{$host}}) {
            print "$item->{name}\n";
            print "     Installed: $item->{installed}\n";
            print "     Upstream:  $item->{upstream}\n";
            print "     Source:    $item->{url}\n\n";
        }
    }
}

