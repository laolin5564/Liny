#!/usr/bin/perl
# Runs as the macOS desktop user, independent of the client connection.
use strict;
use warnings;
use Fcntl qw(:flock :mode F_GETFL F_SETFL O_NONBLOCK);
use File::Path qw(remove_tree);
use FindBin qw($RealBin $RealScript);
use IO::Select;
use IO::Socket::UNIX;
use IPC::Open3;
use Symbol qw(gensym);
use JSON::PP qw(decode_json encode_json);
use Socket qw(SOCK_STREAM SHUT_WR);
use version;
umask 0077;
# No API credentials or alternate service from the GUI environment are needed
# to launch an official, signed-in Claude Code. Preserve the user's keychain.
delete @ENV{grep { /^(?:ANTHROPIC_|CLAUDE_CODE_|CLAUDE_API_KEY$|CLAUDE_CONFIG_DIR$)/i } keys %ENV};
my @dirs=("$ENV{HOME}/.local/bin",'/opt/homebrew/bin','/usr/local/bin',
          "$ENV{HOME}/.npm-global/bin","$ENV{HOME}/.volta/bin",
          '/usr/bin','/bin','/usr/sbin','/sbin',
          grep { m{^/} } split(/:/,$ENV{PATH}//''));
$ENV{PATH}=join(':',@dirs);
$ENV{LANG}='en_US.UTF-8';
my $root="$ENV{HOME}/.local/share/minicode/v1";
# Desktop installs its CLI separately from the GUI executable. Some releases
# nest the CLI under an additional build hash, others use the version directly.
# Inspect executable paths only. No application login or account files are read.
sub desktop_cli {
    my $base="$ENV{HOME}/Library/Application Support/Claude/claude-code";
    opendir my $versions,$base or return;
    my @versions=grep { /\A\d{1,6}\.\d{1,6}\.\d{1,6}\z/ } readdir($versions);
    closedir $versions;
    for my $version (sort {version->parse("v$b") <=> version->parse("v$a")} @versions) {
        my $dir="$base/$version";
        opendir my $builds,$dir or next;
        my @builds=sort grep { /\A[0-9a-fA-F]{8,128}\z/ } readdir($builds);
        closedir $builds;
        for my $path ($dir, map {"$dir/$_"} @builds) {
            my $entry="$path/claude.app/Contents/MacOS/claude";
            return $entry if -f $entry && -x _;
        }
    }
    return;
}
sub find_cli {
    my $standard="$ENV{HOME}/.local/bin/claude";
    return $standard if -f $standard && -x _;
    my $desktop=desktop_cli();
    return $desktop if defined $desktop;
    my ($binary)=grep { -f $_ && -x _ } (
        (map {"$_/claude"} @dirs),
        (map {"$_/Claude.app/Contents/Resources/claude"}
            ("$ENV{HOME}/Applications",'/Applications')),
    );
    return $binary;
}
my $python="$root/python/bin";
if (-x "$python/python3") {
    $ENV{PATH}="$python:$ENV{PATH}";
    $ENV{PYTHONDONTWRITEBYTECODE}='1';
}
sub desktop_enabled {
    my ($cfg)=@_;
    return ref($cfg) eq 'HASH' && ($cfg->{mode}//'') eq 'agent'
        && JSON::PP::is_bool($cfg->{mcp}) && $cfg->{mcp};
}
sub desktop_socket {
    my ($id)=@_;
    my $dir="/tmp/liny-$id";
    my @d=lstat($dir);
    return unless @d && S_ISDIR($d[2]) && $d[4]==$< && ($d[2]&0777)==0700;
    my $socket="$dir/mcp.sock";
    my @s=lstat($socket);
    return unless @s && S_ISSOCK($s[2]) && $s[4]==$<;
    return $socket;
}

# A Claude process can outlive both the Mac app and its SSH forward. Keep its
# stdio endpoint open across replacement of the per-job socket. MCP stdio is
# newline-delimited JSON-RPC. Never leak an incomplete reply to the next peer.
sub nonblocking {
    my ($fh)=@_;
    binmode $fh;
    my $flags=fcntl($fh,F_GETFL,0);
    return defined $flags && fcntl($fh,F_SETFL,$flags|O_NONBLOCK);
}

sub desktop_peer {
    my ($id)=@_;
    my $path=desktop_socket($id) or return;
    my $peer=IO::Socket::UNIX->new(Type=>SOCK_STREAM,Peer=>$path) or return;
    return nonblocking($peer) ? $peer : undef;
}

sub desktop_bridge {
    my ($id)=@_;
    return 2 unless defined($id) && $id =~ /\A[0-9a-f]{32}\z/;
    my $dir="$root/jobs/$id";
    return 2 unless -d "$dir/started" && !-e "$dir/status";
    open my $options,'<',"$dir/options" or return 2;
    my $settings=eval { decode_json(scalar <$options>) };
    close $options;
    return 2 unless desktop_enabled($settings);
    local $SIG{PIPE}='IGNORE';
    return 2 unless nonblocking(\*STDIN) && nonblocking(\*STDOUT);
    my $parent=getppid();
    my ($input,$request,$partial,$response)=('','','','');
    my ($stdin_closed,$half_closed,$sent)=(0,0,0);
    my ($peer,@pending);

    # The hub services this stream serially, one response per request with
    # an id. Keep only ids after sending, never a replay queue of commands.
    my $disconnect=sub {
        close $peer;
        undef $peer;
        $partial='';
        $request='' if $sent;
        $sent=0;
        for my $rid (@pending) {
            use utf8;
            $response.=encode_json({
                jsonrpc=>'2.0',id=>$rid,error=>{code=>-32000,
                    message=>'桌面连接中断，操作结果未知。请先核对结果，命令未自动重发。'}
            })."\n";
        }
        @pending=();
    };
    FORWARD: while (1) {
        return 0 if getppid()!=$parent || $parent==1 || -e "$dir/status" || !-d "$dir/started";
        if (!length($request)) {
            my $end=index($input,"\n");
            if ($end>=0) {
                $request=substr($input,0,$end+1,'');
                $sent=0;
            }
        }
        if (!$peer && $stdin_closed && !length($request)) {
            return 0 unless length($response);
        } elsif (!$peer) {
            $peer=desktop_peer($id);
        }
        if ($peer && $stdin_closed && !$half_closed && !length($request)) {
            shutdown($peer,SHUT_WR);
            $half_closed=1;
        }
        my $read=IO::Select->new();
        my $write=IO::Select->new();
        $read->add(\*STDIN) unless $stdin_closed || length($request);
        $read->add($peer) if $peer && length($response)<262144;
        $write->add($peer) if $peer && length($request);
        $write->add(\*STDOUT) if length($response);
        my ($ready,$writable)=IO::Select->select($read,$write,undef,$peer ? 1 : 0.12);
        next unless $ready;
        for my $fh (@$ready) {
            my $from_peer=fileno($fh)!=fileno(STDIN);
            my $n=sysread($fh,my $bytes,65536);
            next if !defined($n) && ($!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR});
            if ($from_peer) {
                if (!$n) { $disconnect->(); next FORWARD; }
                # Backpressure applies to the complete replies. Do not parse
                # base64 images, or block the reverse direction on long frames.
                my $at=length($partial);
                $partial.=$bytes;
                while ((my $end=index($partial,"\n",$at))>=0) {
                    $response.=substr($partial,0,$end+1,'');
                    shift @pending if @pending;
                    $at=0;
                }
            } else {
                return 2 unless defined $n;
                $input.=$bytes;
                $stdin_closed=1 if !$n;
            }
        }
        for my $fh (@$writable) {
            my $to_peer=fileno($fh)!=fileno(STDOUT);
            my $buffer=$to_peer ? \$request : \$response;
            my $n=syswrite($fh,$$buffer);
            next if !defined($n) && ($!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR});
            if (!$n) {
                return 2 unless $to_peer;
                $disconnect->();
                next FORWARD;
            }
            if ($to_peer && !$sent) {
                my $row=eval { decode_json($request) };
                push @pending,$row->{id} if ref($row) eq 'HASH' && exists $row->{id};
                $sent=1;
            }
            substr($$buffer,0,$n,'');
        }
    }
}
if (($ARGV[0]//'') eq '--mcp') {
    exit 2 unless @ARGV==2;
    exit desktop_bridge($ARGV[1]);
}

my $cli=find_cli();
my $job=$ARGV[0];
exit 2 unless $job =~ /\A\Q$root\E\/jobs\/[0-9a-f]{32}\z/;
exit 2 if -e "$job/status" || !mkdir "$job/started";
sub finish {
    my ($state)=@_;
    open my $out,'>',"$job/worker.state" or exit 2;
    print {$out} "$state\n";
    close $out or exit 2;
    link "$job/worker.state","$job/status" or exit 2;
    exit($state eq 'ok' ? 0 : 1);
}
sub capture {
    open my $fh,'-|',@_ or return '';
    local $/;
    my $buf=<$fh> // '';
    return close($fh) ? $buf : '';
}
# Keep account information, workspace paths, command names, and any other
# initialization fields entirely within this process. Build versioned titles
# from the resolved IDs, including for the otherwise unversioned "default".
sub model_rows {
    my ($items)=@_;
    return [] unless ref($items) eq 'ARRAY';
    my @models;
    for my $item (@$items) {
        next unless ref($item) eq 'HASH';
        my $alias=$item->{value} // '';
        next unless $alias =~ /\A[a-zA-Z0-9][a-zA-Z0-9._+-]*(?:\[1m\])?\z/;
        # Older clients sometimes provide the full ID directly in value.
        my $id=$item->{resolvedModel} // $alias;
        next unless $id =~ /\Aclaude-([a-z][a-z0-9]*)-(\d{1,3})(?:-(\d{1,3}))?(?:-[0-9]{8})?(\[1m\])?\z/;
        my $title=ucfirst($1)." $2".(defined($3) ? ".$3" : '').($4 ? ' (1M)' : '');
        my $levels=$item->{supportedEffortLevels};
        my %seen;
        my @efforts;
        if (ref($levels) eq 'ARRAY' && ($item->{supportsEffort} // 1)) {
            @efforts=grep { defined && /\A(low|medium|high|xhigh|max)\z/ && !$seen{$_}++ } @$levels;
        }
        push @models,{id=>$id,alias=>$alias,title=>$title,efforts=>\@efforts};
    }
    return \@models;
}
sub usage_rows {
    my ($data)=@_;
    my $limits=$data->{rate_limits};
    return [] unless ref($limits) eq 'HASH';
    my @rows;
    # Only percentages, window keys and reset timestamps cross the SSH boundary.
    # The account, session totals, transcript summaries and billing data stay here.
    my $add=sub {
        my ($key,$entry)=@_;
        return unless ref($entry) eq 'HASH';
        my $used=$entry->{utilization_precise} // $entry->{utilization};
        my $reset=$entry->{resets_at};
        my %row=(window=>$key);
        if (defined $used && $used =~ /\A\d+(?:\.\d+)?\z/ && $used<=100) {
            $row{used}=0+$used;
        }
        if (defined $reset && $reset =~ /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)\z/) {
            $row{reset}=$reset;
        }
        push @rows,\%row if exists($row{used}) || exists($row{reset});
    };
    for my $window (qw(five_hour seven_day seven_day_opus seven_day_sonnet seven_day_oauth_apps)) {
        $add->($window,$limits->{$window});
    }
    if (ref($limits->{model_scoped}) eq 'ARRAY') {
        for my $model (@{$limits->{model_scoped}}) {
            next unless ref($model) eq 'HASH';
            my $name=$model->{display_name} // '';
            $add->("model:$name",$model) if $name =~ /\A[a-zA-Z0-9 \/_().+-]{1,60}\z/;
        }
    }
    return \@rows;
}
sub model_menu {
    my ($usage)=@_;
    # No user message, session, or tool invocation. CLI builds predating
    # this control protocol can reject flags or wait indefinitely for input.
    my ($pid,$models);
    local $SIG{PIPE}='IGNORE';
    local $SIG{ALRM}=sub { die "menu_timeout\n" };
    eval {
        alarm($usage ? 18 : 6);
        $pid=open3(my $in,my $out,'>&STDERR',$cli,'-p','--verbose',
            '--input-format','stream-json','--output-format','stream-json',
            '--no-session-persistence','--strict-mcp-config','--disable-slash-commands',
            '--setting-sources','user','--tools','');
        $in->autoflush(1);
        my $key='minicode-menu';
        print {$in} encode_json({type=>'control_request',request_id=>$key,
            request=>{subtype=>'initialize',hooks=>{}}})."\n" or die "menu_closed\n";
        while (my $line=<$out>) {
            my $msg=decode_json($line);
            next unless ($msg->{type}//'') eq 'control_response';
            my $reply=$msg->{response};
            next unless ($reply->{request_id}//'') eq $key;
            last unless ($reply->{subtype}//'') eq 'success';
            if ($usage && $key eq 'minicode-menu') {
                $key='liny-quota';
                print {$in} encode_json({type=>'control_request',request_id=>$key,
                    request=>{subtype=>'get_usage',skip_behaviors=>JSON::PP::true}})."\n" or die "usage_closed\n";
                next;
            }
            $models=$usage ? usage_rows($reply->{response}) : model_rows($reply->{response}{models});
            last;
        }
        close $in;
        while (<$out>) {}  # drain shutdown messages, never record them
        close $out;
        waitpid($pid,0);
        undef $pid;
    };
    alarm 0;
    if ($pid) {
        kill 'KILL',$pid;
        waitpid($pid,0);
    }
    return $models // [];
}
open my $opts,'<',"$job/options" or finish('missing_input');
my $cfg=eval { decode_json(scalar <$opts>) };
finish('invalid_input') if !$cfg;
my $mode=$cfg->{mode} // '';
finish('missing_cli') unless defined $cli;
if ($mode eq 'health' || $mode eq 'quota') {
    open STDERR,'>','/dev/null' or finish('write_failed');
}
if ($mode eq 'health') {
    my $v=capture($cli,'--version');
    if ($v =~ /\A([a-zA-Z0-9_.-]{1,80})\s/) {
        open my $out,'>',"$job/version" or finish('write_failed');
        print {$out} "$1\n";
        close $out;
    }
}
# No credential material leaves this process. OAuth remains in the GUI user's keychain.
my $plan;
{
    # The official status command exits 1 when signed out. A failed or
    # unsupported command must not be misreported as a signed-out account.
    open my $fh,'-|',$cli,'auth','status' or finish('auth_unavailable');
    my $raw=do { local $/; <$fh> // '' };
    my $success=close $fh;
    my $auth=eval { decode_json($raw) };
    finish('auth_unavailable') unless ref($auth) eq 'HASH' && JSON::PP::is_bool($auth->{loggedIn});
    finish('no_login') unless $auth->{loggedIn};
    finish('auth_unavailable') unless $success;
    finish('key_auth') if ($auth->{authMethod} // '') =~ /\Aapi_key(?:_helper)?\z/;
    finish('wrong_auth') if ($auth->{authMethod} // '') ne 'claude.ai';
    finish('wrong_provider') if ($auth->{apiProvider} // '') ne 'firstParty';
    my %plans=(max=>'Max',pro=>'Pro',team=>'Team',enterprise=>'Enterprise');
    $plan=$plans{lc($auth->{subscriptionType} // '')};
    finish('wrong_plan') unless $plan;
}
if ($mode eq 'quota') {
    my $rows=model_menu(1);
    open my $out,'>',"$job/metadata" or finish('write_failed');
    print {$out} encode_json({windows=>$rows})."\n";
    close $out or finish('write_failed');
    finish('ok');
}
if ($mode eq 'health') {
    my $menu=model_menu();
    if (open my $out,'>',"$job/metadata") {
        print {$out} encode_json({plan=>$plan,models=>$menu})."\n";
        close $out;
    }
    finish('ok');
}
my %tools=(
    ask=>'Read,Glob,Grep',
    edit=>'Read,Glob,Grep,Edit,Write',
    agent=>'Read,Glob,Grep,Edit,Write,Bash'
);
finish('invalid_mode') if !exists $tools{$mode};
my $sid=$cfg->{sid} // '';
finish('invalid_input') unless $sid =~ /\A([a-f0-9]{8})([a-f0-9]{4})([a-f0-9]{4})([a-f0-9]{4})([a-f0-9]{12})\z/;
my $uuid="$1-$2-$3-$4-$5";
my $session="$root/sessions/$sid";
open my $sf,'>>',"$session/lock" or finish('session_path');
flock($sf,LOCK_EX|LOCK_NB) or finish('session_busy');
exit 2 if -e "$job/status";
my $workspace="$session/workspace";
my ($jid)=$job =~ m{/([0-9a-f]{32})\z};
my $desktop=desktop_enabled($cfg);
finish('mcp_unavailable') if $desktop && !desktop_socket($jid);
open my $owner,'>',"$session/current" or finish('workspace_error');
print {$owner} "$jid\n";
close $owner or finish('workspace_error');
if (-e $workspace || -l $workspace) {
    remove_tree($workspace,{error=>\my $err});
    finish('workspace_error') if @$err;
}
finish('workspace_error') unless -d "$job/base" && !-l "$job/base" &&
    rename("$job/base",$workspace) && chdir($workspace);
# Store only one clean upload per project, shared by its conversations. The
# copy is optional and outside the workspace. A cache miss affects speed only.
sub cache_input {
    open my $keyfile,'<',"$job/key" or return;
    my $key=<$keyfile> // '';
    chomp $key;
    return if $key !~ /\A[0-9a-f]{32}\z/;
    my $cache="$root/bases/$key";
    return unless system('/bin/cp','-cRp',$workspace,"$job/new-basis")==0;
    open my $lock,'>>',"$cache/lock" or return;
    flock($lock,LOCK_EX) or return;
    if (-d "$cache/tree") {
        rename "$cache/tree","$job/old-basis" or return;
    }
    rename "$job/new-basis","$cache/tree";
    close $lock;
    remove_tree("$job/old-basis") if -d "$job/old-basis";
}
cache_input();
exit 2 if -e "$job/status";
my $runtime= -x "$python/python3" ? 'For Python, use the standalone python3 on PATH or "$HOME/.local/share/minicode/v1/python/bin/python3".' : '';
if (!-d '/Library/Developer/CommandLineTools' && !-d '/Applications/Xcode.app') {
    $runtime.=' This host lacks Xcode and Command Line Tools. Developer stubs may request installation. The source snapshot has no .git folder.';
}
my @mcp=('--disallowedTools','mcp__*');
my $allowed=$tools{$mode};
if ($desktop) {
    # Only this task's stdio bridge can reach the client; no ambient MCP servers.
    $ENV{CLAUDE_CODE_DISABLE_ARTIFACT}='1';
    my $server={type=>'stdio',command=>'/usr/bin/perl',args=>["$RealBin/$RealScript",'--mcp',$jid]};
    @mcp=('--mcp-config',encode_json({mcpServers=>{liny=>$server}}));
    $allowed.=',mcp__liny__*';
    $runtime.=' The liny MCP tools operate the Liny client desktop. Use them for desktop actions requested by the user. Keep project file edits in this workspace.';
    $runtime.=' Bash runs on the Claude host. When mcp__liny__macbook_exec is available, use it for client-side commands, builds, tests and missing toolchains. Its default target snapshot fetches this workspace with your latest edits plus client-side dependencies on each call. Use relative cwd and combine steps needing shared outputs. Check the exit code, fix here and retest. For Git and actions requiring the original saved directory, target project lacks unmerged edits and writes directly outside merge/undo. Distinguish the tested version from the final merged version.';
}
my @command=(
    $cli,'-p','--verbose','--input-format','stream-json','--output-format','stream-json',
    '--include-partial-messages','--tools',$tools{$mode},'--allowedTools',$allowed,
    '--permission-mode',($mode eq 'ask' ? 'dontAsk':'acceptEdits'),
    '--strict-mcp-config',@mcp,
    '--disable-slash-commands','--setting-sources','user',
    '--append-system-prompt',
    'You are working via Liny. Never delegate. Use the current project directory, a fresh copy of the saved project each turn. Check current contents before editing because the user may have revised or reverted past edits. Separate completed tests from unverified work. Answer in Chinese unless asked otherwise. '.$runtime,
);
push @command,('--model',$cfg->{model}) if length($cfg->{model} // '');
push @command,('--effort',$cfg->{effort}) if length($cfg->{effort} // '');
sub diagnostic {
    local $_=shift;
    return 'usage_limit' if /hit your limit|out of extra usage|rate_limit_error|usage limit|rate limit|quota exceeded/i;
    return 'session_missing' if /no conversation found|session not found|no session|could not find conversation|cannot resume|unable to resume/i;
    return 'network_error' if /ECONNRESET|ETIMEDOUT|connection error|overloaded_error|connection refused|network error/i;
    return 'session_exists' if /session (id )?.*already in use/i;
    return 'cli_flags' if /unknown option|invalid argument|unrecognized option|invalid choice/i;
    return 'model_auth_error' if /not logged in|invalid api key|authentication_error|please run \/login/i;
    return 'model_unavailable' if /issue with the selected model|model .*not available|model.*does not exist|invalid model/i;
    return 'permission_denied' if /permission_denied|permission denied/i;
    return '';
}
# Keep a single CLI and workspace alive for the whole job. Only the worker writes
# its stdin and journal. SSH publishes complete, idempotent inputs independently.
my $interactive=$cfg->{steer};
push @command,'--replay-user-messages' if $interactive;
sub seal_input {
    open my $guard,'>>',"$job/steer.lock" or finish('write_failed');
    flock($guard,LOCK_EX) or finish('write_failed');
    open my $closed,'>',"$job/steer.closed" or finish('write_failed');
}
sub invoke {
    my ($resume)=@_;
    exit 2 if -e "$job/status";
    open my $first,'<',"$job/message" or finish('missing_input');
    my $input=<$first> // '';
    close $first;
    exit 2 if -e "$job/status";
    open my $journal,'>>',"$job/stream" or finish('stream_error');
    my $err=gensym;
    my $pid=open3(my $in,my $out,$err,@command,($resume ? '--resume' : '--session-id'),$uuid);
    local $SIG{PIPE}='IGNORE';
    fcntl($in,F_SETFL,fcntl($in,F_GETFL,0)|O_NONBLOCK) or finish('stream_error');
    my $read=IO::Select->new($out,$err);
    my $write=IO::Select->new();
    my ($diag,$preflight,$error,$buffer)=('',1,'','');
    my ($result,$failed,$invalid);
    my $inspect=$interactive ? qr/"type"\s*:\s*"(?:user|result)"/ : qr/"type"\s*:\s*"result"/;
    my ($closed,$seal,$order_size,$next)=(0,!$interactive,0,0);
    my (@order,%pending);
    my $diagnose=sub {
        my ($line)=@_;
        my $reason=diagnostic($line);
        $diag=$reason if $reason && $diag ne 'network_error';
        # Accept only the standalone CLI refusal for this exact session.
        # Other diagnostics, even on the same line, leave execution unknown.
        $preflight=0 if $line =~ /\S/ &&
            $line !~ /\A\s*(?:error:\s*)?session(?: id)?\s+["']?\Q$uuid\E["']?\s+(?:is\s+)?already in use\.?\s*\z/i;
    };
    my $ack=sub {
        my ($id)=@_;
        return unless defined($id) && !ref($id);
        $id =~ s/-//g;
        return unless delete $pending{$id};
        print {$journal} encode_json({type=>'steer_ack',id=>$id,accepted=>JSON::PP::true})."\n"
            or finish('stream_error');
    };
    while ($read->count) {
        if (!$closed && !length($input)) {
            # After sealing, drain everything committed before the seal, then
            # send EOF. A CLI may flush further replays and results before exit.
            my $size=(-s "$job/steer.order") // 0;
            if ($size!=$order_size) {
                open my $order,'<',"$job/steer.order" or finish('missing_input');
                @order=split ' ',scalar <$order>;
                $order_size=$size;
            }
            if ($next<@order) {
                my $id=$order[$next++];
                finish('invalid_input') unless $id =~ /\A[a-f0-9]{32}\z/;
                open my $file,'<',"$job/steer.$id" or finish('missing_input');
                $input=<$file> // '';
                $pending{$id}=1;
            } elsif ($seal) {
                close $in;
                $closed=1;
            }
        }
        $write->add($in) if !$closed && length($input);
        my ($ready,$writable)=IO::Select->select($read,$write,undef,$closed ? 1 : 0.10);
        # Cancellation publishes status before launchd unloads this job.
        # Stop sending inputs and appending late frames during that gap.
        if (-e "$job/status" || !-d "$job/started") {
            kill 'TERM',$pid;
            close $in unless $closed;
            close $out;
            close $err;
            waitpid($pid,0);
            exit 2;
        }
        next unless $ready;
        if (@$writable) {
            my $n=syswrite($in,$input);
            if ($n) {
                substr($input,0,$n,'');
                $write->remove($in) unless length($input);
            } elsif (!$!{EAGAIN} && !$!{EWOULDBLOCK} && !$!{EINTR}) {
                $write->remove($in);
                close $in;
                $closed=1;
            }
        }
        for my $fh (@$ready) {
            my $n=sysread($fh,my $bytes,65536);
            next if !defined($n) && $!{EINTR};
            if (!$n) {
                $read->remove($fh);
                next;
            }
            if ($fh==$err) {
                my $at=length($error);
                $error.=$bytes;
                while ((my $end=index($error,"\n",$at))>=0) {
                    $diagnose->(substr($error,0,$end+1,''));
                    $at=0;
                }
                next;
            }
            # Even a partial stdout frame rules out a preflight-only refusal.
            $preflight=0;
            my $at=length($buffer);
            $buffer.=$bytes;
            while ((my $end=index($buffer,"\n",$at))>=0) {
                my $line=substr($buffer,0,$end+1,'');
                $at=0;
                if ($line =~ $inspect) {
                    my $frame=eval { decode_json($line) };
                    if (ref($frame) ne 'HASH') {
                        $invalid=1;
                    } elsif ($interactive && ($frame->{type}//'') eq 'user' && $frame->{isReplay}) {
                        $ack->($frame->{uuid});
                        next; # Don't copy the prompt or its images back over SSH.
                    } elsif (($frame->{type}//'') eq 'result') {
                        # Keep the latest result unless an earlier one failed.
                        # Drain subsequent output through EOF in either case.
                        if (!$failed) {
                            $result=$frame;
                            $failed=$frame->{is_error} || ($frame->{subtype}//'') ne 'success'
                                || ($frame->{session_id}//'') ne $uuid;
                        }
                        if ($interactive) {
                            $ack->($_) for @{$frame->{user_message_uuids} // []};
                            if (!$seal && !$frame->{queued_turn_count}) {
                                $journal->flush or finish('stream_error');
                                seal_input();
                                $seal=1;
                            }
                        }
                    }
                }
                print {$journal} $line or finish('stream_error');
            }
            # Flush each pipe read, without waiting for the next event or
            # forcing one filesystem write per tiny streaming delta.
            $journal->flush or finish('stream_error');
        }
    }
    $diagnose->($error) if length $error;
    close $in unless $closed;
    close $journal or finish('stream_error');
    waitpid($pid,0);
    my $code=$?;
    exit 2 if -e "$job/status";
    finish('invalid_response') if !$code && ($invalid || length($buffer));
    return ($code,$diag,$preflight,$result);
}
my $resume=$cfg->{resume} || -f "$session/native";
my $prior=-f "$session/attempted";
open my $attempt,'>',"$session/attempted" or finish('session_path');
print {$attempt} "$jid\n";
close $attempt or finish('session_path');
my ($code,$diag,$preflight,$result)=invoke($resume);
# A cancelled first turn can reserve the CLI UUID before it writes init.
# Only an explicit preflight refusal of this exact UUID, on a prior local
# conversation and with zero output, permits initialising the CLI in resume
# mode. Never retry a prompt that produced a frame or a network failure.
if (!$resume && $prior && $code>0 && !($code & 127) && $preflight
    && $diag eq 'session_exists' && -z "$job/stream") {
    ($code,$diag,$preflight,$result)=invoke(1);
}
if ($code || !$result || $result->{is_error} || ($result->{subtype} // '') ne 'success') {
    my $reason=$result ? diagnostic($result->{result} // '') : '';
    finish($reason || $diag || ($code ? 'cli_error' : $result ? 'model_error' : 'invalid_response'));
}
finish('session_mismatch') unless ($result->{session_id} // '') eq $uuid;
finish('invalid_response') if $result->{queued_turn_count};
# A completed job owns an immutable view of its edits, independent of the next turn.
chdir($job) or finish('workspace_error');
rename($workspace,"$job/result") or finish('result_snapshot_error');
unlink "$session/current";
if (open my $mark,'>',"$session/native") {
    print {$mark} "$sid\n";
    close $mark;
}
finish('ok');
