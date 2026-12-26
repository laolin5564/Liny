#!/usr/bin/perl
# Sent on stdin over SSH. No worker startup, transcript copying or index writes.
use strict;
use warnings;
use utf8;
use Encode qw(decode_utf8);
use Fcntl qw(O_RDONLY O_NOFOLLOW O_NONBLOCK);
use JSON::PP qw(decode_json encode_json);

my $home = $ENV{HOME} // '';
die "missing_home\n" unless $home =~ m{^/};
my $user = decode_utf8($home);
my $root = "$home/.claude/projects";
my $window = 256 * 1024;

sub label {
    my ($value, $limit) = @_;
    return '' if !defined($value) || ref($value);
    $value =~ s/^\s+//;
    $value =~ s/[\r\n].*//s;
    $value =~ s/[\s\p{Cc}\p{Cf}]+/ /g;
    $value =~ s/ +$//;
    # Skip generated instructions, pasted output and possible credentials.
    return '' if $value =~ m{
        ^(?:[<\[\{/#\x60]|You\ (?:are|must)\b|System\b|This\ session\ is\ being\ continued|
           你是|当前目录是|附上的文本文件|项目中的文件或文件夹|请查看我附上的内容)
        |role\s*=\s*worker|://|@|-----BEGIN|\b(?:sk-|gh[pousr]_|xox[a-z]-)
        |[a-z0-9_+/=-]{24,}|\d{10,}|密[钥码]|口令|验证码|令牌|凭据|私钥|卡密
        |authorization|bearer|password|passwd|secret|token|api[ _-]?key|cookie
    }ix;
    $value =~ s/(?<=[。！？!?]).*|(?<=\.)\s+.*//;
    return substr("$value", 0, $limit);
}

sub user_title {
    my ($row) = @_;
    my $message = $row->{message};
    return if ref($message) ne 'HASH' || ($message->{role} // '') ne 'user';
    return if $row->{isMeta} || $row->{isCompactSummary} || $row->{toolUseResult};
    my $content = $message->{content};
    if (ref($content) eq 'ARRAY') {
        # A prompt may have role instructions, references and images before it.
        return if grep { ref($_) ne 'HASH' || ($_->{type} // '') !~ /^(text|image)$/ } @$content;
        my @text = grep { $_->{type} eq 'text' } @$content;
        return unless @text;
        $content = $text[-1]{text};
    }
    return label($content, 48);
}

sub session {
    my ($file, $id) = @_;
    return if -l $file || !-f _;
    sysopen(my $fh, $file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return;
    return unless -f $fh;
    my ($size, $updated) = (stat $fh)[7, 9];
    return unless $size;
    my ($path, $first, $found, $child);
    my %titles;
    # The initial messages identify the workspace. Recent renames are appended
    # near EOF. Skip partial records at either edge and very large tool payloads.
    my @offsets = (0);
    # Include the previous byte so a complete line on the boundary survives.
    push @offsets, $size - $window - 1 if $size > 2 * $window;
    for my $offset (@offsets) {
        my $length = @offsets == 1 ? $size : $window + ($offset ? 1 : 0);
        seek($fh, $offset, 0) or next;
        read($fh, my $block, $length) or next;
        $block =~ s/^[^\n]*\n?// if $offset;
        if (!$offset && @offsets > 1) {
            $block = substr($block, 0, 1 + rindex($block, "\n"));
        }
        for my $line (split /\n/, $block) {
            next unless $line =~ /"(?:customTitle|aiTitle|summary)"/
                || (!$path && $line =~ /"cwd"/)
                || (!$offset && !defined($first) && $line =~ /"type"\s*:\s*"user"/);
            my $row = eval { decode_json($line) };
            next unless ref($row) eq 'HASH';
            next if defined($row->{sessionId}) && lc($row->{sessionId}) ne $id;
            my $type = $row->{type} // '';
            next unless $type =~ /^(?:user|assistant|system|custom-title|ai-title|summary)$/;
            if ($row->{isSidechain} || $row->{agentId}) {
                $child = 1;
                next;
            }
            $found = 1 if $type =~ /^(?:user|assistant|system)$/;
            my $cwd = $row->{cwd};
            $path //= $cwd if defined($cwd) && !ref($cwd) && $cwd =~ m{\A/[^\p{Cc}]*\z};
            if ($type eq 'user' && !$offset && !defined($first)) {
                $first = user_title($row);
            } elsif ($type eq 'custom-title') {
                $titles{custom} = label($row->{customTitle}, 120);
            } elsif ($type eq 'ai-title') {
                $titles{ai} = label($row->{aiTitle}, 120);
            } elsif ($type eq 'summary') {
                $titles{summary} = label($row->{summary}, 80);
            }
        }
    }
    return unless $found || (!$child && %titles);
    my $origin = 'CLI';
    if ($path) {
        $origin = 'Liny 副本' if $path =~ m{^\Q$user\E/\.local/share/minicode/v1/sessions/};
        $origin = 'ccmini 副本' if $path =~ m{^\Q$user\E/\.local/share/ccmini/jobs/};
    }
    my $title = $titles{custom} || $titles{ai} || $titles{summary} || $first || '';
    return { native => $id, paths => $path ? [$path] : [], title => $title,
             updated => $updated, origin => $origin };
}

my %items;
if (!-l "$home/.claude" && !-l $root && -d $root) {
    opendir(my $dirs, $root) or die "cannot_read_index\n";
    while (defined(my $name = readdir $dirs)) {
        my $folder = "$root/$name";
        next if $name =~ /^\./ || -l $folder || !-d $folder;
        opendir(my $files, $folder) or next;
        while (defined(my $file = readdir $files)) {
            next unless $file =~ /\A([0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\.jsonl\z/i;
            my $id = lc($1);
            my $item = session("$folder/$file", $id) or next;
            $items{$id} = $item if !$items{$id} || $item->{updated} > $items{$id}{updated};
        }
    }
}
print encode_json([sort { $b->{updated} <=> $a->{updated} || $a->{native} cmp $b->{native} } values %items]), "\n";
