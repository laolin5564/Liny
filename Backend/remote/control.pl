#!/usr/bin/perl
# Liny's on-demand SSH controller. No model or credential access here.
use strict;
use warnings;
use Fcntl qw(:flock :mode);
use Digest::SHA;
use File::Path qw(make_path remove_tree);
use FindBin qw($RealBin);
use JSON::PP qw(decode_json);
use Time::HiRes qw(sleep);
umask 0077;
$ENV{PATH}='/usr/bin:/bin:/usr/sbin:/sbin';
$ENV{LANG}='en_US.UTF-8';
my ($op,$jid,@args)=@ARGV;
sub valid { return defined($_[0]) && $_[0] =~ /\A[0-9a-f]{32}\z/ }
die "invalid_task\n" if !valid($jid);
my $root="$ENV{HOME}/.local/share/minicode/v1";
my $jobs="$root/jobs";
my $job="$jobs/$jid";
my $uploads="$root/uploads";
my $done="$root/finished/$jid";
my $domain='gui/'.$<;
my $label="cn.laolin.minicode.v1.$jid";
my $service="$domain/$label";
make_path($jobs, $uploads, "$root/finished", "$root/sessions", "$root/locks");
# One independent lock per job. It survives a rename or removal of the payload.
open my $lock, '>>', "$root/locks/$jid" or die "job_lock\n";
flock($lock,LOCK_EX) or die "job_lock\n";
sub read_one {
    open my $fh, '<', $_[0] or return '';
    my $line=<$fh> // '';
    chomp $line;
    return $line;
}
sub write_file {
    my ($name,$content)=@_;
    open my $fh,'>',"$name.$$" or die "write_failed\n";
    print {$fh} $content or die "write_failed\n";
    close $fh or die "write_failed\n";
    rename "$name.$$", $name or die "write_failed\n";
}
sub remove {
    for my $d (@_) {
        next if !-e $d;
        remove_tree($d,{error=>\my $err});
        die "remove_failed\n" if @$err;
    }
}
# Hash a portable tree including raw names, executable flags and link values.
# Recurse in sorted byte order without following project links.
sub add_tree {
    my ($sha,$root,$rel)=@_;
    opendir my $dir,"$root/$rel" or die "tree_read\n";
    my @files=sort grep { $_ ne '.' && $_ ne '..' } readdir($dir);
    closedir $dir;
    for my $file (@files) {
        my $name=length($rel) ? "$rel/$file" : $file;
        my $path="$root/$name";
        my $mode=(lstat($path))[2];
        die "tree_read\n" if !defined $mode;
        if (S_ISDIR($mode)) {
            $sha->add("d$name\0");
            add_tree($sha,$root,$name);
        } elsif (S_ISREG($mode)) {
            open my $fh,'<',$path or die "tree_read\n";
            binmode $fh;
            my $hash=Digest::SHA->new(256)->addfile($fh)->digest;
            $sha->add(($mode & 0100 ? 'x':'f'),$name,"\0",$hash);
        } elsif (S_ISLNK($mode)) {
            my $target=readlink $path;
            die "tree_read\n" if !defined $target;
            $sha->add("l$name\0$target\0");
        } else {
            die "tree_special\n";
        }
    }
}
sub digest {
    my ($dir)=@_;
    die "tree_read\n" if !-d $dir || -l $dir;
    my $sha=Digest::SHA->new(256);
    add_tree($sha,$dir,'');
    return $sha->hexdigest;
}
sub service_info {
    local *STDERR;
    open STDERR,'>', '/dev/null';
    open my $fh,'-|','/bin/launchctl','print',$_[0] or return '';
    local $/;
    my $out=<$fh> // '';
    return close($fh) ? $out : '';
}
sub quiet {
    my $pid=fork;
    die "fork_failed\n" if !defined $pid;
    if (!$pid) {
        open STDIN, '<', '/dev/null';
        open STDOUT,'>', '/dev/null';
        open STDERR,'>', '/dev/null';
        exec @_ or exit 127;
    }
    waitpid($pid,0);
    return $? == 0;
}
sub unload {
    return 1 if !service_info($service);
    return 1 if quiet('/bin/launchctl','bootout',$service);
    return !service_info($service);
}
sub terminal {
    my ($state)=@_;
    write_file("$job/ctl.state","$state\n");
    # Only the first terminal transition (worker / cancellation) may win.
    link "$job/ctl.state", "$job/status" or -e "$job/status" or die "status_failed\n";
    return read_one("$job/status");
}
sub state {
    return read_one($done) if -f $done;
    return 'missing' if !-d $job;
    if (-f "$job/status") {
        unload();
        return read_one("$job/status");
    }
    return 'prepared' if !-e "$job/dispatched";
    my $info=service_info($service);
    if ($info) {
        return 'starting' if !-d "$job/started" && $info !~ /^\s*(state = exited|runs = [1-9][0-9]*)$/m;
        return (-d "$job/started" ? 'running' : 'starting')
            unless $info =~ /^\s*state = (exited|not running)$/m;
    }
    # SSH may have disconnected between the durable claim and bootstrap.
    # Only an unacknowledged job with no worker ever started is launchable.
    return 'prepared' if !$info && !-d "$job/started" && !-e "$job/bootstrapped" && !-e "$job/status";
    my $final=terminal('interrupted');
    unload();
    return $final;
}
sub launch {
    return state() if -d "$job/started" || -e "$job/bootstrapped" || -e "$job/status";
    return state() if -e "$job/dispatched" && service_info($service);
    return terminal('no_gui') if !quiet('/bin/launchctl','print',$domain);
    my $dir=$job;
    my $worker="$RealBin/worker.pl";
    for ($dir,$worker) { s/\&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; }
    write_file("$job/agent.plist", <<PLIST);
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>
<string>/usr/bin/caffeinate</string><string>-i</string>
<string>/usr/bin/perl</string><string>$worker</string><string>$dir</string>
</array>
<key>WorkingDirectory</key><string>$dir</string>
<key>RunAtLoad</key><true/>
<key>ProcessType</key><string>Background</string>
</dict></plist>
PLIST
    # Both the launchd label and the worker's atomic started directory
    # belong to this job ID, including during an interrupted bootstrap.
    write_file("$job/dispatched","1\n");
    if (!quiet('/bin/launchctl','bootstrap',$domain,"$job/agent.plist")) {
        return state() if -d "$job/started" || -e "$job/status" || service_info($service);
        return terminal('bootstrap_error');
    }
    write_file("$job/bootstrapped","1\n");
    return 'starting';
}
sub clean_uploads {
    opendir(my $dir,$uploads) or die "upload_path\n";
    my @targets=map { "$uploads/$_" } grep { /\A\Q$jid\E-[a-f0-9]{32}\z/ } readdir($dir);
    closedir $dir;
    remove(@targets);
}
sub remember_session {
    # Stop can arrive after CLI init but before the next local poll. Record
    # only our own UUID after observing an exact init frame for this job.
    return unless -f "$job/stream";
    my $cfg=eval { decode_json(read_one("$job/options")) };
    return if !$cfg || !valid($cfg->{sid});
    my $session="$root/sessions/$cfg->{sid}";
    return if !-d $session || -f "$session/native";
    my $init=eval { decode_json(read_one("$job/stream")) };
    return if !$init || ($init->{type} // '') ne 'system' || ($init->{subtype} // '') ne 'init';
    my $sid=$init->{session_id} // '';
    $sid =~ s/-//g;
    write_file("$session/native","$sid\n") if $sid eq $cfg->{sid};
}
sub clean_session {
    # An interrupted worker may have left its workspace in the stable path.
    # Never remove the next turn's workspace, even if cleanup is delayed.
    my $cfg=eval { decode_json(read_one("$job/options")) };
    return if !$cfg || !valid($cfg->{sid});
    my $session="$root/sessions/$cfg->{sid}";
    return if !-d $session;
    open my $guard,'>>',"$session/lock" or return;
    return unless flock($guard,LOCK_EX|LOCK_NB);
    return if read_one("$session/current") ne $jid;
    remove("$session/workspace");
    unlink "$session/current";
}
sub answer {
    my $state=shift;
    print "$state\n";
    exit 0;
}
# sshd creates the socket after mcp_prepare, before the workspace is published.
# Never recurse into a shared directory or remove anything except our own socket.
sub mcp_directory {
    my ($create)=@_;
    my $dir="/tmp/liny-$jid";
    if (!lstat($dir)) {
        return if !$create && $!{ENOENT};
        mkdir($dir,0700) or die "mcp_path\n";
    }
    my @d=lstat($dir);
    die "mcp_path\n" unless @d && S_ISDIR($d[2]) && $d[4]==$< && ($d[2]&0777)==0700;
    my $socket="$dir/mcp.sock";
    my @s=lstat($socket);
    if (@s) {
        die "mcp_path\n" unless S_ISSOCK($s[2]) && $s[4]==$<;
        unlink($socket) or $!{ENOENT} or die "mcp_path\n" unless $create;
    } elsif (!$!{ENOENT}) {
        die "mcp_path\n";
    }
    rmdir($dir) or $!{ENOENT} or die "mcp_path\n" unless $create;
}
if ($op eq 'mcp_prepare') {
    mcp_directory(1);
    answer('ready');
}
if ($op eq 'mcp_cleanup') {
    mcp_directory(0);
    answer('removed');
}
if ($op eq 'doctor' || $op eq 'quota') {
    die "reused_test_id\n" if -e $job || -e $done;
    mkdir $job or die "cannot_create_job\n";
    write_file("$job/options",$op eq 'doctor' ? '{"mode":"health"}' : '{"mode":"quota"}');
    my $v=launch();
    my $end=time()+25;
    while ($v =~ /^(starting|running)$/ && time() < $end) {
        sleep(0.16);
        $v=state();
    }
    $v=terminal("health_timeout") if $v =~ /^(starting|running)$/;
    my $ver=read_one("$job/version");
    $ver='' if $ver !~ /\A[.0-9a-zA-Z_-]{1,80}\z/;
    # Keep the original status line. New clients also read an optional
    # single JSON line containing the worker's filtered subscription/menu.
    my $metadata=$v eq 'ok' ? read_one("$job/metadata") : '';
    remove($job) if unload();
    unlink "$root/locks/$jid";
    answer("$v $ver".(length($metadata) ? "\n$metadata" : ''));
}
if ($op eq 'prepare' || $op eq 'start') {
    my ($sid,$attempt,$key)=@args;
    die "invalid_upload\n" if !valid($attempt) || !valid($sid) || !valid($key);
    my $tmp="$uploads/$jid-$attempt";
    if (-f $done || -d $job) {
        # Drain an in-flight payload for a racing retry to let ssh exit cleanly.
        if ($op eq 'start') { while(read(STDIN,my $buf,65536)) {} }
        remove($tmp);
        my $s=state();
        answer($s eq 'prepared' ? launch() : $s);
    }
    if ($op eq 'prepare') {
        my $session="$root/sessions/$sid";
        my $cache="$root/bases/$key";
        make_path($session,$cache);
        mkdir $tmp or die "cannot_create_upload\n";
        # Use only a prior clean input for this project. The model cannot
        # change the basis through its copy-on-write working directory.
        open my $sf,'>>',"$cache/lock" or die "session_lock\n";
        if (flock($sf,LOCK_SH) && -d "$cache/tree" && !-l "$cache/tree") {
            if (!quiet('/bin/cp','-cRp',"$cache/tree","$tmp/base")) {
                remove("$tmp/base");
            }
        }
        mkdir "$tmp/base" or -d "$tmp/base" or die "cannot_create_upload\n";
        answer('upload');
    }
    die "upload_missing\n" unless -d "$tmp/base";
    my $opts=<STDIN> // '';
    my $msg=<STDIN> // '';
    my $cfg=eval { decode_json($opts) };
    die "invalid_input\n" if !$cfg || $cfg->{sid} ne $sid || $msg !~ /\n\z/;
    die "invalid_input\n" if !defined($args[3]) || $args[3] !~ /\A[a-f0-9]{64}\z/;
    if (digest("$tmp/base") ne $args[3]) {
        remove("$tmp/base");
        mkdir "$tmp/base" or die "cannot_create_upload\n";
        answer('fresh_copy');
    }
    write_file("$tmp/key","$key\n");
    write_file("$tmp/options",$opts);
    write_file("$tmp/message",$msg);
    rename $tmp,$job or die "cannot_publish_upload\n";
    answer(launch());
}
if ($op eq 'abort_upload') {
    die "invalid_upload\n" if !valid($args[0]);
    remove("$uploads/$jid-$args[0]");
    answer('removed');
}
if ($op eq 'steer') {
    my ($mid)=@args;
    die "invalid_input\n" unless valid($mid);
    my $line=<STDIN> // '';
    my $cfg=eval { decode_json(read_one("$job/options")) };
    answer('inactive') unless ref($cfg) eq 'HASH' && $cfg->{steer} && !-e $done;
    my $frame=eval { decode_json($line) };
    die "invalid_input\n" unless ref($frame) eq 'HASH' && ($frame->{type}//'') eq 'user'
        && ref($frame->{message}) eq 'HASH' && ($frame->{message}{role}//'') eq 'user'
        && ref($frame->{message}{content}) eq 'ARRAY' && @{$frame->{message}{content}}
        && $line =~ /\n\z/ && ($frame->{uuid}//'') =~ /\A[0-9a-f-]+\z/;
    (my $id=$frame->{uuid}) =~ s/-//g;
    die "invalid_input\n" unless $id eq $mid;
    # A disconnect before publishing the order is retryable. Afterwards even a
    # retry racing the last result must see the original receipt, never append twice.
    open my $guard,'>>',"$job/steer.lock" or die "job_lock\n";
    flock($guard,LOCK_EX) or die "job_lock\n";
    my $order=read_one("$job/steer.order");
    if (grep { $_ eq $mid } split / /,$order) {
        # The inbox, not the SSH client process, owns the original receipt.
        # Compare parsed frames so different JSON key order survives reconnect.
        my $old=eval { decode_json(read_one("$job/steer.$mid")) };
        my $json=JSON::PP->new->canonical->utf8;
        answer('conflict') unless ref($old) eq 'HASH'
            && $json->encode($old) eq $json->encode($frame);
        answer('accepted');
    }
    answer('inactive') if -e "$job/status" || -e "$job/steer.closed";
    write_file("$job/steer.$mid",$line);
    write_file("$job/steer.order",($order ? "$order " : '')."$mid\n");
    answer('accepted');
}
if ($op eq 'cancel') {
    # Also honour a stop that races the upload, before launchd is involved.
    if (!-e $job) {
        write_file($done,"cancelled\n") if !-e $done;
        answer(read_one($done));
    }
    my $s=terminal('cancelled');
    die "unload_failed\n" if !unload();
    remember_session();
    answer($s);
}
if ($op eq 'cleanup') {
    my $s=state();
    answer('busy') if $s =~ /^(starting|running|prepared)$/;
    die "unload_failed\n" if !unload();
    if (-d $job) {
        write_file($done,"$s\n");
        remember_session();
        clean_session();
        remove($job);
    }
    clean_uploads();
    mcp_directory(0);
    answer('removed');
}
if ($op eq 'status') { answer(state()); }
# The worker owns the session lock for the lifetime of this workspace.
# A crashed worker can leave both "started" and "current" behind.
sub live_workspace {
    my ($sid)=@_;
    return unless valid($sid) && -d "$job/started" && !-e "$job/status" && !-e $done;
    my $cfg=eval { decode_json(read_one("$job/options")) };
    return unless ref($cfg) eq 'HASH' && ($cfg->{mode}//'') eq 'agent'
        && JSON::PP::is_bool($cfg->{mcp}) && $cfg->{mcp} && ($cfg->{sid}//'') eq $sid;
    my $session="$root/sessions/$sid";
    return if -l $session || -l "$session/workspace" || !-d "$session/workspace";
    open my $guard,'<',"$session/lock" or return;
    return if flock($guard,LOCK_SH|LOCK_NB) || !$!{EWOULDBLOCK};
    return unless read_one("$session/current") eq $jid;
    return "$session/workspace";
}
if ($op eq 'live_check') {
    # A long read must not block polling or cancellation. Recheck ownership
    # after hashing in case the CLI exited or another turn took the session.
    close $lock;
    my $workspace=live_workspace($args[0]) or answer('inactive');
    my $hash=digest($workspace);
    answer('inactive') unless live_workspace($args[0]);
    answer($hash);
}
if ($op eq 'check') {
    answer('missing') unless -d $job;
    my $s=state();
    answer($s) if $s ne 'ok';
    answer("ok ".digest("$job/result"));
}
if ($op eq 'poll') {
    my $offset=$args[0];
    die "invalid_offset\n" if !defined $offset || $offset !~ /\A[0-9]+\z/;
    my $s=state();
    $s=launch() if $s eq 'prepared';
    my $chunk='';
    if (-f "$job/stream") {
        open my $fh,'<',"$job/stream" or die "stream_read\n";
        binmode $fh;
        die "invalid_offset\n" if $offset > (-s $fh);
        seek($fh,$offset,0) or die "stream_seek\n";
        while (my $line=<$fh>) {
            last if $line !~ /\n\z/;
            $chunk.=$line;
            if (length($chunk) >= 2*1024*1024) {
                $s='running' if !eof($fh);
                last;
            }
        }
    }
    my $end=$offset+length($chunk);
    print "$s $end\n", $chunk;
    exit 0;
}
die "unknown_operation\n";
