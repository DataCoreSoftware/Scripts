package PVE::Storage::Custom::SANsymphonyPlugin;

use strict;
use warnings;
use JSON;
use LWP::UserAgent;
use HTTP::Request;
use PVE::INotify;
use PVE::Tools qw(run_command file_read_firstline trim dir_glob_regex dir_glob_foreach $IPV4RE $IPV6RE);
use PVE::Storage::ISCSIPlugin;
use base qw(PVE::Storage::Plugin);
use MIME::Base64 qw(encode_base64 decode_base64);
use Data::Dumper;
use Time::HiRes qw(gettimeofday tv_interval usleep);
use PVE::SafeSyslog;
use Cwd ();

# Example: 192.168.122.252:3260,1 iqn.2003-01.org.linux-iscsi.proxmox-nfs.x8664:sn.00567885ba8f
my $ISCSI_TARGET_RE = qr/^((?:$IPV4RE|\[$IPV6RE\]):\d+)\,\S+\s+(\S+)\s*$/;
my $rescan_filename = "/var/run/ssy-iscsi-rescan.lock";
my $vd_id;
my $DEBUG = 0;
my $default_protocol = 'iscsi';
my $pluginVersion = "ProxmoxPlugin_dev";  # stamped to VERSION at .deb build (build-deb.sh)

my $LOG_PREFIX = 'SANsymphonyPlugin';

my %LEVEL_LABEL = (
    debug   => 'DEBUG',
    info    => 'INFO',
    warning => 'WARNING',
    err     => 'ERROR',
);

our $ISCSIADM = '/usr/bin/iscsiadm';
my $found_iscsi_support;
our $NVME_CLI = '/usr/sbin/nvme';
my $found_nvme_support;
our $MULTIPATH_CLI = '/usr/sbin/multipath';
my $MULTIPATHD_CLI = '/usr/sbin/multipathd';

our $SYSFS = '/sys';
# $DEADLINE (set with `local` by the waiting sub) caps every wait and
# command timeout.
our $RESIZE_WAIT_SECS = 30;          # volume_resize: paths + map must grow
our $ACTIVATE_WAIT_SECS = 5;         # activate_volume: catch up a stale map
our $RESCAN_INTERVAL = 2;            # seconds between rescans while waiting
our $POLL_USEC = 500_000;            # between size polls
our $RESCAN_CMD_TIMEOUT = 10;        # seconds, per command, at most
our $DEADLINE;                       # absolute time; undef = no wait running

sub ssy_now { return Time::HiRes::time() }
sub ssy_past_deadline { return defined($DEADLINE) && ssy_now() >= $DEADLINE }

sub ssy_cmd_timeout {
    return $RESCAN_CMD_TIMEOUT if !defined($DEADLINE);
    my $left = int($DEADLINE - ssy_now() + 0.999);
    return $left < 1 ? 1 : $left < $RESCAN_CMD_TIMEOUT ? $left : $RESCAN_CMD_TIMEOUT;
}

