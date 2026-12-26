#!/usr/bin/perl
# Read one selected transcript over SSH. Emit only public conversational text.
use strict;
use warnings;
use utf8;
use Fcntl qw(O_RDONLY O_NOFOLLOW O_NONBLOCK);
use JSON::PP qw(decode_json encode_json);

die "invalid_session\n" unless @ARGV == 1 &&
    $ARGV[0] =~ /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i;
my $id = lc($ARGV[0]);
my $home = $ENV{HOME} // '';
die "missing_home\n" unless $home =~ m{^/};
my $root = "$home/.claude/projects";

sub transcript {
    return if -l "$home/.claude" || -l $root || !-d $root;
    opendir(my $dirs, $root) or die "cannot_read_index\n";
    my ($selected, $modified);
    while (defined(my $name = readdir $dirs)) {
        my $folder = "$root/$name";
        next if $name =~ /^\./ || -l $folder || !-d $folder;
        my $file = "$folder/$id.jsonl";
        next if -l $file || !-f _;
        sysopen(my $fh, $file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or next;
        next unless -f $fh;
        my $stamp = (stat $fh)[9];
        if (!$selected || $stamp > $modified) {
            ($selected, $modified) = ($fh, $stamp);
        }
    }
    return $selected;
}

# CLI-injected reminders can share a text block with actual user input.
my $internal = qr{
    system(?:[-_]reminder|[-_]prompt)?|user-prompt-submit-hook|task-notification|
    (?:local-)?command-(?:caveat|name|message|args|stdout|stderr)|
    bash-(?:input|stdout|stderr)|ide_(?:opened_file|selection)|tool_(?:use|result)|
    developer|tool|tool_call|function_call|thinking|think|thoughts?|antThinking|
    redacted_thinking|analysis|reasoning|private[-_]reasoning
}ix;

sub public_text {
    my ($text, $role) = @_;
    return '' if !defined($text) || ref($text);
    $text =~ s{<($internal)(?:\s[^>]*)?>.*?(?:</\1\s*>|\z)}{}gis;
    return '' if $text =~ m{</$internal\s*>|<\|(?:channel|im_start)\|>}i;
    return '' if $text =~ m{
        \A\s*(?:system|developer|tool|thinking|analysis|reasoning|工具调用|内部推理)\s*[:：]
    }ix;
    $text =~ s{\b(?:data:[^\s,]*;)?base64\s*[:,]\s*[a-z0-9+/_=-]+}{}gi;
    $text =~ s{^(?:[a-z0-9+/]{64,76}\r?\n){3,}[a-z0-9+/=]*}{}gim;
    $text =~ s{(?<![a-z0-9+/_-])[a-z0-9+/_-]{128,}={0,2}}{}gi;
    $text =~ s/\A\s+|(?<!\s)\s+\z//g;
    if ($role eq 'user') {
        return '' if $text =~ m{
            \A(?:\[Request\ interrupted|This\ session\ is\ being\ continued|
            You\ are\ (?:working\ via\ Liny|Claude\ Code\b)|Base\ directory\ for\ this\ skill:|
            \#*\s*AGENTS\.md\ instructions\ for|role\s*=\s*worker\b|
            当前目录是\ Liny\ 的本轮独立副本|下面是原会话的聊天记录，供理解上下文|
            附上的文本文件|项目中的文件或文件夹：|请查看我附上的内容。)
        }ix;
    }
    return "$text";
}

sub hidden {
    my ($item) = @_;
    return $item->{isMeta} || $item->{isSidechain} || $item->{agentId} ||
        $item->{isCompactSummary} || $item->{isApiErrorMessage} ||
        $item->{parent_tool_use_id} || $item->{parentToolUseId} ||
        $item->{toolUseResult} || $item->{sourceToolAssistantUUID} ||
        $item->{isHidden} || $item->{hidden} || $item->{isPrivate} || $item->{isInternal} ||
        $item->{isThinking} || $item->{isReasoning} || $item->{isAttachment} ||
        ($item->{type} // '') =~ /\A(?:thinking|reasoning|analysis|redacted_thinking|tool_result)\z/ ||
        ($item->{encoding} // '') =~ /\Abase64\z/i ||
        (exists($item->{isVisible}) && !$item->{isVisible}) ||
        (exists($item->{isVisibleInTranscript}) && !$item->{isVisibleInTranscript}) ||
        ($item->{visibility} // '') =~ /\A(?:internal|hidden|private)\z/;
}

sub history {
    my $fh = transcript() or return [];
    my (@nodes, %index, $leaf);
    while (my $line = <$fh>) {
        next unless $line =~ /"(?:parentUuid|uuid)"\s*:/ ||
            ($line =~ /"type"\s*:\s*"(?:user|assistant)"/ && $line =~ /"message"\s*:/);
        my $row = eval { decode_json($line) };
        next unless ref($row) eq 'HASH';
        my $native = $row->{sessionId} // $row->{session_id} // $id;
        next if lc($native) ne $id;
        # Keep edges even for tool results, progress events and private blocks.
        # Older logs lack parentUuid. Only those entries use sequential order.
        my $uuid = $row->{uuid} // '';
        next if ref($uuid) || (length($uuid) && exists $index{$uuid});
        my $position = scalar @nodes;
        $index{$uuid} = $position if length($uuid);
        my $node = exists($row->{parentUuid}) ? {parent => $row->{parentUuid}} : {previous => $leaf};
        push @nodes, $node;
        next if hidden($row);
        my $role = $row->{type} // '';
        next unless $role eq 'assistant' || $role eq 'user';
        my $message = $row->{message};
        next unless ref($message) eq 'HASH' && !hidden($message)
            && ($message->{role} // '') eq $role && ($message->{model} // '') ne '<synthetic>';
        my $content = $message->{content};
        # Only direct text blocks are public. Never walk tool results, reasoning
        # blocks, images, document sources, attachments or arbitrary metadata.
        my @text;
        if (ref($content) eq 'ARRAY') {
            for my $part (@$content) {
                next unless ref($part) eq 'HASH' && ($part->{type} // '') eq 'text'
                    && !hidden($part) && !$part->{source};
                push @text, $part->{text};
            }
        } elsif (defined($content) && !ref($content)) {
            @text = ($content);
        }
        next unless @text;
        # Liny sends role instructions and file references before the prompt.
        if ($role eq 'user' && ($row->{cwd} // '') =~ m{/\.local/share/minicode/v1/sessions/}) {
            @text = ($text[-1]);
        }
        my $text = join("\n\n", grep { length } map { public_text($_, $role) } @text);
        next unless length($text);
        $node->{visible} = [$role, $text, $role eq 'assistant' ? ($message->{id} // '') : ''];
        $leaf = $position;
    }
    # A rewind leaves old siblings in the file. Walk from the last public
    # message before merging fragments. A broken link never joins two branches.
    my (@chain, %visited);
    while (defined($leaf) && !$visited{$leaf}++) {
        my $node = $nodes[$leaf];
        push @chain, $node->{visible} if $node->{visible};
        my $parent = $node->{parent};
        $leaf = defined($parent) && !ref($parent) ? $index{$parent} : $node->{previous};
    }
    my @messages;
    my $previous = '';
    for my $entry (reverse @chain) {
        my ($role, $text, $mid) = @$entry;
        # The CLI may append several text records with the same assistant ID.
        if ($mid && $previous eq $mid) {
            my $old = $messages[-1]{text};
            if (index($text, $old) == 0) {
                $messages[-1]{text} = $text;
            } elsif (index($old, $text) != 0) {
                $messages[-1]{text} .= "\n\n$text";
            }
        } else {
            push @messages, {role => $role, text => $text};
        }
        $previous = $mid;
    }
    return \@messages;
}
print encode_json(history()), "\n";