# Never call openlog() or initlog(): the syslog identity is process-wide.
sub ssy_redact {
    my ($text) = @_;
    return $text if !defined($text);
    $text =~ s/((?:ssy)?password\s*(?:=>|[=:])\s*['"]?)[^'"\s,}]+/$1***/gi;
    $text =~ s/(--?[\w-]*password[=\s]+)\S+/$1***/gi;
    $text =~ s/(Authorization\s*:\s*Basic\s+)\S+/$1***/gi;
    return $text;
}

sub ssy_log {
    my ($level, $fmt, @args) = @_;

    my $msg = @args ? sprintf($fmt, @args) : $fmt;
    $msg = ssy_redact($msg);
    $msg =~ s/\s+\z//;

    # "%s": syslog treats its first argument as a printf format.
    # ${LOG_PREFIX} braced: "$LOG_PREFIX[" would be parsed as an array subscript.
    my $tag = "${LOG_PREFIX}[" . ($LEVEL_LABEL{$level} // uc($level)) . "]";

    syslog($level, "%s", "$tag: $msg");

    # err and warning also go to stderr, which PVE copies into the task log.
    # The trailing \n stops Perl appending "at <file> line N.".
    warn "$tag: $msg\n" if $level eq 'err' || $level eq 'warning';
}

sub ssy_debug_enabled {
    my ($scfg) = @_;

    return $scfg && $scfg->{ssy_debug} ? 1 : 0;
}

sub api {
    my $minver = 3;
    my $maxver = 17;

    my $apiver;
    eval {
        $apiver = PVE::Storage::APIVER();
    };
    if ($@) {
        return $minver;
    }

    my $apiage;
    eval {
        $apiage = PVE::Storage::APIAGE();
    };
    if ($@) {
        if ($apiver >= $minver && $apiver <= $maxver) {
            return $apiver;
        }
        return $minver;
    }

    if ($apiver >= $maxver && $apiver <= $maxver + $apiage) {
        return $maxver;
    }

    if ($apiver <= $maxver) {
        return $apiver;
    }

    return $minver;
}

sub type {
    return 'ssy';
}

sub plugindata {
    return {
        content => [ {images => 1, none => 1}, { images => 1 }],
        'sensitive-properties' => { SSYpassword => 1 },
    };
}

sub properties {
    return {
		SSYipAddress => {
		    description => "comma separated Management IP address of the SANsymphony REST server.",
		    type => 'string',
		},
		portals => {
		    description => "comma separated iSCSI/NVMe portals (IP or DNS name with optional port).",
		    type => 'string',
		},
		targets => {
		    description => "comma separated iSCSI/NVMe targets",
		    type => 'string',
		},
        SSYusername => {
		    description => "SANsymphony user name",
		    type => 'string',
		},
        SSYpassword => {
		    description => "SANsymphony password",
		    type => 'string',
		},
        vdTemplateName => {
		    description => "Name of the VD Template to be used",
		    type => 'string',
		},
        protocol => {
            description => "Set storage protocol ( iscsi | nvme-tcp )",
            type        => 'string',
            default     => $default_protocol,
            enum        => [ $default_protocol, 'nvme-tcp'],
        },
        ssy_debug => {
            description => "Log verbose plugin tracing to syslog. Note that "
                         . "storage.cfg lives in /etc/pve, so this turns "
                         . "tracing on for this storage on EVERY node in the "
                         . "cluster, not just the one you run pvesm on.",
            type        => 'boolean',
            default     => 0,
        },
    };
}

sub options {
    return {
        portals => { fixed => 1 },
        targets => { fixed => 1 },
        SSYusername => { fixed => 1 },
        SSYpassword => { fixed => 1, optional => 1 },
        SSYipAddress => { fixed => 1},
        vdTemplateName => { fixed => 1 },
        nodes => { optional => 1},
        shared => { optional => 1 },
        disable => { optional => 1},
        content => { optional => 1},
        protocol  => { optional => 1 },
        ssy_debug => { optional => 1 },
    };
}

sub encode_password {
    my ($password) = @_;
    return encode_base64("$password", '');
}

sub decode_password {
    my ($encoded) = @_;
    my $password = decode_base64($encoded);
    return $password;
}

sub ssy_pass_file_name {
    my ($storeid) = @_;

    return "/etc/pve/priv/storage/${storeid}.pw";
}

sub ssy_set_pass {
    my ($pass, $storeid) = @_;

    my $pwfile = ssy_pass_file_name($storeid);
    mkdir "/etc/pve/priv/storage";

    PVE::Tools::file_set_contents($pwfile, "$pass\n", 0600, 1);
}

sub ssy_delete_pass {
    my ($storeid) = @_;

    my $pwfile = ssy_pass_file_name($storeid);

    unlink $pwfile;
}

sub ssy_get_pass {
    my ($storeid) = @_;

    my $pwfile = ssy_pass_file_name($storeid);

    my $contents = PVE::Tools::file_read_firstline($pwfile);

    return eval { decode('UTF-8', $contents, 1) } // $contents;
}

sub on_add_hook {
    my ($class, $storeid, $scfg, %sensitive) = @_;

    # SSV-27507: refuse the add when this node lacks the storage's transport
    # tools. PVE runs check_connection (boolean) before activate_storage, so
    # otherwise the add fails with only "storage 'X' is not online".
    my $nodes = $scfg->{nodes};   # a hash: check_config decodes it
    if (!$scfg->{disable} && (!$nodes || $nodes->{PVE::INotify::nodename()})) {
        ($scfg->{protocol} // '') eq 'nvme-tcp' ? assert_nvme_support() : assert_iscsi_support();
    }

    if (defined($sensitive{SSYpassword})) {
        my $pass = encode_password($sensitive{SSYpassword});
        ssy_set_pass($pass, $storeid);
    } else {
        ssy_delete_pass($storeid);
    }

    return;
}

sub on_update_hook {
    my ($class, $storeid, $scfg, %sensitive) = @_;

    return if !(exists($sensitive{SSYpassword}));

    if (defined($sensitive{SSYpassword})) {
        my $pass = encode_password($sensitive{SSYpassword});
        ssy_set_pass($pass, $storeid);
    } else {
        ssy_delete_pass($storeid);
    }

    return;
}

sub on_delete_hook {
    my ($class, $storeid, $scfg) = @_;

    ssy_delete_pass($storeid);

    return;
}

my %tool_warned;   # SSV-27507: warn once per process, not on every pvestatd poll

sub assert_iscsi_support {
    my ($noerr) = @_;
    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::assert_iscsi_support\n" if $DEBUG;

    return $found_iscsi_support if $found_iscsi_support;

    my $found_iscsi_adm_exe = -x $ISCSIADM;

    if (!$found_iscsi_adm_exe) {
        die "$LOG_PREFIX: no iscsi support - please install open-iscsi\n" if !$noerr;
        ssy_log('warning', "no iscsi support - please install open-iscsi") if !$tool_warned{iscsi}++;
    }

    my $found_multipath_exe = -x $MULTIPATH_CLI;

    if (!$found_multipath_exe) {
        die "$LOG_PREFIX: no multipath support - please install multipath-tools\n" if !$noerr;
        ssy_log('warning', "no multipath support - please install multipath-tools") if !$tool_warned{multipath}++;
    }

    $found_iscsi_support = $found_iscsi_adm_exe && $found_multipath_exe;

    return $found_iscsi_support;
}

sub assert_nvme_support {
    my ($noerr) = @_;
    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::assert_nvme_support\n" if $DEBUG;

    return $found_nvme_support if $found_nvme_support;

    $found_nvme_support = -x $NVME_CLI;

    if (!$found_nvme_support) {
        die "$LOG_PREFIX: no nvme support - please install nvme-cli\n" if !$noerr;
        ssy_log('warning', "no nvme support - please install nvme-cli") if !$tool_warned{nvme}++;
    }

    return $found_nvme_support;
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;
    $DEBUG = ssy_debug_enabled($scfg);
    ssy_log('debug', "status poll on '%s'", $storeid) if $DEBUG;

    my $active;

    if ($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp')
    {
        return if !assert_nvme_support(1);

        my @ssy_targets = split(/\s*,\s*/, $scfg->{targets});        
        my $target = $ssy_targets[0];
        my $session = nvme_session($cache, $target);
        $active = defined($session) ? 1 : 0;
    }
    else
    {
        return if !assert_iscsi_support(1);

        my @ssy_targets = split(/\s*,\s*/, $scfg->{targets}); 
        foreach my $target (@ssy_targets)
        {
            my $session = iscsi_session($cache, $target);
            $active = defined($session) ? 1 : 0;

            last if $active eq 1;
        }
    }

    # pool capacity (SSV-27504); no REST call for an inactive storage
    my @capacity = $active ? ssy_storage_capacity($scfg, $storeid) : ();
    return @capacity ? (@capacity, 1) : (0, 0, 0, 0);
}

# Capacity is cached per storage for $CAPACITY_TTL: 20 s stays inside the SAN's
# 30 s idle drop of pool counters. A failed refresh shows the last good values.
my %capacity_cache;   # storeid => { tmpl, next, val, ok_at, down }
my $CAPACITY_TTL = 20;
my $CAPACITY_STALE = 300;

# set while polling: ssy_request logs its failures at debug only
our $SSY_QUIET;

sub ssy_log_failure {
    my ($level, @args) = @_;
    return ssy_log($level, @args) if !$SSY_QUIET;
    ssy_log('debug', @args) if $DEBUG;
}

sub ssy_mono { return Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()) }

# A usable /performance pool record. A cold one (zeros) is not.
sub ssy_pool_ok {
    my ($p) = @_;
    return ref($p) eq 'HASH' && $p->{BytesTotal}
        && defined($p->{BytesAvailable}) && defined($p->{BytesAllocated})
        && $p->{BytesAvailable} <= $p->{BytesTotal};
}

# (total, avail, used) in bytes; for a mirror, the pool with less free space.
# Never sleeps or dies.
sub ssy_storage_capacity {
    my ($scfg, $storeid) = @_;
    my $tmpl = $scfg->{vdTemplateName} // '';
    my $c = $capacity_cache{$storeid};
    $c = $capacity_cache{$storeid} = { tmpl => $tmpl } if !$c || $c->{tmpl} ne $tmpl;
    my $now = ssy_mono();
    return @{ $c->{val} // [0, 0, 0] } if $c->{next} && $now < $c->{next};
    # a new or long-idle slot starts its failure clock now, so idle time in a
    # rarely-called API worker never counts as failure time
    $c->{ok_at} = $now if !$c->{next} || $now - $c->{next} >= $CAPACITY_STALE;

    local $SSY_QUIET = 1;
    my $val = eval {
        my (undef, undef, undef, @ids) = ssy_get_vdt_info($scfg, $storeid);
        my %seen;   # skip empty, all-zero (null GUID) and repeated pool IDs
        @ids = grep { defined && /[1-9a-f]/i && !$seen{lc $_}++ } @ids;
        die "VD template has no pool\n" if !@ids;
        # read every pool before judging, so one cold read primes them all
        my @recs = map {
            my $p = ssy_request('GET Pool capacity', $scfg, $storeid, "GET",
                                "1.0/performance/$_");
            ref($p) eq 'ARRAY' ? $p->[0] : $p;
        } @ids;
        die "pool capacity not collected yet\n" if grep { !ssy_pool_ok($_) } @recs;
        my ($best) = sort { $a->{BytesAvailable} <=> $b->{BytesAvailable} } @recs;
        [ map { int($_) } @$best{qw(BytesTotal BytesAvailable BytesAllocated)} ];
    };
    $now = ssy_mono();          # stamp after the REST calls, not before
    $c->{next} = $now + $CAPACITY_TTL;
    if ($val) {
        ssy_log('info', "capacity of '%s' available again", $storeid) if $c->{down};
        @$c{qw(val ok_at down)} = ($val, $now, 0);
        return @$val;
    }

    (my $err = $@ || "unknown error") =~ s/\n.*//s;   # first line: no HTTP body
    ssy_log('debug', "capacity of '%s' unavailable: %s", $storeid, $err) if $DEBUG;
    if (!$c->{down} && $now - $c->{ok_at} >= $CAPACITY_STALE) {
        ssy_log('warning', "capacity of '%s' unavailable for %ds, showing the "
                         . "last known values: %s", $storeid, $now - $c->{ok_at}, $err);
        $c->{down} = 1;
    }
    return @{ $c->{val} // [0, 0, 0] };
}

sub iscsi_discovery {
    my ($target_in, $portal, $cache, $storeid) = @_;
    my $api_version = api();

    assert_iscsi_support();

    my $res = {};
    
    if ($api_version < 11) {
        if (!PVE::Storage::ISCSIPlugin::iscsi_test_portal($portal)) {
            print "$LOG_PREFIX: Portal $portal is unreachable - Portal test failed on '$storeid' storage.\n";
            ssy_log('warning', "portal %s unreachable on '%s'", $portal, $storeid);
            return undef;
        }
    } else {
        if (!PVE::Storage::ISCSIPlugin::iscsi_test_portal($target_in, $portal, $cache)) {
            print "$LOG_PREFIX: Portal $portal is unreachable - Portal test failed on '$storeid' storage.\n";
            ssy_log('warning', "portal %s unreachable on '%s'", $portal, $storeid);
            return undef;
        }
    } 

    my $cmd = [$ISCSIADM, '--mode', 'discovery', '--type', 'sendtargets', '--portal', $portal];
    eval {
        run_command($cmd, outfunc => sub {
        my $line = shift;

        if ($line =~ $ISCSI_TARGET_RE) {
            my ($portal, $target) = ($1, $2);
            return $res->{$target} = $portal;
        }
        });
    };

    return $res;
}

sub iscsi_login {
    my ($target, $portal, $cache, $storeid) = @_;

    assert_iscsi_support();

    my $res = iscsi_discovery($target, $portal, $cache, $storeid);
    return if !$res;

    my %iscsi_settings = (
        'node.session.initial_login_retry_max' => '0',
        'node.startup' => 'manual',
        'node.leading_login' => 'No',
        'node.session.timeo.replacement_timeout' => '15',
    );

    while (my ($key, $value) = each %iscsi_settings)
    {
        eval {
            my $cmd = [
                $ISCSIADM,
                '--mode', 'node',
                '--targetname', $target,
                '--op', 'update',
                '--name', $key,
                '--value', $value,
            ];
            run_command($cmd);
        };
        if ($@) {
            my $err = $@; $err =~ s/\s+\z//;
            ssy_log('warning', "failed to set iSCSI node setting '%s' to '%s' "
                             . "for target '%s': %s", $key, $value, $target, $err);
        }
    }

    run_command([$ISCSIADM, '--mode', 'node', '--targetname',  $target, '--login']);
}

sub iscsi_logout {
    my ($target) = @_;

    assert_iscsi_support();

    run_command([$ISCSIADM, '--mode', 'node', '--targetname', $target, '--logout']);
}

sub iscsi_session_rescan {
    my ($force_rescan, @session_list) = @_;

    assert_iscsi_support();

    my $rstat = File::stat::stat($rescan_filename);
    if (!$rstat) {
        if (my $fh = IO::File->new($rescan_filename, "a")) {
            utime undef, undef, $fh;
            close($fh);
        }
    } else {
        my $atime = $rstat->atime;
        my $tdiff = time() - $atime;
        return if !($tdiff < 0 || $tdiff > 10) && !$force_rescan;
        utime undef, undef, $rescan_filename;
    }

    foreach my $session (@session_list) {
        last if ssy_past_deadline();
        my $cmd = [$ISCSIADM, '--mode', 'session', '--sid', $session->{session_id}, '--rescan'];
        eval { run_command($cmd, outfunc => sub {}, timeout => ssy_cmd_timeout()); };
        if ($@) {
            my $err = $@; $err =~ s/\s+\z//;
            ssy_log('warning', "iSCSI rescan of session %s failed: %s",
                    $session->{session_id}, $err);
        }
    }
}

sub iscsi_session_list {
    assert_iscsi_support();

    my $cmd = [$ISCSIADM, '--mode', 'session'];

    my $res = {};
    eval {
        run_command($cmd, errmsg => 'iscsi session scan failed',
                    timeout => ssy_cmd_timeout(), outfunc => sub {
            my $line = shift;
            # example: tcp: [1] 192.168.122.252:3260,1 iqn.2003-01.org.linux-iscsi.proxmox-nfs.x8664:sn.00567885ba8f (non-flash)
            if ($line =~ m/^tcp:\s+\[(\S+)\]\s+((?:$IPV4RE|\[$IPV6RE\]):\d+)\,\S+\s+(\S+)\s+\S+?\s*$/) {
                my ($session_id, $portal, $target) = ($1, $2, $3);

                push @{$res->{$target}}, { session_id => $session_id, portal => $portal };
            }
        });
    };
    if (my $err = $@) {
	    die $err if $err !~ m/: No active sessions.$/i;
    }

    return $res;
}

sub iscsi_session {
    my ($cache, $target) = @_;
    $cache->{iscsi_sessions} = iscsi_session_list() if !$cache->{iscsi_sessions};
    return $cache->{iscsi_sessions}->{$target};
}

sub nvme_discovery {
    my ($target_in, $portal, $cache, $storeid) = @_;

    assert_nvme_support();

    if (!nvme_test_portal($target_in, $portal, $cache)) {
        print "$LOG_PREFIX: Portal $portal is unreachable - Portal test failed on '$storeid' storage.\n";
        ssy_log('warning', "portal %s unreachable on '%s'", $portal, $storeid);
        return undef;
    }

    my $res = {};
    my $cmd = [$NVME_CLI, 'discover', '--transport', 'tcp', '--traddr', $portal, '--trsvcid', '8009'];
    my ($target, $address, $port);
    eval {
        run_command($cmd, outfunc => sub {
            my $line = shift;

            if ($line =~ /^\s*subnqn:\s*(\S+)/) {
                $target = $1;
            }

            if ($line =~ /^\s*traddr:\s*(\S+)/) {
                $address = $1;
            }

            if ($line =~ /^\s*trsvcid:\s*(\S+)/) {
                $port = $1;
            }

            if ($target && $address && $port) {
                push @{$res->{$target}}, { port => $port, portal => $address };
                         
                $target = undef;
                $address = undef;
                $port = undef;
            }
        });
    };

    return $res;
}

sub nvme_login {
    my ($target, $portal, $cache, $storeid) = @_;

    assert_nvme_support();

    my $res = nvme_discovery($target, $portal, $cache, $storeid);
    return if !$res;
    
    my ($entry) = grep { $_->{portal} eq $portal } @{$res->{$target}};
    my $port = $entry->{port};

    eval {
        my $cmd = [
            $NVME_CLI,
            'connect',
            '--transport', 'tcp',
            '--nqn', $target,
            '--traddr', $portal,
            '--trsvcid', $port,
            '--ctrl-loss-tmo', '0',
        ];
        run_command($cmd,
        outfunc => sub { });
    };
}

sub nvme_logout {
    my ($target) = @_;

    assert_nvme_support();

    run_command([$NVME_CLI, 'disconnect', '--nqn', $target]);
}


sub nvme_session_list {
    assert_nvme_support();

    my $cmd = [$NVME_CLI, 'list-subsys'];
    my $res = {};
    my $current_nqn;

    eval {
        run_command($cmd, errmsg => 'nvme session scan failed',
                    timeout => ssy_cmd_timeout(), outfunc => sub {
            my $line = shift;

            if ($line =~ m/NQN=(\S+)/) {
                $current_nqn = $1;
                return;
            }
            if ($line =~ /^\s*\+\-\s+(nvme\d+)\s+\S+\s+traddr=([^,\s]+)/) {
                my ($nvme_id, $ip) = ($1, $2);
                push @{$res->{$current_nqn}}, { session_id => $nvme_id, portal => $ip };
            }
        });
    };
    if (my $err = $@) {
	    die $err if $err !~ m/: No active sessions.$/i;
    }

    return $res;
}

sub nvme_session {
    my ($cache, $target) = @_;
    $cache->{nvme_sessions} = nvme_session_list() if !$cache->{nvme_sessions};
    return $cache->{nvme_sessions}->{$target};
}

sub nvme_test_session {
    my ($session_id) = @_;

    my $state = file_read_firstline("/sys/class/nvme/$session_id/state");
    return $state && $state =~ /^live/ ? 1 : 0;
}

sub nvme_test_portal {
    my ($target, $portal, $cache) = @_;
    $cache //= {};

    if (defined($target)) {
        my $sessions = nvme_session($cache, $target);
        for my $session (@{ $sessions // [] }) {
            next if $session->{portal} ne $portal;
            my $state = nvme_test_session($session->{session_id});
            return $state if $state;
        }
    }
    my ($server, $port) = PVE::Tools::parse_host_and_port($portal);
    return 0 if !$server;
    return PVE::Network::tcp_ping($server, $port || 8009, 2);
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;
    $DEBUG = ssy_debug_enabled($scfg);
    ssy_log('debug', "activate_storage '%s' (protocol %s, portals %s)",
            $storeid, $scfg->{protocol} || $default_protocol,
            $scfg->{portals} // '-') if $DEBUG;

    $scfg->{protocol} = 'iscsi' if !defined($scfg->{protocol}) || $scfg->{protocol} eq '';

    # SSV-27507: die on a missing tool for this storage's transport, before
    # ssy_register_host fails with an unrelated error.
    if ($scfg->{protocol} eq 'nvme-tcp') {
        assert_nvme_support();
        activate_nvme_storage($storeid, $scfg, $cache);
    }
    else {
        assert_iscsi_support();
        activate_iscsi_storage($storeid, $scfg, $cache);
    }

    ssy_register_host($scfg, $storeid);
}

sub activate_nvme_storage {
    my ($storeid, $scfg, $cache) = @_;
    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::activate_nvme_storage\n" if $DEBUG;

    return if !assert_nvme_support(1);

    my @ssy_session_list;
    my @ssy_portals = split(/\s*,\s*/, $scfg->{portals});
    my @ssy_targets = split(/\s*,\s*/, $scfg->{targets});

    if (scalar @ssy_targets > 1) {
        die "$LOG_PREFIX: Only one NVMe target is supported, but multiple targets were configured: '" . $scfg->{targets} . "'.\n";
    }

    for (my $i = 0; $i < scalar @ssy_portals; $i++) {
        my $sessions = nvme_session($cache, $ssy_targets[0]);
        my $do_login = !defined($sessions);

        if (!$do_login) {
            my $session_portals = [ map { $_->{portal} } (@$sessions) ];

            if (!grep { /^$ssy_portals[$i]/ } @$session_portals) {
                $do_login = 1;
            }
        }

        if ($do_login) {
            ssy_log('info', "NVMe login to target %s via portal %s on '%s'",
                    $ssy_targets[0], $ssy_portals[$i], $storeid);
            eval { nvme_login($ssy_targets[0], $ssy_portals[$i], $cache, $storeid); };
            if ($@) {
                my $err = $@; $err =~ s/\s+\z//;
                ssy_log('warning', "NVMe login to target %s via portal %s "
                                 . "failed on '%s': %s -- continuing with the "
                                 . "remaining portals",
                        $ssy_targets[0], $ssy_portals[$i], $storeid, $err);
            }
        } else {
            push @ssy_session_list, @$sessions;
        }
    }
}

sub activate_iscsi_storage {
    my ($storeid, $scfg, $cache) = @_;
    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::activate_iscsi_storage\n" if $DEBUG;
  
    return if !assert_iscsi_support(1);

    my @ssy_session_list;
    my @ssy_portals = split(/\s*,\s*/, $scfg->{portals});
    my @ssy_targets = split(/\s*,\s*/, $scfg->{targets});

    if (scalar @ssy_portals != scalar @ssy_targets) {
        die "$LOG_PREFIX: Number of portals and targets must be equal";
    }
    
    for (my $i = 0; $i < scalar @ssy_portals; $i++) {
        my $sessions = iscsi_session($cache, $ssy_targets[$i]);
        my $do_login = !defined($sessions);

        if (!$do_login) {
            my $session_portals = [ map { $_->{portal} } (@$sessions) ];

            if (!grep { /^$ssy_portals[$i]:/ } @$session_portals) {
                $do_login = 1;
            }
        }

        if ($do_login) {
            ssy_log('info', "iSCSI login to target %s via portal %s on '%s'",
                    $ssy_targets[$i], $ssy_portals[$i], $storeid);
            eval { iscsi_login($ssy_targets[$i], $ssy_portals[$i], $cache, $storeid); };
            if ($@) {
                my $err = $@; $err =~ s/\s+\z//;
                ssy_log('warning', "iSCSI login to target %s via portal %s "
                                 . "failed on '%s': %s -- continuing with the "
                                 . "remaining portals",
                        $ssy_targets[$i], $ssy_portals[$i], $storeid, $err);
            }
        } else {
            push @ssy_session_list, @$sessions;
        }
    }

    # SSV-27506: drop stale LUNs before a rescan reuses their numbers.
    ssy_flush_stale_iscsi_paths($scfg, $storeid, @ssy_session_list);

    iscsi_session_rescan(0, @ssy_session_list) if scalar @ssy_session_list;
}

sub deactivate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;
    $DEBUG = ssy_debug_enabled($scfg);
    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::deactivate_storage\n" if $DEBUG;
    
    if ($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp')
    {
        return if !assert_nvme_support(1);

        my @ssy_targets = split(/\s*,\s*/, $scfg->{targets});        
        my $target = $ssy_targets[0];
        if (defined(nvme_session($cache, $target))) {
            nvme_logout($target);
            print "$LOG_PREFIX: logging out from NVMe target: $target\n";
            ssy_log('info', "logging out from NVMe target %s", $target);
        }
    }
    else
    {
        return if !assert_iscsi_support(1);

        my @ssy_targets = split(/\s*,\s*/, $scfg->{targets});
        foreach my $target (@ssy_targets){
            if (defined(iscsi_session($cache, $target))) {
                iscsi_logout($target);
                print "$LOG_PREFIX: logging out from iSCSI target: $target\n";
                ssy_log('info', "logging out from iSCSI target %s", $target);
            }
        }
    }
}

my $check_devices_part_of_target = sub {
    my ($device_paths, $target) = @_;

    my $found = 0;
    for my $path (@$device_paths) {
	if ($path =~ m!^/devices/platform/host\d+/session(\d+)/target\d+:\d:\d!) {
	    my $session_id = $1;

	    my $targetname = file_read_firstline(
		"/sys/class/iscsi_session/session$session_id/targetname",
	    );
	    if ($targetname && ($targetname eq $target)) {
		$found = 1;
		last;
	    }
	}
    }
    return $found;
};

my $udev_query_path = sub {
    my ($dev) = @_;

    # only accept device names (see `man udevadm`)
    ($dev) = $dev =~ m!^(/dev/.+)$!; # untaint
    die "$LOG_PREFIX: invalid device for udevadm path query\n" if !defined($dev);

    my $device_path;
    my $cmd = [
	'udevadm',
	'info',
	'--query=path',
	$dev,
    ];
    eval {
	run_command($cmd, outfunc => sub {
	    $device_path = shift;
	});
    };
    die "$LOG_PREFIX: failed to query device path for '$dev': $@\n" if $@;

    ($device_path) = $device_path =~ m!^(/devices/.+)$!; # untaint
    die "$LOG_PREFIX: invalid resolved device path\n" if !defined($device_path);

    return $device_path;
};

my $resolve_virtual_devices;
$resolve_virtual_devices = sub {
    my ($dev, $visited) = @_;

    $visited = {} if !defined($visited);

    my $resolved = [];
    if ($dev =~ m!^/devices/virtual/block/!) {
	dir_glob_foreach("/sys/$dev/slaves", '([^.].+)', sub {
	    my ($slave) = @_;

	    return if $visited->{$slave};
	    $visited->{$slave} = 1;

	    my $path;
	    eval { $path = $udev_query_path->("/dev/$slave"); };
	    return if $@;

	    my $nested_resolved = $resolve_virtual_devices->($path, $visited);

	    push @$resolved, @$nested_resolved;
	});
    } else {
	push @$resolved, $dev;
    }

    return $resolved;
};

sub activate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;
    $DEBUG = ssy_debug_enabled($scfg);

    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::activate_volume\n" if $DEBUG;

    return ssy_attach_snapshot($class, $storeid, $scfg, $volname, $snapname) if defined($snapname);

    my $path = $class->filesystem_path($scfg, $volname, $snapname);
    my $real_path = Cwd::realpath($path);
    die "$LOG_PREFIX: failed to get realpath for '$path': $!\n" if !$real_path;
    die "$LOG_PREFIX: resolved realpath '$real_path' is not a block device\n" if ! -b $real_path;

    # Catch up with a resize done on another node. Never fatal.
    eval { ssy_refresh_stale_device($scfg, $path, $storeid, $cache); };
    if (my $err = $@) {
        $err =~ s/\s+\z//;
        ssy_log('warning', "activate '%s': could not refresh the device size: %s",
                $volname, $err);
    }

    my $device_path = $udev_query_path->($real_path);
    my $resolved_paths = $resolve_virtual_devices->($device_path);

    my @ssy_targets = split(/\s*,\s*/, $scfg->{targets});

    if ($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp')
    {
    }
    else
    {
        foreach my $target (@ssy_targets){
            my $found = $check_devices_part_of_target->($resolved_paths, $target);
            return if $found;
        }
        die "$LOG_PREFIX: volume '$volname' is not part of any configured iSCSI target\n";
    }
    
}

sub wwn_to_nvme_uuid {
    my ($wwn) = @_;
    $wwn =~ s/[^0-9a-fA-F]//g;

    die "$LOG_PREFIX: WWN must be 32 hex chars\n"
        unless length($wwn) == 32;

    my @bytes = map { hex($_) } ($wwn =~ /(..)/g);

    $bytes[6] = ($bytes[6] & 0x0F) | 0x40;
    $bytes[8] = ($bytes[8] & 0x3F) | 0x80;

    return sprintf(
        "nvme-uuid.%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        @bytes
    );
}

sub alloc_image {
    my ($class, $storeid, $scfg, $vmid, $fmt, $name, $size) = @_;
    $DEBUG = ssy_debug_enabled($scfg);
    ssy_log('info', "alloc_image: VM %s wants %s KiB on '%s' (protocol %s)",
            $vmid // '-', $size, $storeid,
            $scfg->{protocol} || $default_protocol);
    my $ScsiDeviceIdString;
    my $size_GiB = $size / (1024*1024);
    my $vd_name;

    if ($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp')
    {
        assert_nvme_support();
    }
    else
    {
        assert_iscsi_support();
    }

    my ($vdt_id, $vdt_alias, $nvme_enabled) = ssy_get_vdt_info($scfg, $storeid);
    my $vdt_protocol = $nvme_enabled ? "nvme-tcp" : "iscsi";

    if (($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp' && !$nvme_enabled) ||
        ($scfg->{protocol} && $scfg->{protocol} eq 'iscsi' && $nvme_enabled))
    {
        die "$LOG_PREFIX: The specified VD template '$scfg->{vdTemplateName}' has '$vdt_protocol' protocol which does not match the storage class '$storeid' [protocol: '$scfg->{protocol}']. Re-add the storage class with a VD template that uses '$scfg->{protocol}'\n";
    }

    # Resolve the hosts first: failing after the VD exists would leave an orphan on the SAN
    my @host_ids = ssy_get_host_ids($scfg, $storeid);

    ($vd_id, $vd_name, $ScsiDeviceIdString) = ssy_vd_from_vdt($scfg, $storeid, $size_GiB, $vmid, $name);

    # Any failure below must remove the vDisk again (SSV-27509).
    my $created_id = $vd_id;
    my @served;    # hosts a serve was attempted on: the only ones to unserve
    my $result = eval {
        ssy_alloc_serve_and_wait($class, $storeid, $scfg, $vmid, $created_id,
                                 $ScsiDeviceIdString, \@served, @host_ids);
    };
    if (my $err = $@) {
        ssy_cleanup_failed_vd($scfg, $storeid, $created_id, $vd_name, $err, @served);
        ssy_log('err', "alloc_image failed on '%s' for VM %s", $storeid, $vmid);
        die $err;
    }
    return $result;
}

# Serves a vDisk to the hosts and waits for its block device. Hosts go onto
# @$served before their serve request, so a half-failed serve is still undone.
sub ssy_alloc_serve_and_wait {
    my ($class, $storeid, $scfg, $vmid, $vd_id, $ScsiDeviceIdString, $served, @host_ids) = @_;
    my $cache = {};
    my @ssy_session_list;
    my $volid;
    my $scsi_id = undef;

    my $lun  = ssy_get_lun($scfg, $storeid, $vd_id);

    foreach my $host_id (@host_ids){
        push @$served, $host_id;
        ssy_serve_vd($scfg, $storeid, $host_id, $vd_id, $lun);
    }

    # A VM with 2+ VDs gets one VD group; a group failure must never fail the allocation.
    # VM id 0 is a snapshot attached for reading: no VM, no group.
    eval { ssy_ensure_vd_group($class, $scfg, $storeid, $vmid, $vd_id) if $vmid; };
    ssy_log('warning', "Could not group the VDs of VM %s: %s", $vmid, $@) if $@;

    @ssy_session_list = ssy_storage_sessions($scfg, $cache);
    ssy_flush_stale_iscsi_paths($scfg, $storeid, @ssy_session_list) if !ssy_is_nvme($scfg);
    iscsi_session_rescan(1, @ssy_session_list)
        if @ssy_session_list && !ssy_is_nvme($scfg);

    if (!scalar @ssy_session_list) {
        die "$LOG_PREFIX: no active " . (($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp') ? "NVMe" : "iSCSI")
          . " session for storage '$storeid' - check portal connectivity\n";
    }

    my $sleep = 0;
    print "$LOG_PREFIX: Waiting for SANsymphony VD\n";
    scan:

    my $stabledir = "/dev/disk/by-id";

    if ($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp')
    {
        my $nvme_uuid = wwn_to_nvme_uuid($ScsiDeviceIdString);

        print "NVMe disk uuid: $nvme_uuid\n" if $DEBUG;

        if (my $dh = IO::Dir->new($stabledir)) {
            foreach my $entry (sort $dh->read) {
                if(lc($entry) eq lc($nvme_uuid)) {
                    $scsi_id = $entry;

                    my $devices = nvme_tcp_device_list();
                    my @ssy_targets = split(/\s*,\s*/, $scfg->{targets});

                    FIND_VOLID: foreach my $target (@ssy_targets) {
                        next if !$devices->{$target};
                        foreach my $vol_key (keys %{$devices->{$target}}) {
                            if ($vol_key =~ /\Q$nvme_uuid\E/) {
                                ($volid = $vol_key) =~ s/:\d+$/:$vmid/;
                                print "NVMe VolId: $volid\n" if $DEBUG;
                                last FIND_VOLID;
                            }
                        }
                    }

                    # Fallback if nvme_tcp_device_list() hasn't caught up yet
                    $volid //= "0.0.0.$nvme_uuid:$vmid";
                    print "NVMe VolId (fallback): $volid\n" if $DEBUG;
                    last;
                }
            }
            $dh->close;
        }
    }
    else
    {
        # multipath WWIDs carry the prefix 3 (NAA identifier)
        my $wwid = "3" . lc($ScsiDeviceIdString);

        ($wwid) = $wwid =~ /^([0-9A-Fa-f]+)$/; # untaint

        if (my $dh = IO::Dir->new($stabledir)) {
            foreach my $entry (sort $dh->read) {
                if($entry =~ m/^scsi-$wwid$/i){
                    $scsi_id = $entry;
                    last;
                }
            }
            $dh->close;
        }

        run_command(['multipath', '-ll', $wwid], outfunc => sub {
            my $line = shift;

            if ($line =~ /(\d+):(\d+):(\d+):(\d+)/) {
                my ($host, $channel, $target, $lun) = ($1, $2, $3, $4);
                # The multipath map can exist before udev has made the by-id link:
                # without it the volume name would be unusable, so scan again.
                $volid = "$channel.$target.$lun.$scsi_id:$vmid" if defined($scsi_id);
                return;
            }
        });
    }
    
    return $volid if $volid;

    if ($sleep < 30) {
        $sleep += 1;
        sleep(1);
        goto scan;
    }
    
    ssy_log('err', "alloc_image: device for vDisk %s did not appear within %ds",
            $vd_id, $sleep);
    die "$LOG_PREFIX: ERROR on image allocation: the device of vDisk $vd_id "
      . "did not appear within ${sleep}s\n";
}

sub free_image {
    my ($class, $storeid, $scfg, $volname, $isBase) = @_;
    $DEBUG = ssy_debug_enabled($scfg);
    my $vd_id = undef;

    print "Free volume name : $volname\n" if $DEBUG;

    my $mp_wwid;
    my $scsi_id;
    if ($volname =~ /\d+\.\d+\.\d+\.scsi-3(\w+):\d+$/)
    {
        my $wwid = $1;
        $scsi_id = $wwid;    # 32-hex ScsiDeviceIdString, for SCSI path cleanup
        $mp_wwid = "3$wwid"; # multipath map WWID (SCSI-3 prefix), for local cleanup
        $vd_id = ssy_get_vd_id_from_wwid($scfg, $wwid, $storeid);
    }
    elsif ($volname =~ /^\d+\.\d+\.\d+\.(nvme-uuid\.[^:]+):/) # Get the nvme uuid here instead of getting scfg->protocol
    {
        my $nvmeuuid = $1;
        $vd_id = ssy_get_vd_id_from_nvmeuuid($scfg, $nvmeuuid, $storeid);
    }

    # A delete that silently does nothing would let PVE drop the disk from the
    # VM config while the vDisk stays served on the SAN.
    if (!defined($vd_id) || !$vd_id) {
        ssy_log('warning', "free_image('%s') on '%s': no SANsymphony vDisk "
                         . "found for that volume -- nothing unserved or "
                         . "deleted; check for an orphaned vDisk on the SAN",
                $volname, $storeid);
        return undef;
    }

    ssy_log('info', "free_image: unserving and deleting vDisk %s ('%s' on '%s')",
            $vd_id, $volname, $storeid);

    my @host_ids = ssy_get_host_ids($scfg, $storeid);

    # SANsymphony refuses to delete a vDisk that has a served snapshot.
    eval {
        foreach my $s (values %{ ssy_volume_snapshots($scfg, $storeid, $vd_id) }) {
            ssy_detach_snapshot($scfg, $storeid, $s->{vdisk}, @host_ids) if ssy_is_served($s->{vdisk});
        }
    };
    ssy_log('warning', "Could not detach the snapshots of VD %s: %s", $vd_id, $@) if $@;

    # the group lookup must never stop the disk from being freed
    my $group_id;
    eval {
        my ($vd) = grep { lc($_->{Id}) eq lc($vd_id) } @{ ssy_get_vds($scfg, $storeid) };
        $group_id = $vd->{VirtualDiskGroupId} if $vd;
    };
    ssy_log('warning', "Could not read the VD group of VD %s: %s", $vd_id, $@) if $@;

    ssy_unserve_delete_vd($vd_id, $scfg, $storeid, @host_ids);

    print "$LOG_PREFIX: SANsymphony VD with ID $vd_id got unserved and deleted successfully\n";
    ssy_log('info', "vDisk %s unserved and deleted successfully", $vd_id);

    if ($group_id) {
        eval {
            # Deleting a VD group destroys the snapshots and rollbacks under it,
            # so keep the group while one of those still has member vDisks.
            # DataCore removes a deleted VD's snapshots only ~20 s after the
            # delete, so look again before giving up. The VD just deleted may
            # still be listed; empty groups do not count; a record without
            # ParentGroupId counts as possibly ours.
            my ($left, $kept) = (0, 0);
            for my $try (1 .. 10) {
                my $now = ssy_get_vds($scfg, $storeid);
                $left = grep { lc($_->{Id}) ne lc($vd_id) && lc($_->{VirtualDiskGroupId} // '') eq lc($group_id) } @$now;
                last if $left;
                $kept = 0;
                foreach my $kind ('snapshotgroups', 'rollbackgroups') {
                    my $groups = ssy_request("GET $kind", $scfg, $storeid, 'GET', "1.0/$kind");
                    foreach my $g (@$groups) {
                        # (null / empty counts as missing, not as "someone else's")
                        next if ($g->{ParentGroupId} // '') ne ''
                                && lc($g->{ParentGroupId}) ne lc($group_id);
                        next if !defined($g->{Id});
                        $kept ||= grep { lc($_->{Id}) ne lc($vd_id) && lc($_->{VirtualDiskGroupId} // '') eq lc($g->{Id}) } @$now;
                    }
                }
                last if !$kept;
                sleep 3 if $try < 10;
            }
            ssy_log('info', "Keeping VD group %s: snapshots or rollbacks still depend on it", $group_id) if !$left && $kept;
            ssy_request('DELETE VD Group', $scfg, $storeid, 'DELETE', "1.0/virtualdiskgroups/$group_id") if !$left && !$kept;
        };
        ssy_log('warning', "Could not remove the empty VD group %s: %s", $group_id, $@) if $@;
    }

    eval { run_command(['multipath', '-f', $mp_wwid], outfunc => sub {}, errfunc => sub {}); }
        if defined($mp_wwid);

    ssy_delete_scsi_paths($scsi_id) if defined($scsi_id);

    return undef;
}

sub ssy_delete_scsi_paths {
    my ($scsi_id) = @_;                 # 32-hex ScsiDeviceIdString (no SCSI-3 '3')
    my $want = lc($scsi_id // '');
    $want =~ s/[^0-9a-f]//g;
    return if length($want) < 16;       # guard against empty/garbage input

    dir_glob_foreach('/sys/block', qr/^sd[a-z]+$/, sub {
        my ($dev) = @_;
        my $wwid = lc(file_read_firstline("/sys/block/$dev/device/wwid") // '');
        $wwid =~ s/[^0-9a-f]//g;        # 'naa.60030d90...' -> '60030d90...'
        return if index($wwid, $want) < 0;

        print "Deleting stale SCSI path $dev (WWID $scsi_id)\n" if $DEBUG;
        eval { run_command(["echo 1 > /sys/block/$dev/device/delete"], outfunc => sub {}); };
    });
}

# Remove this storage's DataCore LUNs that no vDisk has any more; open maps are kept.
sub ssy_flush_stale_iscsi_paths {
    my ($scfg, $storeid, @sessions) = @_;
    eval {
        my %held;                           # wwid -> has a dm holder
        for my $sid (map { $_->{session_id} } @sessions) {
            my (undef, $host) = dir_glob_regex("$SYSFS/class/iscsi_session/session$sid/device", 'target(\d+):.*');
            next if !defined($host);
            dir_glob_foreach("$SYSFS/bus/scsi/devices", "$host:" . '\d+:\d+:\d+', sub {
                my $d = "$SYSFS/bus/scsi/devices/$_[0]";
                return if (file_read_firstline("$d/vendor") // '') !~ /DataCore/;
                my ($wwid) = lc(file_read_firstline("$d/wwid") // '') =~ /^\w+\.(\S+)/ or return;
                $held{$wwid} ||= () = glob("$d/block/*/holders/dm-*");
            });
        }
        return if !%held;
        my $vds = ssy_get_vds($scfg, $storeid);
        return if ref($vds) ne 'ARRAY' || !@$vds;
        my %served = map { lc($_->{ScsiDeviceIdString} // '') => 1 } @$vds;
        for my $wwid (grep { !$served{$_} } sort keys %held) {
            my $ok = !$held{$wwid} || eval { run_command(['multipath', '-f', "3$wwid"], outfunc => sub {}, errfunc => sub {}); 1 };
            ssy_log('warning', "Stale LUN %s on '%s' still in use, not removed: %s", $wwid, $storeid, $@), next if !$ok;
            ssy_log('info', "Removing stale paths of deleted vDisk %s on '%s'", $wwid, $storeid);
            ssy_delete_scsi_paths($wwid);
        }
    };
    ssy_log('warning', "Stale path cleanup failed on '%s': %s", $storeid, $@) if $@;
}

sub ssy_request {
    my ($request, $scfg, $storeid, $method, $endpoint, $body) = @_;

    # Polled GETs (pvestatd, snapshot waits) are logged at debug only.
    my $chatty = ($request eq "GET HOSTs" || $request eq "GET VD Templates"
                  || $request eq "GET Virtual Disks"
                  || $request eq "GET Snapshots" || $request eq "GET Logical Disks"
                  || $request eq "GET PORTS" || $request eq "GET Pool capacity"
                  || $request =~ /^GET (?:snapshot|rollback)groups$/);
    if ($chatty) {
        ssy_log('debug', "REST %s %s (%s)", $method, $endpoint, $request)
            if $DEBUG;
    } else {
        ssy_log('info', "REST %s %s (%s)", $method, $endpoint, $request);
    }

    my @ssy_portals = split(/\s*,\s*/, $scfg->{SSYipAddress});
    my @unreachable;

    foreach my $portal (@ssy_portals) {
        my $url = "https://$portal/RestService/rest.svc/$endpoint";
        my $ua = LWP::UserAgent->new(
            ssl_opts => {
                verify_hostname => 0,
                SSL_verify_mode => 0x00,
            }
        );
        my $req = HTTP::Request->new($method => $url);

        $req->header('Content-Type' => 'application/json');
        $req->header('ServerHost' => $portal);
        $req->header('Source' => $pluginVersion);

        my $encoded_pass = ssy_get_pass($storeid);
        my $password = decode_password($encoded_pass);
        # NEVER log $req itself, or $req->as_string: this line puts the SAN
        # password into it as an Authorization: Basic header.
        $req->authorization_basic( $scfg->{SSYusername}, $password);

        if ($body) {
            $req->content(encode_json($body));
        }

        if (!PVE::Network::tcp_ping($portal, 443, 2)) {
            push @unreachable, $portal;
            ssy_log_failure('warning', "REST portal %s unreachable (tcp_ping "
                            . ":443 timed out after 2s)", $portal);
            next;
        }

        my $t0 = [gettimeofday];
        my $res = $ua->request($req);
        my $ms = int(tv_interval($t0) * 1000);

        if ($res->is_success) {
            ssy_log($chatty ? 'debug' : 'info',
                    "REST %s %s -> %s in %dms via %s (%s)",
                    $method, $endpoint, $res->code, $ms, $portal, $request)
                if !$chatty || $DEBUG;

            if (eval { decode_json($res->decoded_content); 1 }){
                return decode_json($res->decoded_content);
            } else {
                return $res;
            }
        } else {
            # Dies on the first portal that answers with an HTTP error: portal
            # failover covers only TCP unreachability.
            # info, not err: the die below already puts the failure in the task log
            ssy_log_failure('info', "REST %s %s -> %s in %dms via %s (%s) FAILED",
                            $method, $endpoint, $res->status_line, $ms, $portal,
                            $request);
            my $detail = ssy_error_detail($res->decoded_content);
            ssy_log('debug', "REST %s %s response body: %s", $method, $endpoint,
                    $res->decoded_content // '');
            die "$LOG_PREFIX: SANsymphony API request $request failed with HTTP Error: " . $res->status_line
              . (length($detail) ? " \nHTTP Response: $detail" : "") . "\n";
        }
    }

    ssy_log_failure('err', "REST %s %s (%s) failed: no portal reachable of %s",
                    $method, $endpoint, $request, join(', ', @ssy_portals));
    die "$LOG_PREFIX: The REST server is not reachable on @ssy_portals \n";
}

# The reason in a failed REST response body, as one short line (DataCore sends
# JSON, IIS in front of it a whole HTML page).
sub ssy_error_detail {
    my ($body) = @_;
    $body //= '';
    my $detail;
    # JSON->new->decode, not decode_json: the body is already decoded text, and
    # decode_json dies with "Wide character" on any non-ASCII character in it.
    my $j = eval { JSON->new->decode($body) };
    if (ref($j) eq 'HASH') {
        my @errs = grep { ref($_) eq 'HASH' } @{ ref($j->{ErrorsCode}) eq 'ARRAY' ? $j->{ErrorsCode} : [] };
        $detail = join('; ', map {
            "[" . ($_->{ErrorCode} // '?') . "] " . ($_->{Description} // $_->{Message} // 'no message')
        } @errs);
        ($detail) = grep { defined && !ref && length } @$j{qw(Message Description ExceptionMessage)}
            if !length($detail);
    } elsif ($body =~ /<\s*(?:!doctype|html|head|body|title)\b/i) {
        ($detail) = $body =~ m{<title[^>]*>\s*(.*?)\s*</title>}is;
        if (!length($detail // '')) {    # a page without a title: its text
            ($detail = $body) =~ s{<(style|script)\b.*?</\1>}{ }gis;
            $detail =~ s/<[^>]*>/ /g;
        }
    }
    # Nothing recognised (other JSON, plain text): the body itself, clipped below.
    $detail = $body if !length($detail // '');
    $detail =~ s/\s+/ /g;
    $detail =~ s/^ | $//g;
    return length($detail) > 300 ? substr($detail, 0, 300) . '...' : $detail;
}

sub ssy_get_vds {
    my ($scfg, $storeid) = @_;

    my $vds = ssy_request('GET Virtual Disks', $scfg, $storeid, "GET", "1.0/virtualdisks" );
    return $vds;
}

sub ssy_get_vdt {
    my ($scfg, $storeid) = @_;

    my $data = ssy_request('GET VD Templates', $scfg, $storeid, "GET", "/1.0/virtualdisktemplates" );

    foreach my $vdt (@$data){
        return $vdt if $vdt->{Caption} eq $scfg->{vdTemplateName};
    }
    die "$LOG_PREFIX: Did not find the appropriate VD Template details";
}

sub ssy_get_vdt_info {
    my ($scfg, $storeid) = @_;

    my $vdt = ssy_get_vdt($scfg, $storeid);
    return ($vdt->{Id}, $vdt->{VirtualDiskAlias}, $vdt->{NVMeEnabled},
            $vdt->{FirstDiskPoolId}, $vdt->{SecondDiskPoolId});
}

sub ssy_get_vd_id_from_wwid {
    my ($scfg, $wwid, $storeid) = @_;

    my $vds = ssy_get_vds($scfg, $storeid);

    foreach my $virtualdisk (@$vds){
        if (lc($virtualdisk->{ScsiDeviceIdString}) eq lc($wwid)) {
            return $virtualdisk->{Id};
        }
    }

    return 0;
}

sub ssy_get_vd_id_from_nvmeuuid {
    my ($scfg, $nvmeuuid, $storeid) = @_;

    print "ssy_get_vd_id_from_nvmeuuid($nvmeuuid) called.\n" if $DEBUG;
    
    my $vds = ssy_get_vds($scfg, $storeid);
    foreach my $virtualdisk (@$vds)
    {
        my $vd_nvme_uuid = wwn_to_nvme_uuid($virtualdisk->{ScsiDeviceIdString});
        if (lc($vd_nvme_uuid) eq lc($nvmeuuid)) {
            return $virtualdisk->{Id};
        }
    }

    return 0;
}

sub ssy_register_host {
    my ($scfg, $storeid, $host_name, $initiatorname) = @_;

    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::ssy_register_host\n" if $DEBUG;
    
    run_command(['hostname'], errmsg => 'Getting the host name', outfunc => sub {
        $host_name = shift;
    });

    if ($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp')
    {
        # nvme-cli resolves the NQN exactly as 'nvme connect' will present it
        my $nqn;
        run_command([$NVME_CLI, 'show-hostnqn'],
        errmsg => 'Getting the nvme initiator name',
        outfunc => sub {
            $nqn //= shift;
        });
        $initiatorname = $nqn;
        $initiatorname =~ s/^\s+|\s+$//g if defined $initiatorname;
        die "$LOG_PREFIX: Invalid NVMe host NQN '" . ($initiatorname // '') . "' from 'nvme show-hostnqn'; "
            . "/etc/nvme/hostnqn must contain a single line starting with 'nqn.' (no comments)\n"
            if !defined($initiatorname) || $initiatorname !~ /^nqn\./;
    }
    else
    {
        run_command(['grep', '-oP', 'iqn\..*', '/etc/iscsi/initiatorname.iscsi'], 
        errmsg => 'Getting the iscsi initiator name', 
        outfunc => sub {
            $initiatorname = shift;
        });
    }

    print "Debug :: Initiator Name: $initiatorname\n" if $DEBUG;

    # The initiator (port) identifies this node's DataCore host; the caption is only
    # the name given to a host we create, so a host pre-registered under any name is reused.
    my $initiator_file = ssy_initiator_file(PVE::INotify::nodename(), $scfg);
    my $ports = ssy_get_ports($scfg, $storeid);
    my $host_id = ssy_find_host_id_by_port($scfg, $storeid, $initiatorname, $ports);

    if (!defined $host_id) {
        # Initiator changed (e.g. /etc/nvme/hostnqn): the host owning the previously
        # published one is still this node's host, move the new port onto it.
        # The node's other initiators (iSCSI + NVMe on one node): published by an earlier
        # activation, or still only present locally (registered by an older plugin version).
        my @known;
        foreach my $proto ('iscsi', 'nvme-tcp') {
            push @known, ssy_read_initiator(ssy_initiator_file(PVE::INotify::nodename(), { %$scfg, protocol => $proto }));
        }
        push @known, ssy_local_initiators($scfg);
        foreach my $known (grep { defined $_ && lc($_) ne lc($initiatorname) } @known) {
            $host_id = ssy_find_host_id_by_port($scfg, $storeid, $known, $ports);
            last if defined $host_id;
        }
        ssy_assert_host_not_of_other_node($scfg, $storeid, $host_id, $ports) if defined $host_id;

        # A host pre-created under this node's name with no ports yet is reused too, DataCore
        # rejects a second host with the same name. One that already has ports belongs to
        # another node (e.g. same name in another cluster) and is never given this port.
        if (!defined $host_id) {
            my $hosts = ssy_get_hosts($scfg, $storeid);
            my ($same_name) = grep { ($_->{Caption} // '') eq $host_name } @$hosts;
            if ($same_name) {
                my @owned = grep { lc($_->{HostId} // '') eq lc $same_name->{Id} } @$ports;
                die "$LOG_PREFIX: DataCore host '$host_name' already exists and has other ports assigned "
                    . "(" . join(', ', map { $_->{PortName} } @owned) . "); assign port '$initiatorname' "
                    . "to the right host in DataCore, then activate the storage again\n" if @owned;
                $host_id = $same_name->{Id};
            }
        }

        if (!defined $host_id) {
            $host_id = eval { ssy_add_host($scfg, $storeid, $host_name) };
            die "$LOG_PREFIX: Could not add host '$host_name' to DataCore: $@"
                . "If a host for this node already exists, assign port '$initiatorname' to it in DataCore\n"
                if $@;
        }
        ssy_assign_port_to_host($scfg, $storeid, $initiatorname, $host_id);
    } else {
        # found through this node's own initiator: a cloned image shares it with another node
        ssy_assert_host_not_of_other_node($scfg, $storeid, $host_id, $ports);
    }

    # Published last, so other nodes only ever see an initiator that is registered
    (my $node_dir = $initiator_file) =~ s{/[^/]+$}{};
    die "$LOG_PREFIX: Cannot publish initiator, $node_dir does not exist (is this node's name '"
        . PVE::INotify::nodename() . "' a member of the cluster?)\n" if !-d $node_dir;
    my $published = ssy_read_initiator($initiator_file);
    return if defined $published && $published eq $initiatorname;    # avoid a pmxcfs write per activation
    eval {
        open(my $fh, '>', $initiator_file) or die "$!\n";
        print $fh "$initiatorname\n";
        close($fh) or die "$!\n";
    };
    die "$LOG_PREFIX: Cannot publish initiator to $initiator_file, check cluster quorum: $@" if $@;
}

# Cluster-visible (pmxcfs) file holding a node's initiator name for the storage protocol
sub ssy_initiator_file {
    my ($node, $scfg) = @_;
    return "/etc/pve/nodes/$node/ssy-initiator-" . ($scfg->{protocol} || 'iscsi');
}

sub ssy_read_initiator {
    my ($file) = @_;
    open(my $fh, '<', $file) or return undef;
    my $line = <$fh>;
    close($fh);
    return undef if !defined $line;
    $line =~ s/^\s+|\s+$//g;
    return $line eq '' ? undef : $line;
}

# A host found through this node's other initiator must not already be another node's host
# (two nodes cloned from one image share an initiator name).
sub ssy_assert_host_not_of_other_node {
    my ($scfg, $storeid, $host_id, $ports) = @_;
    my $me = PVE::INotify::nodename();
    # advisory check: an unreadable members list must not stop this node activating
    my @others = eval { grep { $_ ne $me } ssy_cluster_nodes() };
    if ($@) {
        ssy_log('warning', "clone check skipped: $@");
        return;
    }
    foreach my $node (@others) {
        foreach my $proto ('iscsi', 'nvme-tcp') {
            my $ini = ssy_read_initiator(ssy_initiator_file($node, { %$scfg, protocol => $proto }));
            my $owner = eval { ssy_find_host_id_by_port($scfg, $storeid, $ini, $ports) };
            if ($@) {    # that node's own problem, not a reason to stop this node
                ssy_log('warning', "clone check skipped for node '$node': $@");
                next;
            }
            die "$LOG_PREFIX: DataCore host $host_id already belongs to node '$node' (initiator '$ini'), "
                . "so this node's initiator names are duplicates of that node's (cloned image?); "
                . "give each node its own /etc/nvme/hostnqn and /etc/iscsi/initiatorname.iscsi\n"
                if defined $owner && lc($owner) eq lc($host_id);
        }
    }
}

our $NVME_HOSTNQN_FILE = '/etc/nvme/hostnqn';    # overridable for tests
our $ISCSI_INITIATORNAME_FILE = '/etc/iscsi/initiatorname.iscsi';

# Initiators of the protocol this storage does NOT use, as configured on this node
sub ssy_local_initiators {
    my ($scfg) = @_;
    my @found;
    if (($scfg->{protocol} // '') eq 'nvme-tcp') {
        if (open(my $fh, '<', $ISCSI_INITIATORNAME_FILE)) {
            while (my $l = <$fh>) { push @found, $1 if $l =~ /^InitiatorName=\s*(iqn\.\S+)/; }
            close($fh);
        }
    } else {
        # the stored hostnqn only: 'nvme show-hostnqn' may print a value generated on the fly
        if (open(my $fh, '<', $NVME_HOSTNQN_FILE)) {
            while (my $l = <$fh>) { push @found, $1 if $l =~ /^\s*(nqn\.\S+)\s*$/; }
            close($fh);
        }
    }
    return @found;
}

sub ssy_get_ports {
    my ($scfg, $storeid) = @_;
    my $ports = ssy_request('GET PORTS', $scfg, $storeid, 'GET', "1.0/ports?supportsNVMeTcpPorts=true");
    die "$LOG_PREFIX: Unexpected response listing DataCore ports\n" if ref($ports) ne 'ARRAY';
    return $ports;
}

# DataCore host Id that owns the given initiator port, undef if none.
sub ssy_find_host_id_by_port {
    my ($scfg, $storeid, $initiator, $ports) = @_;
    return undef if !defined $initiator || $initiator eq '';

    $ports //= ssy_get_ports($scfg, $storeid);

    my %owners;
    foreach my $port (@$ports) {
        next if !defined($port->{PortName}) || !defined($port->{HostId}) || $port->{HostId} eq '';
        $owners{lc $port->{HostId}} = $port->{HostId} if lc($port->{PortName}) eq lc($initiator);
    }

    my @ids = values %owners;
    die "$LOG_PREFIX: Initiator '$initiator' is assigned to several DataCore hosts (" . join(', ', sort @ids)
        . "); keep it on one host\n" if @ids > 1;
    return $ids[0];
}

sub ssy_add_host {
    my ($scfg, $storeid, $host_name) = @_;
    
    my $data = ssy_request('ADD HOST', $scfg, $storeid, 'POST', '1.0/hosts', {
        Name => $host_name,
        Description => "This host is beeing added by proxmox storage plugin",
        OperatingSystem => 7,
        MPIO => 'true',
        Alua => 'true' 
    });

    return $data->{Id};
}

sub ssy_assign_port_to_host {
    my ($scfg, $storeid, $port, $host_id) = @_;
    
    ssy_request('ASSIGN PORT', $scfg, $storeid, 'POST', "1.0/hosts/$host_id", {
        Operation => "AssignPort",
        Port => $port
    });
}

sub ssy_get_hosts {
    my ($scfg, $storeid) = @_;

    my $ssy_hosts = ssy_request('GET HOSTs', $scfg, $storeid, "GET", "1.0/hosts" );

    return $ssy_hosts;
}

# Current cluster members. /etc/pve/nodes also keeps the directory of a node removed with
# 'pvecm delnode', which has no initiator file and would block every create/delete.
our $MEMBERS_FILE = '/etc/pve/.members';

sub ssy_cluster_nodes {
    my $file = $MEMBERS_FILE;
    # Without the members list a clustered node would silently shrink to itself, leaving the other
    # nodes' mappings in place on delete: fail instead (pmxcfs not mounted / quorum lost).
    die "$LOG_PREFIX: Cannot list the cluster nodes, $file is missing (is /etc/pve mounted?)\n" if !-e $file;
    my $members = eval { decode_json(PVE::Tools::file_get_contents($file)) };
    die "$LOG_PREFIX: Cannot read the cluster members from $file: " . ($@ || "unexpected content\n")
        if ref($members) ne 'HASH';
    my $list = $members->{nodelist};
    return (PVE::INotify::nodename()) if !defined $list;    # standalone node: no nodelist
    die "$LOG_PREFIX: Unexpected nodelist in $file\n" if ref($list) ne 'HASH';
    my @nodes = sort keys %$list;
    return @nodes if @nodes;
    return (PVE::INotify::nodename());
}

sub ssy_get_host_ids {
    my ($scfg, $storeid) = @_;
    my @pve_hosts;
    my @hosts;
    my %node_of;

    if ($scfg->{nodes}){
	    my $nodes = PVE::Storage::Plugin->encode_value($scfg->{type}, 'nodes', $scfg->{nodes});
        @pve_hosts = split(/\s*,\s*/, $nodes);
    } else {
        @pve_hosts = ssy_cluster_nodes();
    }

    my $ports = ssy_get_ports($scfg, $storeid);

    foreach my $pve (@pve_hosts) {
        my $initiator = ssy_read_initiator(ssy_initiator_file($pve, $scfg));
        my $host_id = ssy_find_host_id_by_port($scfg, $storeid, $initiator, $ports);
        die "$LOG_PREFIX: No registered DataCore host found for node '$pve'; activate the storage on that node\n"
            if !defined $host_id;

        ssy_log('warning', "nodes '$node_of{lc $host_id}' and '$pve' resolve to the same DataCore host $host_id")
            if $node_of{lc $host_id};
        next if $node_of{lc $host_id};
        $node_of{lc $host_id} = $pve;
        push @hosts, $host_id;
    }

    return @hosts;
}

# The owner tag in a vDisk's Description is the source of truth for which
# storage and VM the vDisk belongs to, as the LV name is for the LVM plugin
# (SSV-27505). Text around the tag is the user's; the text inside the brackets
# must not be edited by hand.
sub ssy_vm_tag {
    my ($storeid, $vmid) = @_;
    return sprintf("[Proxmox storage %s VM %s]", $storeid, $vmid);
}

# Also matches the "[Proxmox VM <n>]" form written before the storage id was added.
our $VM_TAG_RE = qr/\[Proxmox (?:storage (\S+) )?VM (\d+)\]/;

# (storeid or undef, vmid) of the owner tag in a Description; () when it has none.
sub ssy_parse_vm_tag {
    my ($desc) = @_;
    return ($desc // '') =~ $VM_TAG_RE ? ($1, $2) : ();
}

# A sub of its own so the unit tests can stub it.
sub ssy_storage_ids { return eval { PVE::Storage::config()->{ids} }; }

# Who owns each vDisk of this storage: { lc(wwid) and lc(nvme-uuid) => { vmid, vd, heal } }.
#  1. Tagged for this storage: the tag decides, nothing else is read.
#  2. Untagged (GA <= 1.1.0), tagged without a storage id, or tagged for a storage id
#     that no longer exists: ours only if the caption is the one the plugin gives a
#     new vDisk, "<vmid>-<template alias>". 'heal' asks for the tag to be written.
#  3. Anything else is not a volume of this storage.
# The caller lists only vDisks that are block devices on this node, so a vDisk of
# another cluster on the same SAN can never be claimed here.
sub ssy_owner_map {
    my ($scfg, $storeid, $vds) = @_;

    $vds //= ssy_get_vds($scfg, $storeid);
    die "$LOG_PREFIX: Unexpected response listing the virtual disks\n" if ref($vds) ne 'ARRAY';

    my $alias = eval { (ssy_get_vdt_info($scfg, $storeid))[1] };
    if (my $err = $@) {
        $err =~ s/\s+\z//;
        ssy_log('warning', "cannot read the vDisk template of '%s' (%s): vDisks without "
                         . "an owner tag are not listed", $storeid, $err);
    }
    my $legacy_re = defined($alias) && length($alias)
        ? qr/^(?:vm-)?(\d+)-(?:cloudinit-)?\Q$alias\E(?: \d+)?$/ : undef;
    my $storages = ssy_storage_ids();

    my %map;
    foreach my $vd (@$vds) {
        my $sid = $vd->{ScsiDeviceIdString};
        next if !defined($sid) || !length($sid);

        my ($tag_store, $tag_vmid) = ssy_parse_vm_tag($vd->{Description});
        my ($vmid, $heal);
        if (defined($tag_store) && $tag_store eq $storeid) {
            $vmid = $tag_vmid;
        } elsif (defined($tag_store) && (!$storages || $storages->{$tag_store})) {
            next;    # another storage's vDisk (or we cannot tell: leave it alone)
        } elsif ($legacy_re && ($vd->{Caption} // '') =~ $legacy_re) {
            $vmid = $tag_vmid // $1;
            $heal = 1;
        } else {
            next;
        }
        $vmid = int($vmid);
        next if !$vmid;

        my $entry = { vmid => $vmid, vd => $vd, heal => $heal };
        $map{lc($sid)} = $entry;
        my $uuid = eval { wwn_to_nvme_uuid($sid) };
        $map{lc($uuid)} = $entry if $uuid;
    }
    return \%map;
}

# The first listing after an upgrade may find many untagged vDisks; do not let
# it stall the GUI. The rest are tagged by the following listings.
our $TAG_HEALS_PER_LIST = 20;
# ... nor may a slow SAN: no further vDisk is tagged once a listing has spent
# this long on it (a GUI listing is a synchronous API call, 30 s at most).
# ponytail: the write in flight is not bounded, ssy_request has no timeout;
# give it one if a single slow PUT ever pushes a listing past the limit.
our $TAG_HEAL_SECS = 5;
my %tag_heal_failed;    # storeid => 1: a failing PUT is logged once, not per vDisk

# Text outside the tag is kept. Never fatal: 1 = tag in place, 0 = write failed.
sub ssy_ensure_vd_tag {
    my ($scfg, $storeid, $vd, $vmid) = @_;

    my $tag = ssy_vm_tag($storeid, $vmid);
    my $desc = $vd->{Description} // '';
    return 1 if index($desc, $tag) >= 0;

    my $new = $desc;
    if ($new !~ s/$VM_TAG_RE/$tag/) {
        $new = length($desc) ? "$tag $desc" : $tag;
    }

    eval {
        ssy_request('Tag Virtual Disk', $scfg, $storeid, 'PUT', "/1.0/virtualdisks/$vd->{Id}", {
            Description => $new,
        });
    };
    if (my $err = $@) {
        $err =~ s/\s+\z//;
        ssy_log('warning', "could not tag the vDisks of '%s' with their owner (%s); "
                         . "they are still listed by their name", $storeid, $err)
            if !$tag_heal_failed{$storeid}++;
        return 0;
    }
    delete $tag_heal_failed{$storeid};    # a later failure is reported again
    $vd->{Description} = $new;
    ssy_log('info', "tagged vDisk %s ('%s') as %s", $vd->{Id}, $vd->{Caption} // '?', $tag);
    return 1;
}

# How long a new vDisk may take to show up healthy. alloc_image runs inside
# PVE's storage lock, which aborts after 60 s; 40 s leaves time to delete the
# vDisk again (20 s or more on an NVMe SAN).
our $VD_CREATE_WAIT_SECS = 40;

# A sub of its own so the unit tests can stub the wait out.
sub ssy_sleep { sleep($_[0]) }

sub ssy_vd_from_vdt {
    my ($scfg, $storeid, $size_GiB, $vmid, $name) = @_;

    my ($vdt_id, $vdt_alias, $nvme_enabled) = ssy_get_vdt_info($scfg, $storeid);

    my $vd_name;
    if ($name) {
        $vd_name = "$name-$vdt_alias";
    } else {
        $vd_name = "$vmid-$vdt_alias";
    }
    
    if ($size_GiB > 0 && $size_GiB < 1) {
        $size_GiB = 1; # enforce minimum size of 1 GB
    }

    my $start = time();    # the create request itself counts against the wait budget
    my $vd = ssy_request('CREATE VD from VD Template', $scfg, $storeid, 'POST', '1.0/virtualdisks', {
        VirtualDiskTemplate => $vdt_id,
        Name => $vd_name,
        Description => ssy_vm_tag($storeid, $vmid),
        Size => "$size_GiB GB",
        Count => 1,
    });

    if (ref($vd) eq 'ARRAY') {
        my $vd_id = $vd->[0]{Id}; # getting the first element in the array is the new VD as we are creating only one VD
	    my $ScsiDeviceIdString = $vd->[0]{ScsiDeviceIdString};

        # SANsymphony's vDisk list can lag a create, so "not listed yet" is
        # waited out like "not healthy yet" (SSV-27509). A failed list call is
        # retried within the same wall-clock budget. On a timeout the new VD
        # is deleted again.
        my $max_wait = $VD_CREATE_WAIT_SECS;
        my $waited = 0;
        while (1)
        {
            my $vds = eval { ssy_get_vds($scfg, $storeid) };
            my $list_err = $@;
            my ($vd, $health);
            if ($list_err) {
                (my $e = $list_err) =~ s/\s+\z//;
                ssy_log('warning', "create vDisk %s ('%s'): listing vDisks failed, "
                                 . "retrying: %s", $vd_id, $vd_name, $e);
            } else {
                ($vd) = grep { lc($_->{Id}) eq lc($vd_id) } @$vds;
                $health = $vd ? ($vd->{DiskStatus} // '') : undef;
                last if defined($health) && $health eq '0';
                print "Waiting for VD '$vd_name' to " . ($vd ? "become healthy... DiskStatus=$health" : "be listed")
                    . "\n" if $DEBUG;
            }

            if ($waited >= $max_wait || time() - $start >= $max_wait)
            {
                if ($list_err) {
                    ssy_cleanup_failed_vd($scfg, $storeid, $vd_id, $vd_name, $list_err);
                    die $list_err;
                }
                my $msg = $vd
                    ? "VD '$vd_name' did not become healthy within ${max_wait}s (DiskStatus=$health)"
                    : "VD '$vd_name' not found in virtual disk list within ${max_wait}s after creation";
                ssy_cleanup_failed_vd($scfg, $storeid, $vd_id, $vd_name, $msg);
                die "$LOG_PREFIX: $msg\n";
            }

            ssy_sleep(1);
            $waited++;
        }

        print "VD '$vd_name' is healthy after ${waited}s\n" if $DEBUG;
        print "$LOG_PREFIX: SANsymphony VD got created successfully with Virtual Disk ID = $vd_id\n";
        ssy_log('info', "created vDisk %s ('%s', ScsiDeviceIdString %s) healthy after %ds",
                $vd_id, $vd_name, $ScsiDeviceIdString // '-', $waited);
        return ($vd_id, $vd_name, $ScsiDeviceIdString);
    } else {
        ssy_log('err', "create vDisk: unexpected response format from the "
                     . "SANsymphony API");
        die "$LOG_PREFIX: Unexpected response format from SANsymphony API\n";
    }
}

sub ssy_serve_vd {
    my ($scfg, $storeid, $host_id, $vd_id, $lun) = @_;

    ssy_request('SERVE VD', $scfg, $storeid, 'POST', "1.0/virtualdisks/$vd_id", {
        Operation => 'Serve',
        Host => $host_id,
        Redundancy => 'true',
        StartingLUN => $lun
    });
    print "$LOG_PREFIX: SANsymphony VD {$vd_id} got served to host {$host_id} successfully\n";
    ssy_log('info', "served vDisk %s to host %s at LUN %s", $vd_id, $host_id, $lun);

}

sub ssy_get_lun {
    my ($scfg, $storeid, $vd_id) = @_;
    
    my $data = ssy_request('GET Virtual Logical Units', $scfg, $storeid, 'GET', "1.0/virtuallogicalunits");

    my @used_luns = ();
    foreach my $entry (@$data) {
        if ($entry->{Type} eq '1'){ # Type 1 is for Type 'Client', we are ignoring Type Mirror here
            push @used_luns, $entry->{Lun}{Quad};
        }
    }

    my $lun = 0;
    while ($lun < 255) { # LUNs are limited to 0-254
        if (!grep { $_ == $lun } @used_luns) {
            last;
        }
        $lun++;
    }

    if ($lun >= 255) {
        # The caller must delete the new VD (alloc_image's eval does).
        die "$LOG_PREFIX: No free LUNs available for serving the new VD\n";
    }

    return $lun;
}

# Clean up after a vDisk create that could not be completed (SSV-27509):
# unserve, then delete. Never dies; a vDisk that could not be deleted is
# logged at ERROR with its id and name.
sub ssy_cleanup_failed_vd {
    my ($scfg, $storeid, $vd_id, $vd_name, $reason, @served) = @_;
    my $why = $reason // ''; $why =~ s/\s+\z//;
    ssy_log('err', "create of vDisk %s ('%s') on '%s' failed (%s) - cleaning up",
            $vd_id, $vd_name // '?', $storeid, $why);
    print "$LOG_PREFIX: unable to allocate the disk - deleting the vDisk that was created\n";
    foreach my $host_id (@served) {
        eval {
            ssy_request('UNSERVE VD', $scfg, $storeid, 'POST', "1.0/virtualdisks/$vd_id", {
                Operation => 'Unserve',
                Host => $host_id,
            });
        };
        if (my $err = $@) {
            $err =~ s/\s+\z//;
            ssy_log('err', "cleanup: could not unserve vDisk %s ('%s') from host %s: %s",
                    $vd_id, $vd_name // '?', $host_id, $err);
        }
    }
    eval { ssy_request('DELETE VD', $scfg, $storeid, 'DELETE', "1.0/virtualdisks/$vd_id"); };
    if (my $err = $@) {
        $err =~ s/\s+\z//;
        ssy_log('err', "cleanup: could not delete vDisk %s ('%s') on '%s': %s -- "
                     . "delete it on the SAN, it is not used by any VM",
                $vd_id, $vd_name // '?', $storeid, $err);
        return 0;
    }
    ssy_log('info', "cleanup: deleted vDisk %s ('%s') on '%s'", $vd_id, $vd_name // '?', $storeid);
    return 1;
}

sub ssy_unserve_delete_vd {
    my ($vd_id, $scfg, $storeid, @host_ids) = @_;

    my $data;
    foreach my $host_id (@host_ids){
        ssy_log('info', "unserving vDisk %s from host %s", $vd_id, $host_id);
        $data = ssy_request('UNSERVE VD', $scfg, $storeid, 'POST', "1.0/virtualdisks/$vd_id", {
            Operation => 'Unserve',
            Host => $host_id,
        });
    }

    ssy_log('info', "deleting vDisk %s on '%s'", $vd_id, $storeid);
    $data = ssy_request('DELETE VD', $scfg, $storeid, 'DELETE', "1.0/virtualdisks/$vd_id");
}

# Keep all VDs of a VM (2+) in one VD group named after the VM id.
# VDs are matched by SCSI id, groups by VirtualDiskGroupId - never by caption.
sub ssy_ensure_vd_group {
    my ($class, $scfg, $storeid, $vmid, $new_vd_id) = @_;

    # VDs are tagged with their owner at creation (ssy_vd_from_vdt), so the earlier
    # disks of a multi-disk create are found before PVE has written the VM config.
    my $owner_tag = ssy_vm_tag($storeid, $vmid);

    my $vds = ssy_get_vds($scfg, $storeid);

    my %ids;    # lc(wwid or nvme-uuid) of the VM's disks this node already lists
    foreach my $img (@{ $class->list_images($storeid, $scfg, $vmid, undef, { ssy_vds => $vds }) }) {
        $ids{lc($1)} = 1 if $img->{volid} =~ /\d+\.\d+\.\d+\.scsi-3(\w+):\d+$/
                         || $img->{volid} =~ /\d+\.\d+\.\d+\.(nvme-uuid\.[^:]+):\d+$/;
    }

    # A vDisk that only carries the tag must also be served: an unserved one is
    # the orphan of a failed create and must not be grouped (SSV-27509).
    # IsServed absent (older PSP): the tag alone decides.
    my @vm_vds;
    foreach my $vd (@$vds) {
        next if lc($vd->{Id}) eq lc($new_vd_id);
        my $sid = $vd->{ScsiDeviceIdString};
        my $in_conf = defined($sid)
            && ($ids{lc($sid)} || $ids{lc(eval { wwn_to_nvme_uuid($sid) } // '')});
        my ($tag_store, $tag_vmid) = ssy_parse_vm_tag($vd->{Description});
        my $tagged = defined($tag_vmid) && $tag_vmid == $vmid
            && (!defined($tag_store) || $tag_store eq $storeid);
        next if !$in_conf && !$tagged;
        if (!$in_conf && defined($vd->{IsServed}) && !$vd->{IsServed}) {
            ssy_log('warning', "vDisk %s ('%s') is tagged %s but served to no host -- "
                             . "an orphan from a failed create? Not grouping it with VM %s",
                    $vd->{Id}, $vd->{Caption} // '?', $owner_tag, $vmid);
            next;
        }
        push @vm_vds, $vd;
    }
    return if !@vm_vds;    # single VD: no group

    my @disks = ((map { $_->{Id} } @vm_vds), $new_vd_id);
    my %want = map { lc($_) => 1 } @disks;

    my ($gid) = grep { defined && length } map { $_->{VirtualDiskGroupId} } @vm_vds;
    if ($gid) {
        # never extend a group that holds VDs of other VMs
        if (grep { lc($_->{VirtualDiskGroupId} // '') eq lc($gid) && !$want{lc($_->{Id})} } @$vds) {
            ssy_log('warning', "VD group %s holds VDs of other VMs, leaving it alone", $gid);
            return;
        }
        my @missing = grep { my $id = $_; !grep { lc($_->{Id}) eq lc($id) && lc($_->{VirtualDiskGroupId} // '') eq lc($gid) } @$vds } @disks;
        ssy_request('ADD VDs to VD Group', $scfg, $storeid, 'POST', "1.0/virtualdiskgroups/$gid/virtualdisks",
            { VirtualDisks => \@missing }) if @missing;
        return;
    }

    # groups already named like this VM, so cleanup below never touches one that predates the create
    my $before = eval { ssy_request('GET VD Groups', $scfg, $storeid, 'GET', '1.0/virtualdiskgroups') } // [];
    my %preexisting = map { lc($_->{Id} // '') => 1 } @$before;
    eval {
        ssy_request('CREATE VD Group', $scfg, $storeid, 'POST', '1.0/virtualdiskgroups', {
            Name => "$vmid",
            Description => "VDs of Proxmox VM $vmid, managed by the proxmox storage plugin",
            Disks => \@disks,
        });
    };
    if (my $err = $@) {
        # a failed create can leave an empty group behind
        eval {
            my $now = ssy_get_vds($scfg, $storeid);
            my $groups = ssy_request('GET VD Groups', $scfg, $storeid, 'GET', '1.0/virtualdiskgroups');
            foreach my $g (grep { ($_->{Caption} // '') eq "$vmid" && !$preexisting{lc($_->{Id} // '')} } @$groups) {
                next if grep { lc($_->{VirtualDiskGroupId} // '') eq lc($g->{Id}) } @$now;
                ssy_request('DELETE VD Group', $scfg, $storeid, 'DELETE', "1.0/virtualdiskgroups/$g->{Id}");
            }
        };
        die $err;
    }
}

sub load_stable_scsi_paths {

    my $stable_paths = {};

    my $stabledir = "/dev/disk/by-id";

    if (my $dh = IO::Dir->new($stabledir)) {
	    foreach my $tmp (sort $dh->read) {
            # exclude filenames with part in name (same disk but partitions) and the ID associated with DataCore_Virtual_Disk
            # use only filenames with scsi(with multipath i have the same device
            # with dm-uuid-mpath , dm-name and scsi in name)
            if($tmp !~ m/-part\d+$/ && $tmp !~ m/DataCore_Virtual_Disk_[A-Fa-f0-9]{32}/ && $tmp =~ m/^scsi-/) {
                my $path = "$stabledir/$tmp";
                my $bdevdest = readlink($path);

                if ($bdevdest && $bdevdest =~ m|^../../([^/]+)|) {
                    $stable_paths->{$1}=$tmp;
                }
            }
        }
        $dh->close;
    }
    return $stable_paths;
}

sub iscsi_device_list {
    my $res = {};
    my $volid;

    my $dirname = '/sys/class/iscsi_session';

    my $stable_paths = load_stable_scsi_paths();

    dir_glob_foreach($dirname, 'session(\d+)', sub {
        my ($ent, $session) = @_;

        my $target = file_read_firstline("$dirname/$ent/targetname");
        return if !$target;

        my (undef, $host) = dir_glob_regex("$dirname/$ent/device", 'target(\d+):.*');
        return if !defined($host);

        dir_glob_foreach("/sys/bus/scsi/devices", "$host:" . '(\d+):(\d+):(\d+)', sub {
            my ($tmp, $channel, $id, $lun) = @_;
            
            my $vendor = file_read_firstline("/sys/bus/scsi/devices/$tmp/vendor");
            my $wwid = file_read_firstline("/sys/bus/scsi/devices/$tmp/wwid");

            my $type = file_read_firstline("/sys/bus/scsi/devices/$tmp/type");
            return if !defined($type) || $type ne '0';

            my $bdev;
            if (-d "/sys/bus/scsi/devices/$tmp/block") {
                (undef, $bdev) = dir_glob_regex("/sys/bus/scsi/devices/$tmp/block/", '([A-Za-z]\S*)');
            } else {
                (undef, $bdev) = dir_glob_regex("/sys/bus/scsi/devices/$tmp", 'block:(\S+)');
            }
            return if !$bdev;

            if (-d "/sys/block/$bdev/holders") {
                my $multipathdev = dir_glob_regex("/sys/block/$bdev/holders", '[A-Za-z]\S*');
                $bdev = $multipathdev if $multipathdev;
            }

            my $blockdev = $stable_paths->{$bdev};
            return if !$blockdev;

            my $size = file_read_firstline("/sys/block/$bdev/size");
            return if !$size;

            # ":0" is a placeholder: list_images fills in the owner (ssy_owner_map)
            $volid = "$channel.$id.$lun.$blockdev:0";

            $res->{$target}->{$volid} = {
                'bdev' => $bdev,
                'volid' => $volid,
                'vendor' => $vendor,
                'wwid' => $wwid,
                'format' => 'raw',
                'size' => int($size * 512),
                'channel' => int($channel),
                'id' => int($id),
                'lun' => int($lun),
            };
        });
    });
    return $res;
}

sub load_stable_nvme_paths {
    my $stable_paths = {};
    my $stabledir = "/dev/disk/by-id";

    if (my $dh = IO::Dir->new($stabledir)) {
        foreach my $tmp (sort $dh->read) {
            next if $tmp =~ m/-part\d+$/;
            next unless $tmp =~ m/^nvme-uuid\./;

            my $path = "$stabledir/$tmp";
            my $bdevdest = readlink($path);

            if ($bdevdest && $bdevdest =~ m|^../../([^/]+)|) {
                $stable_paths->{$1} = $tmp;  # e.g. nvme0n1 -> nvme-uuid.xxxx-xxxx-...
            }
        }
        $dh->close;
    }

    print "load_stable_nvme_paths:\n" . ssy_redact(Dumper($stable_paths)) . "\n" if $DEBUG;
    return $stable_paths;
}

sub nvme_tcp_device_list {
    my $res = {};
    my $dirname = '/sys/class/nvme';

    # Two controllers expose the same merged namespace: emit it once.
    my %seen_bdev;

    my $stable_paths = load_stable_nvme_paths();

    dir_glob_foreach($dirname, 'nvme(\d+)', sub {
        my ($ent, $ctrl_num) = @_;
        # $ent = "nvme1", $ctrl_num = "1"

        my $transport = file_read_firstline("$dirname/$ent/transport");
        return if !$transport || $transport ne 'tcp';

        my $subsysnqn = file_read_firstline("$dirname/$ent/subsysnqn");
        return if !$subsysnqn;

        my $state = file_read_firstline("$dirname/$ent/state");
        return if !$state || $state !~ /^live/;

        my $address = file_read_firstline("$dirname/$ent/address");
        return if !$address;
        my ($traddr)  = $address =~ /traddr=([^,]+)/;
        my ($trsvcid) = $address =~ /trsvcid=([^,]+)/;

        my $model = file_read_firstline("$dirname/$ent/model");

        # Native-multipath layout:  nvme<subsys>c<ctrl>n<ns>  (no block entry)
        # Standard layout:          nvme<subsys>n<ns>          (has block entry)
        dir_glob_foreach("$dirname/$ent", 'nvme(\d+)(?:c\d+)?n(\d+)', sub {
            my ($ns_ent, $subsys_num, $ns_num) = @_;

            # merged block device name: nvme0c1n1 -> nvme0n1
            my $bdev = "nvme${subsys_num}n${ns_num}";
            print "nvme_tcp_device_list()-> bdev:$bdev\n" if $DEBUG;

            return if $seen_bdev{$bdev}++;

            return if !-d "/sys/block/$bdev";

            # nsid lives on the merged namespace, not the per-path entry
            my $nsid = file_read_firstline("/sys/block/$bdev/nsid");
            return if !defined($nsid);

            my $wwid = file_read_firstline("/sys/block/$bdev/wwid");

            if (-d "/sys/block/$bdev/holders") {
                my $multipathdev = dir_glob_regex("/sys/block/$bdev/holders", '[A-Za-z]\S*');
                $bdev = $multipathdev if $multipathdev;
            }

            my $blockdev = $stable_paths->{$bdev};
            return if !$blockdev;

            my $size = file_read_firstline("/sys/block/$bdev/size");
            return if !$size;

            my $volid;
            if ($blockdev =~ /^(nvme-uuid\.[^.]+)/) {
                # ":0" is a placeholder: list_images fills in the owner (ssy_owner_map)
                $volid = "0.$ctrl_num.$nsid.$blockdev:0";
            } else {
                $volid = "$blockdev.$bdev:0";
            }

            $res->{$subsysnqn}->{$volid} = {
                'bdev'       => $bdev,
                'volid'      => $volid,
                'vendor'     => $model,
                'wwid'       => $wwid,
                'format'     => 'raw',
                'size'       => int($size * 512),
                'controller' => $ent,
                'nsid'       => int($nsid),
                'traddr'     => $traddr,
                'trsvcid'    => $trsvcid,
                'channel'    => int($ctrl_num),   # nvme controller index (e.g. 1 from nvme1)
                'id'         => 0,
                'lun'        => int($nsid),     # namespace ID plays the LUN role
            };
        });
    });

    return $res;
}

sub parse_volname {
    my ($class, $volname) = @_;

    print "parse_volname() Volume name: $volname\n" if $DEBUG;

    if ($volname =~ m/^(nvme-uuid\.[^.]+)\.[^:]+:(\d+)$/) #Get NVMe uuid, VD name and VM id
    {
        my ($name, $vmid) = ($1, $2);
        return ('images', $name, int($vmid), undef, undef, undef, 'raw');
    }
    elsif ($volname =~ m!^\d+\.\d+\.\d+\.(\S+):(\d*)$!)
    {
        return ('images', $1, $2, undef, undef, undef, 'raw');
    }

    die "$LOG_PREFIX: unable to parse volume name '$volname'\n";
}

sub filesystem_path {
    my ($class, $scfg, $volname, $snapname) = @_;

    die "$LOG_PREFIX: snapshot is not possible on iscsi storage\n" if defined($snapname);

    my ($vtype, $name, $vmid) = $class->parse_volname($volname);

    my $path = "/dev/disk/by-id/$name";

    return wantarray ? ($path, $vmid, $vtype) : $path;
}

sub list_volumes {
    my ($class, $storeid, $scfg, $vmid, $content_types) = @_;
    $DEBUG = ssy_debug_enabled($scfg);

    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::list_volumes\n" if $DEBUG;

    my $res = $class->list_images($storeid, $scfg, $vmid);

    for my $item (@$res) {
	    $item->{content} = 'images';
    }

    return $res;
}

sub list_images {
    my ($class, $storeid, $scfg, $vmid, $vollist, $cache) = @_;
    $DEBUG = ssy_debug_enabled($scfg);

    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::list_images\n" if $DEBUG;

    my $res = [];

    my @ssy_targets = split(/\s*,\s*/, $scfg->{targets});

    # Dies when the SAN cannot be asked: an empty list would read as "no volumes",
    # and PVE acts on that (qm rescan, qm destroy --destroy-unreferenced-disks).
    my $owners = $cache->{ssy_owner_map}->{$storeid}
        //= ssy_owner_map($scfg, $storeid, $cache->{ssy_vds});
    my ($heals, $heal_fails) = (0, 0);
    my %seen;
    my $heal_until = time() + $TAG_HEAL_SECS;

    my $devices;
    if ($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp') {
        $cache->{nvme_devices} = nvme_tcp_device_list() if !$cache->{nvme_devices};
        $devices = $cache->{nvme_devices};
    } else {
        $cache->{iscsi_devices} = iscsi_device_list() if !$cache->{iscsi_devices};
        $devices = $cache->{iscsi_devices};
    }

    foreach my $target (@ssy_targets) {
        my $dat = $devices->{$target};
        next if !$dat;

        foreach my $devname (keys %$dat) {
            print "list_images() -> foreach loop volname: $devname\n" if $DEBUG;

            # The local device's wwid / nvme uuid, as ssy_owner_map keys it
            my ($key) = $devname =~ /\.scsi-3(\w+):\d+$/;
            ($key) = $devname =~ /(nvme-uuid\.[^:.]+)[^:]*:\d+$/ if !defined($key);

            my $own = defined($key) ? $owners->{lc($key)} : undef;
            next if !$own;
            my $owner = $own->{vmid};

            if ($own->{heal} && $heals < $TAG_HEALS_PER_LIST && time() < $heal_until) {
                $heals++;
                $own->{heal} = 0;
                # One vDisk may refuse a write the others accept, so only a run of
                # failures stops the listing (REST down / no permission), not the first.
                if (ssy_ensure_vd_tag($scfg, $storeid, $own->{vd}, $owner)) {
                    $heal_fails = 0;
                } elsif (++$heal_fails >= 3) {
                    $heals = $TAG_HEALS_PER_LIST;
                }
            }

            (my $volname = $devname) =~ s/:\d+$/:$owner/;
            my $volid = "$storeid:$volname";

            if ($vollist) {
                my $found = grep { $_ eq $volid } @$vollist;
                next if !$found;
            } else {
                # $vmid undef or 0 means "show all", otherwise filter by owner
                next if defined($vmid) && $vmid ne '0' && ($owner != $vmid);
            }

            # A copy: the device list is cached and shared between storages
            my $info = { %{ $dat->{$devname} }, volid => $volid, vmid => $owner };

            push @$res, $info if !$seen{$info->{volid}}++;
        }
    }

    return $res;
}

sub check_connection {
    my ($class, $storeid, $scfg) = @_;
    $DEBUG = ssy_debug_enabled($scfg);

    print "Debug :: PVE::Storage::Custom::SANsymphonyPlugin::sub::check_connection\n" if $DEBUG;
    my $cache = {};
    my $api_version = $class->api();

    my @ssy_portals = split(/\s*,\s*/, $scfg->{portals});
    my @ssy_targets = split(/\s*,\s*/, $scfg->{targets});

    # SSV-27507: return 0, never die - migration calls this without eval.
    if ($scfg->{protocol} && $scfg->{protocol} eq 'nvme-tcp') {
        return 0 if !assert_nvme_support(1);

        my $target = $ssy_targets[0]; # NVMe supports a single target
        foreach my $portal (@ssy_portals) {
            my $result = nvme_test_portal($target, $portal, $cache);
            return $result if $result;
        }

        return 0;
    }
    else {
        return 0 if !assert_iscsi_support(1);

        for (my $i = 0; $i < scalar @ssy_portals; $i++) {
            my $result;
            if ($api_version < 11) {
                $result = PVE::Storage::ISCSIPlugin::iscsi_test_portal($ssy_portals[$i]);
            } else {
                $result = PVE::Storage::ISCSIPlugin::iscsi_test_portal($ssy_targets[$i], $ssy_portals[$i], $cache);
            }
            return $result if $result;
        }

        return 0;
    }
}

sub create_base {
    my ($class, $storeid, $scfg, $volname) = @_;

    die "$LOG_PREFIX: can't create base images in iscsi storage\n";
}

sub clone_image {
    my ($class, $scfg, $storeid, $volname, $vmid, $snap) = @_;

    die "$LOG_PREFIX: can't clone images in iscsi storage\n";
}

# ---- Proxmox snapshots ------------------------------------------------------
# One Proxmox snapshot is one differential SANsymphony snapshot. Its name is
# stored in the Description of the snapshot's own vDisk, because DataCore may
# alter a duplicate Name.

our $SNAP_WAIT_SECS = 60;
our $REVERT_LOG_SECS = 15;
our $REVERT_SETTLE_SECS = 5;

sub ssy_snap_tag { return "[Proxmox snapshot $_[0]]" }
our $SNAP_TAG_RE = qr/\[Proxmox snapshot ([^\]]+)\]/;

sub ssy_vd_id_from_volname {
    my ($scfg, $storeid, $volname) = @_;

    my $vd_id;
    if ($volname =~ /^\d+\.\d+\.\d+\.scsi-3(\w+):\d+$/) {
        $vd_id = ssy_get_vd_id_from_wwid($scfg, $1, $storeid);
    } elsif ($volname =~ /^\d+\.\d+\.\d+\.(nvme-uuid\.[^:]+):/) {
        $vd_id = ssy_get_vd_id_from_nvmeuuid($scfg, $1, $storeid);
    }
    die "$LOG_PREFIX: no SANsymphony vDisk found for volume '$volname'\n" if !$vd_id;
    return $vd_id;
}

# { <snapname> => <snapshot record + vdisk> } for one vDisk. Snapshot records
# name logical disks, so vDisks are resolved through the logical disk list.
sub ssy_volume_snapshots {
    my ($scfg, $storeid, $vd_id) = @_;

    my @all = @{ ssy_request('GET Snapshots', $scfg, $storeid, 'GET', '1.0/snapshots') } or return {};
    my %vd_of_ld = map { lc($_->{Id}) => lc($_->{VirtualDiskId} // '') }
        @{ ssy_request('GET Logical Disks', $scfg, $storeid, 'GET', '1.0/logicaldisks') };
    my %vd_by_id = map { lc($_->{Id}) => $_ } @{ ssy_get_vds($scfg, $storeid) };

    my %snapshots;
    foreach my $s (@all) {
        my ($source_vd, $snapshot_vd) =
            map { $vd_of_ld{ lc($_ // '') } // '' } @$s{qw(SourceLogicalDiskId DestinationLogicalDiskId)};
        next if $source_vd ne lc($vd_id);
        my $vdisk = $vd_by_id{$snapshot_vd} or next;
        $snapshots{$1} = { %$s, vdisk => $vdisk } if ($vdisk->{Description} // '') =~ $SNAP_TAG_RE;
    }
    return \%snapshots;
}

sub ssy_find_snapshot {
    my ($scfg, $storeid, $volname, $snap) = @_;

    my $vd_id = ssy_vd_id_from_volname($scfg, $storeid, $volname);
    return ssy_volume_snapshots($scfg, $storeid, $vd_id)->{$snap};
}

# Waits until the snapshot is healthy and idle. A new snapshot is not a
# point-in-time copy before that. A revert ($revert) runs in the background and
# can take long, so it has no deadline: it logs progress and ends when the
# snapshot is idle, or has been neither healthy nor busy for $SNAP_WAIT_SECS.
sub ssy_wait_snapshot_ready {
    my ($scfg, $storeid, $snapshot_id, $snap, $revert) = @_;

    my $start = ssy_now();
    local $DEADLINE = $revert ? undef : $start + $SNAP_WAIT_SECS;
    my ($s, $stopped_at, $rest_err, $began);
    my $said = $start;
    until (ssy_past_deadline()) {
        # A failed poll says nothing about a running revert: keep waiting.
        local $SSY_QUIET = $revert;
        my $list = eval { ssy_request('GET Snapshots', $scfg, $storeid, 'GET', '1.0/snapshots') };
        die $@ if $@ && !$revert;
        print "$LOG_PREFIX: cannot ask SANsymphony about the revert, still waiting: "
            . ($@ =~ s/\s+\z//r) . "\n" if $@ && !$rest_err;
        $rest_err = $@;
        ($s) = grep { $_->{Id} eq $snapshot_id } @{ $list // [] };
        my $ready = $s && $s->{State} && !$s->{Failure} && !$s->{ActiveOperation};
        return if $ready && !$revert;
        if ($revert) {
            my $now = ssy_now();
            # Idle also looks like a revert that has not begun yet.
            $began ||= $s && $s->{ActiveOperation};
            return if $ready && ($began || $now - $start >= $REVERT_SETTLE_SECS);
            if (!$rest_err) {
                $stopped_at = $ready || ($s && $s->{ActiveOperation}) ? undef : $stopped_at // $now;
                last if defined($stopped_at) && $now - $stopped_at >= $SNAP_WAIT_SECS;
            }
            if ($now - $said >= $REVERT_LOG_SECS) {
                print "$LOG_PREFIX: reverting to snapshot '$snap', " . int($now - $start) . " s so far\n";
                $said = $now;
            }
        }
        usleep($revert ? 4 * $POLL_USEC : $POLL_USEC);
    }
    die "$LOG_PREFIX: snapshot '$snap' "
        . ($revert ? "is not healthy after the revert" : "was not ready after $SNAP_WAIT_SECS s")
        . ($s ? sprintf(" (State %s, Failure %s, ActiveOperation %s)",
                        map { $_ // '?' } @$s{qw(State Failure ActiveOperation)})
              : " (not listed by SANsymphony)") . "\n";
}

sub volume_snapshot {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    $DEBUG = ssy_debug_enabled($scfg);

    my $vd_id = ssy_vd_id_from_volname($scfg, $storeid, $volname);
    my $pool = ssy_get_vdt($scfg, $storeid)->{DefaultSnapshotPoolId}
        or die "$LOG_PREFIX: cannot snapshot '$volname': the virtual disk template "
             . "'$scfg->{vdTemplateName}' has no preferred snapshot pool. "
             . "Set one on the template in SANsymphony and try again.\n";

    # Same name already on the SAN: left over from a failed create.
    if (my $old = ssy_volume_snapshots($scfg, $storeid, $vd_id)->{$snap}) {
        ssy_log('warning', "replacing SANsymphony snapshot %s of '%s': it is already named '%s' "
                         . "and unknown to Proxmox", $old->{Id}, $volname, $snap);
        ssy_delete_snapshot($scfg, $storeid, $old);
    }

    ssy_log('info', "snapshot '%s' of vDisk %s ('%s' on '%s')", $snap, $vd_id, $volname, $storeid);
    my $created = ssy_request('Create Snapshot', $scfg, $storeid, 'POST', '1.0/snapshots', {
        VirtualDisk     => $vd_id,
        Name            => "pve-$snap",
        Description     => ssy_snap_tag($snap),
        DestinationPool => $pool,
        Type            => 0,    # differential
    });
    my $id = (ref($created) eq 'HASH' && $created->{Id})
        or die "$LOG_PREFIX: SANsymphony returned no id for the new snapshot '$snap'\n";
    eval { ssy_wait_snapshot_ready($scfg, $storeid, $id, $snap) };
    if (my $err = $@) {
        eval { ssy_request('Delete Snapshot', $scfg, $storeid, 'DELETE', "1.0/snapshots/$id") };
        ssy_log('err', "could not delete unusable snapshot %s of '%s': %s", $id, $volname, $@) if $@;
        die $err;
    }

    return undef;
}

sub volume_snapshot_delete {
    my ($class, $scfg, $storeid, $volname, $snap, $running) = @_;
    $DEBUG = ssy_debug_enabled($scfg);

    my $s = ssy_find_snapshot_if_volume($scfg, $storeid, $volname, $snap);
    if (!$s) {
        ssy_log('info', "snapshot '%s' of '%s' is already gone", $snap, $volname);
        return undef;
    }

    ssy_log('info', "delete snapshot '%s' of '%s' on '%s'", $snap, $volname, $storeid);
    ssy_delete_snapshot($scfg, $storeid, $s);

    return undef;
}

# ssy_find_snapshot for the callers that clean up: no vDisk, no snapshot.
sub ssy_find_snapshot_if_volume {
    my $s = eval { ssy_find_snapshot(@_) };
    die $@ if $@ && $@ !~ /no SANsymphony vDisk found/;
    ssy_log('warning', "volume '%s' has no vDisk on SANsymphony: its snapshot '%s' is treated as gone",
            @_[2, 3]) if $@;
    return $s;
}

sub ssy_delete_snapshot {
    my ($scfg, $storeid, $s) = @_;

    # SANsymphony refuses to delete a snapshot that is still served, and any
    # node may have attached it for a clone.
    ssy_detach_snapshot($scfg, $storeid, $s->{vdisk}, ssy_get_host_ids($scfg, $storeid))
        if ssy_is_served($s->{vdisk});
    ssy_request('Delete Snapshot', $scfg, $storeid, 'DELETE', "1.0/snapshots/$s->{Id}");
}

sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    $DEBUG = ssy_debug_enabled($scfg);

    my $s = ssy_find_snapshot($scfg, $storeid, $volname, $snap)
        or die "$LOG_PREFIX: cannot roll back '$volname': snapshot '$snap' not found on SANsymphony\n";

    ssy_log('info', "roll back '%s' on '%s' to snapshot '%s'", $volname, $storeid, $snap);
    eval {
        ssy_request('Revert Snapshot', $scfg, $storeid, 'POST', "1.0/snapshots/$s->{Id}", {
            Operation => 'Revert',
        });
        ssy_wait_snapshot_ready($scfg, $storeid, $s->{Id}, $snap, 1);
        ssy_wait_reverted_device($class->filesystem_path($scfg, $volname));
    };
    if (my $err = $@) {
        # Proxmox keeps 'lock: rollback' on the VM after a failed rollback
        my $vmid = ($class->parse_volname($volname))[2];
        die "$err$LOG_PREFIX: the rollback of VM $vmid did not complete and the VM stays locked. "
          . "When SANsymphony is idle, run 'qm unlock $vmid' and roll back again.\n";
    }

    return undef;
}

# Drops the cached blocks and waits until the device is readable again (paths
# can take minutes to return after a revert). No deadline.
sub ssy_wait_reverted_device {
    my ($path) = @_;

    local $DEADLINE;
    my @quiet = (outfunc => sub {}, errfunc => sub {});
    my $said = ssy_now();
    while (-b $path) {
        return if eval {
            run_command(['blockdev', '--flushbufs', $path], @quiet, timeout => ssy_cmd_timeout());
            run_command(['dd', "if=$path", 'of=/dev/null', 'bs=4096', 'count=1', 'iflag=direct'],
                        @quiet, timeout => ssy_cmd_timeout());
            1;
        };
        if (ssy_now() - $said >= $REVERT_LOG_SECS) {
            print "$LOG_PREFIX: waiting for '$path' to be readable again after the revert\n";
            $said = ssy_now();
        }
        usleep($POLL_USEC);
    }
    return;
}

# ---- serving a snapshot to a host (full clone from a snapshot) -------------
# The snapshot's vDisk is served to the node doing the copy and stays served:
# another clone on that node may be reading it. Deleting the snapshot or its
# volume detaches it from every node.

sub ssy_device_path {
    my ($scfg, $wwid) = @_;
    my ($id) = ($wwid // '') =~ /^([0-9A-Fa-f]{32})$/
        or die "$LOG_PREFIX: unexpected vDisk SCSI id '" . ($wwid // '') . "'\n";
    return '/dev/disk/by-id/' . (ssy_is_nvme($scfg) ? wwn_to_nvme_uuid($id) : 'scsi-3' . lc($id));
}

sub ssy_local_host_id {
    my ($scfg, $storeid) = @_;

    my $node = PVE::INotify::nodename();
    my $initiator = ssy_read_initiator(ssy_initiator_file($node, $scfg));
    return ssy_find_host_id_by_port($scfg, $storeid, $initiator)
        // die "$LOG_PREFIX: No registered DataCore host found for node '$node'; activate the storage on that node\n";
}

sub ssy_attach_snapshot {
    my ($class, $storeid, $scfg, $volname, $snap) = @_;

    my $s = ssy_find_snapshot($scfg, $storeid, $volname, $snap)
        or die "$LOG_PREFIX: snapshot '$snap' of '$volname' not found on SANsymphony\n";
    my $vdisk = $s->{vdisk};
    my $attached = sub { -b ssy_device_path($scfg, $vdisk->{ScsiDeviceIdString}) };
    return if $attached->();

    my $host_id = ssy_local_host_id($scfg, $storeid);
    ssy_log('info', "attaching snapshot '%s' of '%s' to this node", $snap, $volname);
    # Same lock as an allocation (both pick a free LUN); it may be held a while.
    $class->cluster_lock_storage($storeid, $scfg->{shared}, 60, sub {
        # A parallel clone may have attached it while we waited for the lock.
        return if $attached->();
        # VM id 0: belongs to no VM, joins no VD group
        eval { ssy_alloc_serve_and_wait($class, $storeid, $scfg, 0, $vdisk->{Id},
                                        $vdisk->{ScsiDeviceIdString}, [], $host_id) };
        if (my $err = $@) { ssy_detach_snapshot($scfg, $storeid, $vdisk, $host_id); die $err; }
    });
}

# Older PSPs report no IsServed: assume served.
sub ssy_is_served { return $_[0]->{IsServed} // 1 }

sub ssy_detach_snapshot {
    my ($scfg, $storeid, $vdisk, @host_ids) = @_;

    local $SSY_QUIET = 1;    # hosts that never had it refuse
    foreach my $host_id (@host_ids) {
        eval {
            ssy_request('UNSERVE VD', $scfg, $storeid, 'POST', "1.0/virtualdisks/$vdisk->{Id}", {
                Operation => 'Unserve',
                Host => $host_id,
            });
        };
    }

    return if ssy_is_nvme($scfg);
    my ($wwid) = lc($vdisk->{ScsiDeviceIdString} // '') =~ /^([0-9a-f]{32})$/ or return;
    eval { run_command(['multipath', '-f', "3$wwid"], outfunc => sub {}, errfunc => sub {}); };
    ssy_delete_scsi_paths($wwid);
}

sub path {
    my ($class, $scfg, $volname, $storeid, $snapname) = @_;

    return $class->SUPER::path($scfg, $volname, $storeid) if !defined($snapname);

    my $s = ssy_find_snapshot($scfg, $storeid, $volname, $snapname)
        or die "$LOG_PREFIX: snapshot '$snapname' of '$volname' not found on SANsymphony\n";
    my ($vtype, undef, $vmid) = $class->parse_volname($volname);
    my $path = ssy_device_path($scfg, $s->{vdisk}{ScsiDeviceIdString});

    return wantarray ? ($path, $vmid, $vtype) : $path;
}

# Nothing to undo; a snapshot attached for a clone stays attached (see above).
sub deactivate_volume { return 1 }

# { <snapname> => { id => <SANsymphony snapshot id>, timestamp => <epoch> } }
sub volume_snapshot_info {
    my ($class, $scfg, $storeid, $volname) = @_;

    my $snapshots = ssy_volume_snapshots($scfg, $storeid, ssy_vd_id_from_volname($scfg, $storeid, $volname));
    my $info = {};
    while (my ($snap, $s) = each %$snapshots) {
        my ($ms) = ($s->{TimeStamp} // '') =~ m{/Date\((\d+)};
        $info->{$snap} = { id => $s->{Id}, timestamp => int(($ms // 0) / 1000) };
    }
    return $info;
}

sub volume_resize {
    my ($class, $scfg, $storeid, $volname, $size, $running) = @_;
    $DEBUG = ssy_debug_enabled($scfg);

    # Whole MiB, sent as an exact decimal: a rounded GB value reached the SAN
    # one byte short and the wait below never saw the requested size (SSV-27448).
    $size = ssy_round_up_mib($size);
    my $size_GiB = ssy_gib_string($size);

    # Local on purpose: the file-scoped $vd_id may still hold the vDisk of an
    # earlier alloc_image in this worker process.
    my $vd_id;

    if ($volname =~ /\d+\.\d+\.\d+\.scsi-3(\w+):\d+$/) {
        my $wwid = $1;
        $vd_id = ssy_get_vd_id_from_wwid($scfg, $wwid, $storeid);
    }
    elsif ($volname =~ /^\d+\.\d+\.\d+\.(nvme-uuid\.[^:]+):/)
    {
        my $nvmeuuid = $1;
        $vd_id = ssy_get_vd_id_from_nvmeuuid($scfg, $nvmeuuid, $storeid);
    }
    else {
        ssy_log('err', "resize of '%s' on '%s': volume name matches neither "
                     . "the SCSI nor the NVMe form", $volname, $storeid);
        die "$LOG_PREFIX: cannot resize '$volname': unrecognised volume name\n";
    }

    if (!$vd_id) {
        ssy_log('err', "resize of '%s' on '%s': no SANsymphony vDisk found for "
                     . "that volume", $volname, $storeid);
        die "$LOG_PREFIX: cannot resize '$volname': no matching SANsymphony vDisk\n";
    }

    print "volume_resize() -> Volname: $volname, VD id: $vd_id, Size: $size_GiB GB\n" if $DEBUG;
    ssy_log('info', "resize vDisk %s ('%s' on '%s') to %s GB",
            $vd_id, $volname, $storeid, $size_GiB);

    ssy_request('Set Virtual Disk Properties', $scfg, $storeid, 'PUT', "/1.0/virtualdisks/$vd_id", {
        Size => "$size_GiB GB"
    });

    ssy_log('info', "resize vDisk %s to %s GB completed", $vd_id, $size_GiB);

    # Make sure the vDisk carries its owner tag (vDisks created before the tag
    # existed). The list is read because this SAN has no GET virtualdisks/<id>.
    # Never fatal.
    if ($volname =~ /:([1-9]\d*)$/) {
        my $owner = $1;
        eval {
            my ($vd) = grep { lc($_->{Id}) eq lc($vd_id) } @{ ssy_get_vds($scfg, $storeid) };
            ssy_ensure_vd_tag($scfg, $storeid, $vd, $owner) if $vd;
        };
        if (my $err = $@) {
            $err =~ s/\s+\z//;
            ssy_log('warning', "resize of vDisk %s: could not check its owner tag (%s)", $vd_id, $err);
        }
    }

    # The PUT only grows the LUN on the SAN. PVE calls QEMU block_resize as
    # soon as we return, so the node's block device must already report the
    # new size or QEMU fails with "Cannot grow device files" (SSV-27448).
    my $path = $class->filesystem_path($scfg, $volname);
    my $present = eval { ssy_wait_for_local_resize($scfg, $path, $size) };
    my $reason = $@;
    $reason =~ s/\s+\z//;
    return if $present;
    if ($volname =~ /:(\d+)$/) { my $vmid = $1; $reason =~ s/<vmid>/$vmid/g; }

    if (!$reason) {
        # Expected for a stopped VM whose volume is not active on this node:
        # activate_volume refreshes it on the next start.
        die "$LOG_PREFIX: the SAN grew vDisk $vd_id to $size_GiB GB, but '$path' "
          . "is not present on this node\n" if $running;
        ssy_log('info', "resize: '%s' is not active on this node; it is "
                      . "refreshed when the volume is activated", $path);
        return;
    }

    # Dying is deliberate: QEMU block_resize would fail on an old-size device
    # anyway. This message says why.
    my $msg = "the SAN grew vDisk $vd_id to $size_GiB GB, but '$path' on this "
            . "node did not follow: $reason";
    die "$LOG_PREFIX: $msg\n" if $running;
    ssy_log('warning', "%s", $msg);
}

sub ssy_round_up_mib {
    my ($bytes) = @_;
    my $mib = 1024 * 1024;
    return int(($bytes + $mib - 1) / $mib) * $mib;
}

# A whole-MiB byte count as an exact GiB decimal ("2.30078125"): MiB/1024
# has at most 10 decimal places, so %.10f loses nothing.
sub ssy_gib_string {
    my ($bytes) = @_;
    my $s = sprintf('%.10f', $bytes / (1024 * 1024 * 1024));
    $s =~ s/0+\z//;
    $s =~ s/\.\z//;
    return $s;
}

sub ssy_is_nvme { return (($_[0]->{protocol} // '') eq 'nvme-tcp') ? 1 : 0 }

# The live sessions (iSCSI) or controllers (NVMe) of this storage's targets.
# NVMe storages have exactly one target.
sub ssy_storage_sessions {
    my ($scfg, $cache) = @_;
    my @targets = split(/\s*,\s*/, $scfg->{targets} // '');
    my $lookup = \&iscsi_session;
    if (ssy_is_nvme($scfg)) {
        @targets = @targets[0 .. 0] if @targets;
        $lookup = \&nvme_session;
    }
    return map { @{ $lookup->($cache, $_) // [] } } @targets;
}

# Make the kernel re-read the capacity of every LUN/namespace of this storage.
# Stops early at $DEADLINE. Never dies: the caller's size check decides.
sub ssy_rescan_storage_paths {
    my ($scfg, $cache) = @_;
    my @sessions = eval { ssy_storage_sessions($scfg, $cache) };
    if (my $err = $@) {
        $err =~ s/\s+\z//;
        ssy_log('warning', "rescan: could not list the sessions of targets %s: %s",
                $scfg->{targets} // '-', $err);
        return;
    }
    if (!ssy_is_nvme($scfg)) {
        iscsi_session_rescan(1, @sessions) if @sessions;
        return;
    }
    for my $s (@sessions) {
        last if ssy_past_deadline();
        eval {
            run_command([$NVME_CLI, 'ns-rescan', "/dev/$s->{session_id}"],
                        outfunc => sub {}, errfunc => sub {},
                        timeout => ssy_cmd_timeout());
        };
        if (my $err = $@) {
            $err =~ s/\s+\z//;
            ssy_log('warning', "NVMe rescan of %s failed: %s", $s->{session_id}, $err);
        }
    }
}

# Size in bytes of /sys/block/<bdev> (0 when unreadable).
sub ssy_device_bytes {
    my ($bdev) = @_;
    my $sectors = file_read_firstline("$SYSFS/block/$bdev/size");
    return defined($sectors) && $sectors =~ /^(\d+)$/ ? $1 * 512 : 0;
}

# The paths of dm map $bdev that are up ("running" SCSI device, "live" NVMe
# controller), as { name => bytes }. A path without a state file counts as up.
sub ssy_live_map_paths {
    my ($bdev) = @_;
    my %paths;
    dir_glob_foreach("$SYSFS/block/$bdev/slaves", '([^.].*)', sub {
        my ($slave) = @_;
        my $state = file_read_firstline("$SYSFS/block/$slave/device/state");
        return if defined($state) && $state !~ /^(?:running|live)\b/;
        $paths{$slave} = ssy_device_bytes($slave);
    });
    return \%paths;
}

# All path devices of dm map $bdev, up or not.
sub ssy_map_slaves {
    my ($bdev) = @_;
    my @slaves;
    dir_glob_foreach("$SYSFS/block/$bdev/slaves", '([^.].*)', sub { push @slaves, $_[0] });
    return sort @slaves;
}

sub ssy_fmt_paths {
    my ($paths) = @_;
    return join(', ', map { "$_=$paths->{$_}" } sort keys %$paths);
}

# Poll the device size until it reaches $size_bytes or $DEADLINE passes.
sub ssy_wait_for_device_size {
    my ($bdev, $size_bytes) = @_;
    while (1) {
        return 1 if ssy_device_bytes($bdev) >= $size_bytes;
        return 0 if !defined($DEADLINE) || ssy_past_deadline();
        usleep($POLL_USEC);
    }
}

# Reload dm map $bdev so it picks up its paths' new size. Dies with
# multipathd's own reply on a non-zero exit or a "fail" reply.
sub ssy_resize_multipath_map {
    my ($bdev) = @_;
    my $name = file_read_firstline("$SYSFS/block/$bdev/dm/name") // '';
    die "$bdev has no valid dm name\n" if $name !~ /^([\w.:-]+)$/;
    my $map = $1;
    my @reply;
    my $keep = sub { push @reply, $_[0] if defined($_[0]) && $_[0] =~ /\S/ };
    # `multipathd resize map X` as separate words: `multipathd -k "X"` goes
    # interactive, reads EOF and exits 0 without resizing.
    eval {
        run_command([$MULTIPATHD_CLI, 'resize', 'map', $map],
                    outfunc => $keep, errfunc => $keep,
                    timeout => ssy_cmd_timeout());
    };
    my $reply = join(' ', @reply);
    if (my $err = $@) {
        $err =~ s/\s+\z//;
        die "multipathd resize map $map failed: $err"
          . (length($reply) ? " ($reply)" : '') . "\n";
    }
    die "multipathd resize map $map failed: $reply\n" if $reply =~ /\bfail/i;
    return $map;
}

# The kernel block device ("dm-3", "sdb", "nvme1n1") behind $path, or undef
# when the volume is not present on this node.
sub ssy_local_block_device {
    my ($path) = @_;
    my $real = Cwd::realpath($path);
    return $real && $real =~ m!^/dev/([\w-]+)$! ? $1 : undef;
}

# volume_resize: rescan this storage's paths until the device (for a dm map,
# every live path) has the new size, then reload the map. Returns 1 when done,
# 0 when the volume is not on this node; dies otherwise.
sub ssy_wait_for_local_resize {
    my ($scfg, $path, $size_bytes) = @_;
    my $bdev = ssy_local_block_device($path) // return 0;
    my $is_map = $bdev =~ /^dm-\d+$/;
    local $DEADLINE = ssy_now() + $RESIZE_WAIT_SECS;
    my ($cache, $paths, $last_rescan) = ({}, {});

    while (1) {
        if (!defined($last_rescan) || ssy_now() - $last_rescan >= $RESCAN_INTERVAL) {
            ssy_rescan_storage_paths($scfg, $cache);
            $last_rescan = ssy_now();
        }
        return 1 if ssy_device_bytes($bdev) >= $size_bytes;
        if ($is_map) {
            $paths = ssy_live_map_paths($bdev);
            last if %$paths && !grep { $_ < $size_bytes } values %$paths;
        }
        if (ssy_past_deadline()) {
            die sprintf("%s is still %d bytes after %d s, expected %d\n", $bdev,
                        ssy_device_bytes($bdev), $RESIZE_WAIT_SECS, $size_bytes)
                if !$is_map;
            die "dm map $bdev has no live paths\n" if !%$paths;
            my %stale = map { $_ => $paths->{$_} }
                        grep { $paths->{$_} < $size_bytes } keys %$paths;
            die sprintf("paths of %s did not reach %d bytes within %d s: %s\n",
                        $bdev, $size_bytes, $RESIZE_WAIT_SECS, ssy_fmt_paths(\%stale));
        }
        usleep($POLL_USEC);
    }

    # multipathd refuses the resize while a path that is down (and so cannot
    # be rescanned) still reports the old size: say which, and what to do.
    my $map = eval { ssy_resize_multipath_map($bdev) };
    if (my $err = $@) {
        $err =~ s/\s+\z//;
        my @down = grep { !exists($paths->{$_}) } ssy_map_slaves($bdev);
        # Not "run the resize again": PVE would see the new size (the volume's
        # activation refreshes the map) and skip both block_resize and the
        # config update. A fresh start/migration plus a disk rescan does both.
        $err .= sprintf("; path(s) %s of %s are down and still report the old size "
                      . "- bring them back up, stop and start (or migrate) the VM, "
                      . "then run 'qm disk rescan --vmid %s'",
                        join(', ', @down), $bdev, '<vmid>') if @down;
        die "$err\n";
    }
    if (!ssy_wait_for_device_size($bdev, $size_bytes)) {
        die sprintf("dm map %s (%s) is still %d bytes after multipathd resize, "
                  . "expected %d\n", $map, $bdev, ssy_device_bytes($bdev), $size_bytes);
    }
    ssy_log('info', "resize: %s (%s, map %s) now reports %d bytes",
            $path, $bdev, $map, $size_bytes);
    return 1;
}

# activate_volume: after a resize on another node, this node's paths and dm map
# still have the old size. Forced rescan, once per activation call chain
# ($cache); for a dm map whose live paths agree on a bigger size, reload the
# map. Bounded by $ACTIVATE_WAIT_SECS. No REST call.
sub ssy_refresh_stale_device {
    my ($scfg, $path, $storeid, $cache) = @_;
    my $bdev = ssy_local_block_device($path) // return;
    local $DEADLINE = ssy_now() + $ACTIVATE_WAIT_SECS;
    $cache //= {};
    my $key = 'ssy_paths_rescanned:' . ($storeid // '');
    my $last_rescan;
    if (!$cache->{$key}) {
        ssy_rescan_storage_paths($scfg, $cache);
        $cache->{$key} = 1;
        $last_rescan = ssy_now();
    }
    return if $bdev !~ /^dm-\d+$/;

    while (1) {
        my $paths = ssy_live_map_paths($bdev);
        my $have = ssy_device_bytes($bdev);
        my @sizes = sort { $a <=> $b } values %$paths;
        return if !@sizes || $sizes[-1] <= $have;   # nothing newer than the map
        if ($sizes[0] == $sizes[-1]) {
            ssy_log('info', "activate: dm map %s is %d bytes but its paths are %d; "
                          . "resizing the map", $bdev, $have, $sizes[0]);
            my $map = ssy_resize_multipath_map($bdev);
            die sprintf("dm map %s (%s) is still %d bytes after multipathd resize, "
                      . "expected %d\n", $map, $bdev, ssy_device_bytes($bdev), $sizes[0])
                if !ssy_wait_for_device_size($bdev, $sizes[0]);
            return;
        }
        # Paths disagree: some are mid-update. Rescan again (spaced out) and
        # re-check until the budget is spent.
        die sprintf("paths of %s disagree on the size after %d s (%s); map left "
                  . "at %d bytes\n", $bdev, $ACTIVATE_WAIT_SECS,
                    ssy_fmt_paths($paths), $have) if ssy_past_deadline();
        if (!defined($last_rescan) || ssy_now() - $last_rescan >= $RESCAN_INTERVAL) {
            ssy_rescan_storage_paths($scfg, $cache);
            $last_rescan = ssy_now();
        }
        usleep($POLL_USEC);
    }
}

sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname, $running) = @_;

    my $features = {
    copy => { current => 1, snap => 1 },
    snapshot => { current => 1, snap => 1 },
    };

    my ($vtype, $name, $vmid, $basename, $basevmid, $isBase) =
	$class->parse_volname($volname);

    my $key = undef;
    if ($snapname){
	$key = 'snap';
    } else {
	$key = $isBase ? 'base' : 'current';
    }
    return 1 if $features->{$feature}->{$key};

    return undef;
}

1;