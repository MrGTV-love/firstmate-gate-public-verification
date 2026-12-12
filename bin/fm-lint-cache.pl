#!/usr/bin/env perl
# fm-lint-cache.pl - private dependency selection, success cache, and host-slot gate for fm-lint.sh.
# Usage: perl fm-lint-cache.pl select <root> <NUL-separated changes on stdin>
#        perl fm-lint-cache.pl check <cache-dir|off> <root> <shellcheck> <args> -- <file>
#             [--execute <cold-command...>]
# ShellCheck keeps source-following checks and root-local dataflow; only identical successful checks
# are reused. Cache-key flock serializes identical misses before host admission.
# --execute wraps a cold analysis with the gate/watchdog/time command supplied
# by fm-lint.sh; the analysis identity remains the ShellCheck binary and args.
#
use Cwd qw(abs_path);
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Fcntl qw(:flock F_SETFD);
use File::Path qw(make_path);
use File::Basename qw(dirname basename);

# Private gate protocol; bin/fm-lint.sh's header owns the public pool controls.
# Usage: perl fm-lint-cache.pl gate <slot-dir> <ncpu> <run-id> <wait-file> -- <command...>
# Commands inherit the flock descriptor across exec, so killing the gate cannot
# release capacity while a protected descendant still holds it; the kernel
# releases the slot when the last inherited descriptor closes.
# Live requests take a ticket under admission.lock; a request's flock is its
# liveness proof, so a killed waiter cannot strand the queue. Capacity is the
# CPU-derived cap alone; host load never shrinks it, so unrelated machine load
# cannot starve lint. Service is shared per run, not per worker: an admitted
# request records its run and ticket in its slot file, and a free slot goes to
# the waiting run holding the fewest slots, then the run served least recently,
# then the oldest ticket. Within a run, tickets stay FIFO, so every waiting run
# and request makes progress. A head ticket whose owner has been stopped for a
# second is skipped; one ps call checks every waiting owner, and only after a
# free slot has stayed unclaimed for that second. A waiter that has been unable
# to take admission.lock for a second looks, at most once a second, for a stopped
# gate on this slot directory; if one exists, its owner may hold the lock, so
# the waiter scans without the lock. Slot flocks alone enforce the capacity bound.
# Admission retains the slot.* protocol so in-flight older gates remain bounded.
# The high-resolution wait is written in milliseconds to <wait-file> before
# launch so the caller can account for queue time separately.
if (($ARGV[0] // '') eq 'gate') {
    require POSIX;
    require Time::HiRes;
    my (undef, $slot_dir, $ncpu, $run, $wait_file, $dashes, @command) = @ARGV;
    die "fm-lint-gate: invalid private invocation\n"
        unless defined $dashes && $dashes eq '--' && @command && ($ncpu // '') =~ /\A[1-9][0-9]*\z/
            && ($run // '') =~ /\A[A-Za-z0-9_-]{1,64}\z/;
    my ($child, $caught);
    my %signal_number = (HUP => 1, INT => 2, TERM => 15);
    for my $name (keys %signal_number) {
        $SIG{$name} = sub { $caught = $name; kill 'TERM', $child if $child; };
    }
    my $cap = ($ENV{FM_LINT_HOST_SLOTS} // '') =~ /\A[1-9][0-9]*\z/ ? $ENV{FM_LINT_HOST_SLOTS} + 0
        : ($ncpu >> 1) > 2 ? ($ncpu >> 1) : 2;
    my $stopped_owners = sub {
        my %stopped;
        open(my $ps, '-|', 'ps', '-o', 'pid=,stat=', '-p', join(',', @_)) or return %stopped;
        while (my $line = <$ps>) { $stopped{$1} = 1 if $line =~ /\A\s*([0-9]+)\s+T/; }
        close $ps;
        return %stopped;
    };
    my ($slot, $waited_from, $ticket, $ticket_path, $ticket_number, $coordinator);
    my ($blocked_at, $checked_at, $bypass);
    my $stopped_gate = sub {
        open(my $ps, '-|', 'ps', '-axww', '-o', 'pid=,stat=,command=') or return 0;
        my $found = 0;
        while (my $line = <$ps>) {
            next unless $line =~ /\A\s*([0-9]+)\s+T\S*\s+(.*)\z/s && $1 != $$;
            $found = 1 if index($2, " gate $slot_dir ") >= 0;
        }
        close $ps;
        return $found;
    };
    my ($passed, $passed_at, %stopped);
    my $available = eval { make_path($slot_dir, {mode => 0700}); -d $slot_dir && -w _ };
    $available = 0 if $available && !open($coordinator, '>>', "$slot_dir/admission.lock");
    if ($available) {
        $waited_from = Time::HiRes::time();
        ACQUIRE: while (!$slot && !$caught) {
            if (flock($coordinator, LOCK_EX | LOCK_NB)) {
                undef $blocked_at;
                undef $bypass;
            } else {
                unless ($!{EWOULDBLOCK} || $!{EAGAIN} || $!{EINTR}) { $available = 0; last; }
                my $now = Time::HiRes::time();
                $blocked_at //= $now;
                if ($now - $blocked_at >= 1 && $now - ($checked_at // 0) >= 1) {
                    $checked_at = $now;
                    $bypass = $stopped_gate->();
                }
                unless ($bypass) {
                    Time::HiRes::sleep(0.1);
                    next;
                }
            }
            unless ($ticket) {
                open(my $sequence, '+>>', "$slot_dir/queue.next")
                    or do { $available = 0; last; };
                seek($sequence, 0, 0) or do { $available = 0; last; };
                my $number = <$sequence> // "0\n";
                unless ($number =~ /\A[0-9]+\n\z/) { $available = 0; last; }
                close $sequence;
                my $next;
                open($next, '>', "$slot_dir/queue.next.tmp.$$")
                    && print({$next} $number + 1, "\n") && close($next)
                    && rename("$slot_dir/queue.next.tmp.$$", "$slot_dir/queue.next")
                    or do { $available = 0; last; };
                $ticket_number = $number + 1;
                $ticket_path = sprintf '%s/queue.%020d.%d.%s', $slot_dir, $ticket_number, $$, $run;
                open($ticket, '>>', $ticket_path) && flock($ticket, LOCK_EX | LOCK_NB)
                    or do { $available = 0; last; };
            }
            my (@free, @slots);
            for my $index (0 .. $cap - 1) {
                my $path = "$slot_dir/slot.$index";
                open(my $fh, '>>', $path) or do { $available = 0; last ACQUIRE; };
                if (flock($fh, LOCK_EX | LOCK_NB)) { push @free, $fh; push @slots, [$path, 0]; next; }
                my $busy = $!{EWOULDBLOCK} || $!{EAGAIN} || $!{EINTR};
                close $fh;
                unless ($busy) { $available = 0; last ACQUIRE; }
                push @slots, [$path, 1];
            }
            undef $passed unless @free;
            if (@free) {
                my (%held, %served, %oldest, %owners);
                for my $entry (@slots) {
                    open(my $record, '<', $entry->[0]) or next;
                    my $line = <$record> // '';
                    next unless $line =~ /\A([A-Za-z0-9_-]+)\t([0-9]+)\n\z/;
                    $held{$1}++ if $entry->[1];
                    $served{$1} = $2 if ($served{$1} // 0) < $2;
                }
                opendir(my $queue, $slot_dir) or do { $available = 0; last ACQUIRE; };
                my @requests = sort grep { /\Aqueue\.[0-9]{20}\.[0-9]+\.[A-Za-z0-9_-]+\z/ } readdir $queue;
                closedir $queue;
                for my $name (@requests) {
                    my $path = "$slot_dir/$name";
                    my ($owner, $owner_run) = $name =~ /\Aqueue\.[0-9]{20}\.([0-9]+)\.(.+)\z/;
                    if ($path ne $ticket_path) {
                        open(my $request, '>>', $path) or do { $available = 0; last ACQUIRE; };
                        if (flock($request, LOCK_EX | LOCK_NB)) {
                            unlink($path) or $!{ENOENT} or do { $available = 0; last ACQUIRE; };
                            next;
                        }
                        unless ($!{EWOULDBLOCK} || $!{EAGAIN} || $!{EINTR}) { $available = 0; last ACQUIRE; }
                        $owners{$owner} = 1;
                        next if $stopped{$owner};
                    }
                    $oldest{$owner_run} //= $path;
                }
                my ($next) = sort {
                    ($held{$a} // 0) <=> ($held{$b} // 0)
                        || ($served{$a} // 0) <=> ($served{$b} // 0)
                        || $oldest{$a} cmp $oldest{$b}
                } keys %oldest;
                if (defined $next && $oldest{$next} eq $ticket_path) {
                    $slot = shift @free;
                    truncate($slot, 0) && syswrite($slot, "$run\t$ticket_number\n");
                } elsif (defined $next) {
                    my $now = Time::HiRes::time();
                    if (($passed // '') ne $oldest{$next}) {
                        ($passed, $passed_at) = ($oldest{$next}, $now);
                    } elsif ($now - $passed_at >= 1) {
                        %stopped = $stopped_owners->(sort keys %owners);
                        $passed_at = $now;
                    }
                }
            }
            close $_ for @free;
            if ($slot) {
                unlink($ticket_path);
                close $ticket;
                undef $ticket;
            }
            flock($coordinator, LOCK_UN);
            Time::HiRes::sleep(0.1) unless $slot || $caught;
        }
    }
    if ($ticket) { unlink($ticket_path); close $ticket; }
    close $coordinator if $coordinator;
    if ($slot && !defined fcntl($slot, F_SETFD, 0)) {
        close $slot;
        undef $slot;
        $available = 0;
    }
    unless ($available) {
        warn "fm-lint: host slot directory unavailable; running without the host-wide ShellCheck bound\n";
    }
    if (open(my $fh, '>', $wait_file)) {
        printf {$fh} "%d\n", $waited_from ? (Time::HiRes::time() - $waited_from) * 1000 : 0;
        close $fh;
    }
    exit 128 + $signal_number{$caught} if $caught;
    $child = fork();
    die "fm-lint-gate: fork: $!\n" unless defined $child;
    if (!$child) {
        exec {$command[0]} @command;
        warn "fm-lint-gate: exec $command[0]: $!\n";
        POSIX::_exit(127);
    }
    kill 'TERM', $child if $caught;
    my $reaped;
    while (($reaped = waitpid($child, 0)) == -1 && $!{EINTR}) { }
    my $status = $reaped == $child ? $? : 127 << 8;
    exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
}

# Private resident-memory watch. Usage: perl fm-lint-cache.pl rsswatch <limit-kib> <rss-file> -- <command...>
# fm-lint.sh runs this only on native macOS, which cannot apply ulimit -v and so
# has no other memory bound on a root. It runs the command in a process group
# of its own and samples once a second that command's process tree within that
# group, reading only the group's own processes and never the whole host's.
# Each sample is the larger of the tree's resident size and its physical
# footprint, which also counts the compressed pages jetsam counts, both read by
# a long-lived libproc reader (fm-proc-info.py mem-tree) started at the first
# tick, so a command that ends sooner starts none. Each reader runs under the
# interpreter fm-lint.sh resolved once (FM_LINT_INTERNAL_PYTHON), or python3
# when that is unset. A reader's first reply may take 2 s, which covers its
# start-up; each later reply has 0.5 s. A tick whose reply is late or malformed
# is sampled by ps, which gives resident size alone; that reply is discarded
# and a new reader starts for the next tick. A replacement that cannot start,
# or that fails before it replies, is one failed restart, and the next tick
# tries again. The reader is given up for the rest
# of the command, with ps sampling every later tick, only when libproc cannot
# read the command, the command's first reader exits before its first reply,
# or three restarts in a row fail; a good reply resets that count. The reason
# is then appended to <rss-file> once as rss_reader_unavailable=<reason>. Crossing the limit ends the group with
# KILL, records the peak sampled as max_rss_kib=<KiB> in <rss-file> (the file
# /usr/bin/time would have written), names the bound on stderr, and exits 98,
# which fm-lint.sh reports as a memory failure so the root takes its narrower
# retry. Any other end passes the command's own status straight through.
# Every end appends to
# <rss-file> how many samples each source gave, as
# rss_samples=libproc:<n>,ps:<n>, for the roots log. A signal to the watch, or
# the loss of its parent, ends the group within about one tick (about 1 s, or
# about 6 s if the command ignores TERM) after the lint that started it ends;
# the watch itself sits in a group of its own, out of reach of its owner's
# group sweep. Samples that keep failing warn once and sampling goes on each
# later tick rather than failing lint.
if (($ARGV[0] // '') eq 'rsswatch') {
    require POSIX;
    require Time::HiRes;
    my (undef, $limit, $rss_file, $dashes, @command) = @ARGV;
    die "fm-lint-rsswatch: invalid private invocation\n"
        unless defined $dashes && $dashes eq '--' && @command && defined $rss_file
            && ($limit // '') =~ /\A[1-9][0-9]*\z/;
    my $helper = dirname(abs_path($0)) . '/fm-proc-info.py';
    my $owner = getppid();
    # The watch keeps a process group of its own, apart from its owner's and
    # its command's, so an owner's group sweep cannot kill it before it has
    # ended the command's group (it notices the lost parent within a tick).
    POSIX::setpgid(0, 0);
    my $python = $ENV{FM_LINT_INTERNAL_PYTHON} || 'python3';
    my ($to_reader, $from_reader, $reader_pid, $reader_fresh, $reader_down, $reader_answered);
    my ($reader_failures, %samples) = (0, libproc => 0, ps => 0);
    my $stop_reader = sub {
        return unless $reader_pid;
        kill 'KILL', $reader_pid;
        waitpid($reader_pid, 0);
        close $to_reader;
        close $from_reader;
        undef $reader_pid;
    };
    # The reader stays in the watch's own group, so the bound never counts or
    # ends it, and it exits when the watch closes its input.
    my $start_reader = sub {
        my ($root_pid) = @_;
        require IPC::Open2;
        no warnings 'exec';
        my $first = !defined $reader_fresh;
        $reader_pid = -r $helper
            ? eval { IPC::Open2::open2($from_reader, $to_reader, $python, $helper, 'mem-tree', $root_pid) } : undef;
        ($reader_fresh, $reader_answered) = ($first && $reader_pid ? 1 : 0, 0);
        return if $reader_pid;
        $reader_down = $first ? 'exited-at-start' : ++$reader_failures > 3 ? 'restarts-failed' : undef;
    };
    # KiB of the group leader <pid> and its live descendants in its group, the
    # larger of footprint and resident size, or undef when unreadable.
    my $tree_rss = sub {
        my ($root_pid) = @_;
        $start_reader->($root_pid) unless $reader_pid || $reader_down;
        if ($reader_pid) {
            local $SIG{PIPE} = 'IGNORE';
            my ($answer, $ready) = ('', '');
            vec($ready, fileno($from_reader), 1) = 1;
            my $gone = !syswrite($to_reader, "\n");
            my $wait = $reader_answered ? 0.5 : 2;
            while (!$gone && $answer !~ /\n/ && select(my $readable = $ready, undef, undef, $wait) > 0) {
                $gone = !sysread($from_reader, $answer, 64, length $answer);
            }
            if ($answer =~ /\A([0-9]+) ([0-9]+)\n\z/) {
                ($reader_failures, $reader_fresh, $reader_answered) = (0, 0, 1);
                $samples{libproc}++;
                return $1 > $2 ? $1 + 0 : $2 + 0;
            }
            my $fresh = $reader_fresh;
            $stop_reader->();
            $reader_down = $answer eq "-\n" ? 'libproc-unreadable'
                : $gone && $fresh ? 'exited-at-start'
                : ++$reader_failures > 3 ? 'restarts-failed' : undef;
            $start_reader->($root_pid) unless $reader_down;
        }
        my (%parent, %rss);
        {
            no warnings 'exec';
            if (open(my $ps, '-|', 'ps', '-o', 'pid=,ppid=,rss=', '-g', $root_pid)) {
                while (my $line = <$ps>) {
                    next unless $line =~ /\A\s*([0-9]+)\s+([0-9]+)\s+([0-9]+)\s*\z/;
                    ($parent{$1}, $rss{$1}) = ($2, $3);
                }
                close $ps;
            }
        }
        return undef unless exists $rss{$root_pid};
        $samples{ps}++;
        my (%children, $total, @queue);
        push @{$children{$parent{$_}}}, $_ for keys %parent;
        @queue = ($root_pid);
        while (defined(my $pid = shift @queue)) {
            $total += $rss{$pid} // 0;
            push @queue, @{$children{$pid} // []};
        }
        return $total;
    };
    my ($child, $caught, $term_at, $over, $warned);
    my ($peak, $misses) = (0, 0);
    my %signal_number = (HUP => 1, INT => 2, TERM => 15);
    for my $name (keys %signal_number) {
        $SIG{$name} = sub {
            $caught = $name;
            $term_at //= Time::HiRes::time();
            kill 'TERM', -$child if $child;
        };
    }
    # Perl restarts waitpid after a handled signal, so the sampling runs in the
    # timer's handler while the main flow blocks in waitpid.
    my $busy;
    my $sample = sub {
        if (!$caught && getppid() != $owner) {
            $caught = 'TERM';
            $term_at = Time::HiRes::time();
            kill 'TERM', -$child;
        }
        kill 'KILL', -$child if $caught && Time::HiRes::time() - $term_at >= 5;
        return if $caught || $over;
        my $rss = $tree_rss->($child);
        # A root that exits mid-sample is a zombie no sampler can read, so only
        # three misses in a row mean the sampler is failing.
        if (!defined $rss) {
            return unless kill 0, $child;
            return if ++$misses < 3 || $warned;
            warn "fm-lint: resident-memory watch cannot sample this root; the per-root resident bound applies only once a sample succeeds\n";
            $warned = 1;
            return;
        }
        $misses = 0;
        $peak = $rss if $rss > $peak;
        return unless $rss > $limit;
        $over = 1;
        kill 'KILL', -$child;
        if (open(my $fh, '>', $rss_file)) { printf {$fh} "max_rss_kib=%d\n", $peak; close $fh; }
        warn sprintf("fm-lint: root exceeded the %d KiB resident-memory bound (FM_LINT_ROOT_RSS_KIB) at %d KiB; ended\n", $limit, $peak);
    };
    $SIG{ALRM} = sub {
        local ($?, $!);
        return if $busy || !$child;
        $busy = 1;
        $sample->();
        $busy = 0;
    };
    $child = fork();
    die "fm-lint-rsswatch: fork: $!\n" unless defined $child;
    if (!$child) {
        POSIX::setpgid(0, 0);
        exec {$command[0]} @command;
        warn "fm-lint-rsswatch: exec $command[0]: $!\n";
        POSIX::_exit(127);
    }
    POSIX::setpgid($child, $child);
    kill 'TERM', -$child if $caught;
    Time::HiRes::setitimer(Time::HiRes::ITIMER_REAL(), 1, 1);
    my $reaped = waitpid($child, 0);
    my $status = $reaped == $child ? $? : 127 << 8;
    Time::HiRes::setitimer(Time::HiRes::ITIMER_REAL(), 0, 0);
    kill 'KILL', -$child if $over || $caught;
    $stop_reader->();
    if (open(my $fh, '>>', $rss_file)) {
        printf {$fh} "rss_samples=libproc:%d,ps:%d\n", @samples{qw(libproc ps)};
        print {$fh} "rss_reader_unavailable=$reader_down\n" if $reader_down;
        close $fh;
    }
    exit 98 if $over;
    exit 128 + $signal_number{$caught} if $caught;
    exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
}

my ($mode, $root, @args) = @ARGV;
my $cache;
if (defined $mode && $mode eq 'check') {
    $cache = $root;
    $root = shift @args;
}
die "fm-lint-cache: invalid private invocation\n" unless defined $root && ($mode eq 'select' || $mode eq 'check');
chdir $root or die "fm-lint-cache: chdir $root: $!\n";
my $canonical_root = abs_path('.');
$root = $canonical_root if defined $canonical_root;
my @inventory = sort map { glob $_ } qw(bin/*.sh bin/backends/*.sh tests/*.sh .agents/skills/*/check.sh);
my @source_candidates = @inventory;
my (%text, %edges, %select_edges, %unknown);
sub contents {
    my ($path) = @_;
    return $text{$path} if exists $text{$path};
    open my $fh, '<', $path or return $text{$path} = undef;
    local $/;
    return $text{$path} = <$fh>;
}
sub identity_path {
    my ($path) = @_;
    my $absolute = abs_path($path);
    if (!defined $absolute) {
        my $parent = abs_path(dirname($path));
        $absolute = "$parent/" . basename($path) if defined $parent;
    }
    return $path unless defined $absolute;
    $absolute =~ s{^\Q$root\E/}{};
    return $absolute;
}
sub balanced_text {
    my ($body, $position, $open, $close, $subs, $in_arith) = @_;
    my $start = $$position;
    my $depth = 1;
    my (@cases, @pat_depth, @pat_start, $cmd_start);
    $cmd_start = 1;
    my $track_case = ($open eq '(' && !$in_arith);
    while ($$position < length $body) {
        my $char = substr($body, $$position, 1);
        if ($char eq $open) {
            if ($track_case && @cases && $cases[-1] eq 'pattern') {
                if ($pat_start[-1]) {
                    $pat_start[-1] = 0;
                } else {
                    $pat_depth[-1]++;
                }
                $$position++;
                next;
            }
            $depth++;
            $$position++;
            $cmd_start = 1;
            next;
        }
        if ($char eq $close) {
            if ($track_case && @cases && $cases[-1] eq 'pattern') {
                if ($pat_depth[-1] > 0) {
                    $pat_depth[-1]--;
                } else {
                    $cases[-1] = 'body';
                    $cmd_start = 1;
                }
                $$position++;
                next;
            }
            $$position++;
            return substr($body, $start, $$position - $start - 1) if --$depth == 0;
            next;
        }
        if ($track_case && $char eq ';' && @cases && $cases[-1] eq 'body'
            && substr($body, $$position + 1, 1) =~ /[;&]/) {
            $cases[-1] = 'pattern';
            $pat_depth[-1] = 0;
            $pat_start[-1] = 1;
            $$position += 2;
            $cmd_start = 1;
            next;
        }
        if ($char =~ /[\s;&|<>]/) {
            $cmd_start = 1 if $char =~ /[\n;|&]/;
            $$position++;
            next;
        }
        if ($char eq '#' && $open eq '(' && !$in_arith) {
            my $end = index($body, "\n", $$position);
            $$position = $end < 0 ? length($body) : $end;
            next;
        }
        my $before = $$position;
        my $word = shell_word($body, $position, {}, $close);
        push @$subs, @{$word->{subs}} if defined $subs;
        if ($track_case) {
            if (@cases && $cases[-1] eq 'pattern') {
                if ($pat_start[-1] && $word->{raw} eq 'esac') {
                    pop @cases;
                    pop @pat_depth;
                    pop @pat_start;
                } else {
                    $pat_start[-1] = 0;
                }
                $cmd_start = 0;
            } elsif (@cases && $cases[-1] eq 'header') {
                if ($word->{raw} eq 'in') {
                    $cases[-1] = 'pattern';
                    $pat_depth[-1] = 0;
                    $pat_start[-1] = 1;
                }
                $cmd_start = 0;
            } elsif ($cmd_start && $word->{raw} eq 'case') {
                push @cases, 'header';
                push @pat_depth, 0;
                push @pat_start, 0;
                $cmd_start = 0;
            } elsif ($cmd_start && @cases && $word->{raw} eq 'esac') {
                pop @cases;
                pop @pat_depth;
                pop @pat_start;
                $cmd_start = 0;
            } elsif ($cmd_start && $word->{raw} =~ /^(?:if|then|elif|else|while|until|do|!|\{)$/) {
                $cmd_start = 1;
            } else {
                $cmd_start = 0;
            }
        }
        $$position++ if $$position == $before;
    }
    return substr($body, $start);
}
sub shell_word {
    my ($body, $position, $parameters, $stop, $literal) = @_;
    my ($value, $quote, @subs) = ('', '');
    my $raw_start = $$position;
    while ($$position < length $body) {
        my $char = substr($body, $$position, 1);
        last if !$quote && defined $stop && $char eq $stop;
        last if !$quote && $char =~ /[\s;&|<>()]/ && substr($body, $$position, 2) !~ /^[<>]\(/;
        if (!$quote && $char eq "'") {
            my $end = index($body, "'", $$position + 1);
            $end = length $body if $end < 0;
            $value .= substr($body, $$position + 1, $end - $$position - 1);
            $$position = $end < length($body) ? $end + 1 : $end;
            next;
        }
        if ($char eq '"') { $quote = $quote ? '' : '"'; $$position++; next; }
        if ($char eq '\\') {
            my $next = substr($body, $$position + 1, 1);
            $value .= '\\' if $quote && $next !~ /[\$`"\\\n]/;
            $value .= $next unless $next eq "\n";
            $$position += 2;
            next;
        }
        if (substr($body, $$position, 2) eq '$(' || (!$quote && substr($body, $$position, 2) =~ /^[<>]\(/)) {
            my $start = $$position;
            $$position += 2;
            if (!$literal && substr($body, $$position, 1) eq '(') {
                balanced_text($body, $position, '(', ')', \@subs, 1);
            } else {
                my $program = balanced_text($body, $position, '(', ')');
                push @subs, $program unless $literal || $program =~ /^\(/;
            }
            $value .= $literal ? substr($body, $start, $$position - $start) : "\x01";
            next;
        }
        if ($char eq '`') {
            my $start = $$position;
            $$position++;
            my $program = '';
            while ($$position < length $body) {
                my $part = substr($body, $$position++, 1);
                last if $part eq '`';
                if ($part eq '\\' && substr($body, $$position, 1) =~ /[\$`\\]/) {
                    $part = substr($body, $$position++, 1);
                }
                $program .= $part;
            }
            push @subs, $program unless $literal;
            $value .= $literal ? substr($body, $start, $$position - $start) : "\x01";
            next;
        }
        if ($char eq '$' && !$literal) {
            pos($body) = $$position;
            if ($body =~ /\G\$(?:\{([0-9]+)\}|([0-9]))/gc) {
                my $number = defined $1 ? $1 : $2;
                $$position = pos($body);
                $value .= exists $parameters->{$number} ? $parameters->{$number} : "\x01";
                next;
            }
            if ($body =~ /\G\$(?:[A-Za-z_]\w*|[?!#*@-])/gc) {
                $$position = pos($body);
                $value .= "\x01";
                next;
            }
            if (substr($body, $$position, 2) eq '${') {
                $$position += 2;
                balanced_text($body, $position, '{', '}', \@subs);
                $value .= "\x01";
                next;
            }
        }
        $value .= $char;
        $$position++;
    }
    return {value => $value, raw => substr($body, $raw_start, $$position - $raw_start), subs => \@subs};
}
sub source_dependency {
    my ($path, $word, $deps, $finite_backend, $in_child) = @_;
    unless (defined $word) { $unknown{$path} = 1 unless $in_child; return; }
    my $source = $word->{value};
    return if $source eq '/dev/null';
    if ($source =~ m{^\x01(/[^\x01\$`*?\[\\<>&|'"]+)\z}) {
        my $suffix = $1;
        $deps->{".$suffix"} = 1;
        $deps->{dirname($path) . $suffix} = 1;
        my ($base) = $source =~ m{([^/]+)$};
        $deps->{$_} = 1 for grep { m{(?:^|/)\Q$base\E$} } @source_candidates;
    } elsif ($source ne '' && $source !~ /[\x01\$`*?\[\\<>&|'"]/ && $source !~ /^-/) {
        $source =~ s{^\./}{};
        $deps->{$source} = 1;
    } else {
        return if $finite_backend && ($word->{raw} eq '"$adapter"' || $word->{raw} eq '$adapter');
        $unknown{$path} = 1 unless $in_child;
    }
}
sub command_dependencies {
    my ($path, $words, $deps, $child_deps, $finite_backend, $stdin, $in_child) = @_;
    my @words = @$words;
    while (@words) {
        my $raw = $words[0]{raw} // $words[0]{value};
        $raw =~ s/\\\n//g;
        last unless $raw =~ /^(?:if|then|elif|else|while|until|do|!|time)$/ || $raw =~ /^[A-Za-z_]\w*=/;
        my $prefix = shift @words;
        shift @words if $prefix->{value} eq 'time' && @words && $words[0]{value} eq '-p';
    }
    return unless @words;
    my $command = shift @words;
    my $target_deps = $in_child ? $child_deps : $deps;
    if ($command->{value} =~ /^(?:builtin|command)$/ && @words && $words[0]{value} =~ /^(?:source|\.)$/) {
        $unknown{$path} = 1 unless $in_child;
        shift @words;
        source_dependency($path, $words[0], $target_deps, $finite_backend, $in_child);
    } elsif ($command->{value} =~ /^(?:source|\.)$/) {
        source_dependency($path, $words[0], $target_deps, $finite_backend, $in_child);
    } else {
        while ($command->{value} =~ /^(?:exec|command|env)$/ && @words) {
            shift @words while @words && ($words[0]{value} =~ /^-/ || $words[0]{value} =~ /^[A-Za-z_]\w*=/);
            return unless @words;
            $command = shift @words;
        }
        return unless $command->{value} =~ m{(?:^|/)(?:bash|sh)$};
        my $stdin_mode = 0;
        while (@words && $words[0]{value} =~ /^[-+]/) {
            my $option = shift @words;
            if ($option->{value} eq '-') { $stdin_mode = 1; last; }
            last if $option->{value} eq '--';
            if ($option->{value} =~ /^-[A-Za-z]*c[A-Za-z]*$/) {
                my $payload = shift @words;
                return unless defined $payload;
                # ShellCheck never parses or reads files referenced inside child
                # bash/sh -c strings: keep statically resolved targets for caller
                # selection only, never as ShellCheck cache inputs or unknown-source
                # poison, even when another part of the -c payload is dynamic.
                my %child_parameters;
                $child_parameters{$_} = $words[$_]{value} for 0 .. $#words;
                scan_program($path, $payload->{value}, $deps, $child_deps, $finite_backend, \%child_parameters, 1);
                return;
            }
            $stdin_mode = 1 if $option->{value} =~ /^-[A-Za-z]*s[A-Za-z]*$/;
            shift @words if $option->{value} =~ /^(?:[-+][oO]|--rcfile|--init-file)$/;
        }
        if (!$stdin_mode && @words && $words[0]{value} eq '-') { $stdin_mode = 1; shift @words; }
        return unless defined $stdin && ($stdin_mode || !@words);
        my %child_parameters;
        $child_parameters{$_ + 1} = $words[$_]{value} for 0 .. $#words;
        $stdin->{parameters} = \%child_parameters;
    }
}
sub scan_heredoc_parent_subs {
    my ($path, $body, $deps, $child_deps, $finite_backend, $parameters, $in_child) = @_;
    my $position = 0;
    while ($position < length $body) {
        my $char = substr($body, $position, 1);
        if ($char eq '\\') {
            $position += 2;
            next;
        }
        if (substr($body, $position, 2) eq '$(') {
            $position += 2;
            if (substr($body, $position, 1) eq '(') {
                my @subs;
                balanced_text($body, \$position, '(', ')', \@subs, 1);
                scan_program($path, $_, $deps, $child_deps, $finite_backend, $parameters, $in_child) for @subs;
            } else {
                my $program = balanced_text($body, \$position, '(', ')');
                scan_program($path, $program, $deps, $child_deps, $finite_backend, $parameters, $in_child);
            }
            next;
        }
        if (substr($body, $position, 2) eq '${') {
            $position += 2;
            my @subs;
            balanced_text($body, \$position, '{', '}', \@subs);
            scan_program($path, $_, $deps, $child_deps, $finite_backend, $parameters, $in_child) for @subs;
            next;
        }
        if ($char eq '`') {
            $position++;
            my $program = '';
            while ($position < length $body) {
                my $part = substr($body, $position++, 1);
                last if $part eq '`';
                if ($part eq '\\' && $position < length($body) && substr($body, $position, 1) =~ /[\$`\\]/) {
                    $part = substr($body, $position++, 1);
                }
                $program .= $part;
            }
            scan_program($path, $program, $deps, $child_deps, $finite_backend, $parameters, $in_child);
            next;
        }
        $position++;
    }
}
my %directive_edges;
sub scan_program {
    my ($path, $body, $deps, $child_deps, $finite_backend, $parameters, $in_child) = @_;
    my ($position, @words, @heredocs, @cases, @pat_depth, @pat_start, $stdin);
    $position = 0;
    while ($position < length $body) {
        pos($body) = $position;
        if ($body =~ /\G(?:[ \t\r]+|\\\n)/gc) { $position = pos($body); next; }
        if ($body =~ /\G(#[^\n]*)/gc) {
            my $comment = $1;
            $position = pos($body);
            if ($comment =~ /^#\s*shellcheck\s+(.*)/) {
                my $directive = $1;
                while ($directive =~ /\bsource=(?:"([^"]+)"|'([^']+)'|([^\s#]+))/g) {
                    my $source = defined $1 ? $1 : defined $2 ? $2 : $3;
                    next if $source eq '' || $source eq '/dev/null';
                    ($in_child ? $child_deps : $deps)->{$source} = 1;
                    $directive_edges{$path}{$source} = 1 unless $in_child;
                }
            }
            $unknown{$path} = 1 if !$in_child && $comment =~ /^#\s*shellcheck\s+.*\bsource-path=/;
            next;
        }
        if (substr($body, $position, 2) eq '[[' || substr($body, $position, 2) eq '((') {
            my $close = substr($body, $position, 2) eq '[[' ? ']]' : '))';
            $position += 2;
            while ($position < length($body) && substr($body, $position, 2) ne $close) {
                if (substr($body, $position, 1) =~ /[\s;&|<>()]/) { $position++; next; }
                my $word = shell_word($body, \$position, $parameters);
                scan_program($path, $_, $deps, $child_deps, $finite_backend, $parameters, $in_child) for @{$word->{subs}};
            }
            $position += 2;
            push @words, {value => 'test'};
            next;
        }
        if (substr($body, $position, 2) !~ /^[<>]\(/ && $body =~ /\G((?:[0-9]+)?(?:<<<|<<-|<<|>>|<&|>&|<>|>|<)|&>)/gc) {
            my $operator = $1;
            $position = pos($body);
            $position++ while substr($body, $position, 1) =~ /[ \t]/;
            my $heredoc = $operator =~ /^(?:[0-9]+)?<<-?$/;
            my $target = shell_word($body, \$position, $parameters, undef, $heredoc);
            scan_program($path, $_, $deps, $child_deps, $finite_backend, $parameters, $in_child) for @{$target->{subs}};
            my $input = $operator =~ /^(?:0)?</;
            $stdin = undef if $input;
            if ($heredoc) {
                my $record = {
                    delimiter => $target->{value},
                    tabs => scalar($operator =~ /<<-/),
                    quoted => scalar($target->{raw} =~ /['"\\]/),
                };
                push @heredocs, $record;
                $stdin = $record if $input;
            }
            next;
        }
        if ($body =~ /\G([\n;(){}|&])/gc) {
            my $separator = $1;
            $position = pos($body);
            if (@cases && $cases[-1] eq 'pattern') {
                if ($separator eq '(') {
                    if ($pat_start[-1]) { $pat_start[-1] = 0; } else { $pat_depth[-1]++; }
                } elsif ($separator eq ')') {
                    if ($pat_depth[-1] > 0) { $pat_depth[-1]--; } else { $cases[-1] = 'body'; }
                }
            } else {
                command_dependencies($path, \@words, $deps, $child_deps, $finite_backend, $stdin, $in_child);
                if (@cases && $separator eq ';' && substr($body, $position, 1) =~ /[;&]/) {
                    $cases[-1] = 'pattern';
                    $pat_depth[-1] = 0;
                    $pat_start[-1] = 1;
                }
            }
            @words = ();
            $stdin = undef;
            if ($separator eq "\n") {
                for my $heredoc (@heredocs) {
                    my $program = '';
                    while ($position < length $body) {
                        my $end = index($body, "\n", $position);
                        $end = length $body if $end < 0;
                        my $line = substr($body, $position, $end - $position);
                        $position = $end < length($body) ? $end + 1 : $end;
                        $line =~ s/^\t+// if $heredoc->{tabs};
                        last if $line eq $heredoc->{delimiter};
                        $program .= "$line\n" if exists $heredoc->{parameters} || !$heredoc->{quoted};
                    }
                    if (!$heredoc->{quoted} && $program =~ /\$\(|\`/) {
                        scan_heredoc_parent_subs($path, $program, $deps, $child_deps, $finite_backend, $parameters, $in_child);
                    }
                    if (exists $heredoc->{parameters}) {
                        my $child_parameters = $heredoc->{quoted} ? $heredoc->{parameters} : $parameters;
                        scan_program($path, $program, $deps, $child_deps, $finite_backend, $child_parameters, 1);
                    }
                }
                @heredocs = ();
            }
            next;
        }
        my $word = shell_word($body, \$position, $parameters);
        scan_program($path, $_, $deps, $child_deps, $finite_backend, $parameters, $in_child) for @{$word->{subs}};
        if (@cases && $cases[-1] eq 'pattern') {
            if ($pat_start[-1] && $word->{raw} eq 'esac') {
                pop @cases;
                pop @pat_depth;
                pop @pat_start;
            } else {
                $pat_start[-1] = 0;
            }
            next;
        }
        if (@cases && $cases[-1] eq 'header') {
            if ($word->{raw} eq 'in') {
                $cases[-1] = 'pattern';
                $pat_depth[-1] = 0;
                $pat_start[-1] = 1;
            }
            next;
        }
        if (!@words && $word->{raw} eq 'case') {
            push @cases, 'header';
            push @pat_depth, 0;
            push @pat_start, 0;
            next;
        }
        if (@cases && $word->{raw} eq 'esac' && !@words) {
            pop @cases;
            pop @pat_depth;
            pop @pat_start;
            next;
        }
        push @words, $word;
    }
    command_dependencies($path, \@words, $deps, $child_deps, $finite_backend, $stdin, $in_child);
}
sub dependencies {
    my ($path) = @_;
    return @{$edges{$path}} if exists $edges{$path};
    my $body = contents($path);
    my (%deps, %child_deps);
    my $finite_backend = identity_path($path) eq 'bin/fm-backend.sh';
    if ($finite_backend) {
        $deps{"bin/backends/$_.sh"} = 1 for qw(tmux herdr zellij orca cmux);
    }
    if (defined $body) {
        scan_program($path, $body, \%deps, \%child_deps, $finite_backend, {}, 0);
    }
    $select_edges{$path} = [sort map { identity_path($_) } keys %child_deps];
    return @{$edges{$path} = [sort map { identity_path($_) } keys %deps]};
}
sub closure {
    my ($path, $seen, $include_child) = @_;
    return if $seen->{$path}++;
    my @direct = dependencies($path);
    closure($_, $seen, $include_child) for @direct;
    if ($include_child) {
        closure($_, $seen, $include_child) for @{$select_edges{$path} || []};
    }
}
if ($mode eq 'select') {
    my $bounded_static = 0;
    if (@args) {
        die "fm-lint-cache: invalid select option: $args[0]\n"
            unless @args == 1 && $args[0] eq '--bounded-static';
        $bounded_static = 1;
    }
    local $/ = "\0";
    my %changed;
    while (<STDIN>) {
        chomp;
        s{^\./}{};
        $changed{$_} = 1 if length $_;
    }
    if ($bounded_static) {
        my $max_callers = 8;
        my %in_inventory = map { $_ => 1 } @inventory;
        my (%selected, %changed_paths, %changed_basenames);
        for my $path (keys %changed) {
            $selected{$path} = 1 if $in_inventory{$path};
            $changed_paths{$path} = 1;
            $changed_basenames{basename($path)} = 1
                if $path =~ m{^(?:bin|bin/backends|tests)/[^/]+\.sh\z};
        }
        if (%changed_paths) {
            my %direct_callers;
            for my $root (@inventory) {
                next if $selected{$root};
                my $dir = dirname($root);
                dependencies($root);
                for my $target (sort keys %{$directive_edges{$root} || {}}) {
                    $target =~ s{^(?:\./)+}{};
                    next if $target eq '' || $target eq '/dev/null';
                    if ($changed_paths{$target}) {
                        $direct_callers{$root} = 1;
                        last;
                    }
                    my $rel = ($dir eq '.' || $dir eq '') ? $target : "$dir/$target";
                    $rel =~ s{/+}{/}g;
                    $rel =~ s{^\./}{};
                    while ($rel =~ s{(?:^|/)(?!\.\.(?:/|$))[^/]+/\.\.(?:/|$)}{/}g) {
                        $rel =~ s{^/}{};
                    }
                    $rel =~ s{/$}{};
                    if ($changed_paths{$rel} || ($target !~ m{/} && $changed_basenames{$target})) {
                        $direct_callers{$root} = 1;
                        last;
                    }
                }
            }
            if (%direct_callers) {
                my %sizes = map { $_ => (-s $_ // 0) } keys %direct_callers;
                my @callers = sort { ($sizes{$a} <=> $sizes{$b}) || ($a cmp $b) } keys %direct_callers;
                splice(@callers, $max_callers) if @callers > $max_callers;
                $selected{$_} = 1 for @callers;
            }
        }
        print "$_\0" for grep { $selected{$_} } @inventory;
        exit 0;
    }
    push @source_candidates, keys %changed;
    my $policy_changed = grep { $changed{$_} } qw(bin/fm-lint.sh bin/fm-lint-cache.pl bin/fm-tools.tsv bin/fm-tools-lib.sh);
    my (%selected, %closures, %static_closures, %inputs);
    for my $path (@inventory) {
        my (%static_seen, %all_seen);
        closure($path, \%static_seen, 0);
        closure($path, \%all_seen, 1);
        $static_closures{$path} = \%static_seen;
        $closures{$path} = \%all_seen;
        $inputs{$_} = 1 for keys %all_seen;
    }
    my $source_changed = grep { $inputs{$_} || /\.sh\z/ } keys %changed;
    for my $path (@inventory) {
        my $seen = $closures{$path};
        my $static_seen = $static_closures{$path};
        $selected{$path} = 1 if $policy_changed || $changed{$path}
            || (grep { $changed{$_} } keys %$seen)
            || ($source_changed && (grep { $unknown{$_} } keys %$static_seen));
    }
    print "$_\0" for grep { $selected{$_} } @inventory;
    exit 0;
}
my $tool = shift @args;
my @execute;
for my $index (0 .. $#args) {
    next unless $args[$index] eq '--';
    my $marker = $index + 2; # The root operand follows the analysis delimiter.
    next unless $marker <= $#args && $args[$marker] eq '--execute';
    @execute = splice @args, $marker;
    shift @execute;
    die "fm-lint-cache: missing execution command\n" unless @execute;
    last;
}
my $path = $args[-1];
die "fm-lint-cache: missing analysis command\n" unless defined $path && defined $tool;
$path = identity_path($path);
sub fingerprint {
    %text = (); %edges = (); %select_edges = (); %unknown = ();
    return undef unless defined contents($tool);
    my %seen;
    closure($path, \%seen, 0);
    return undef if grep { $unknown{$_} } keys %seen;
    my @key_args = map { my $arg = $_; $arg =~ s{^\Q$root\E/}{}; $arg } @args;
    my @parts = ('fm-lint-cache-v1', $^O, @key_args);
    $seen{$_} = 1 for ($tool, 'bin/fm-lint.sh', 'bin/fm-lint-cache.pl');
    for my $name (sort keys %seen) {
        my $body = contents($name);
        push @parts, $name eq $tool ? 'shellcheck-binary' : $name,
            defined $body ? sha256_hex($body) : 'missing';
    }
    return sha256_hex(join "\0", @parts);
}
# Per-invocation sidecars distinguish reused successes from cold analysis and
# account for key-lock queue time outside the analysis watchdog and retry budget.
my $key_wait_ms = 0;
sub duration_outcome {
    my ($outcome) = @_;
    return unless defined $ENV{FM_LINT_CACHE_RESULT_FILE};
    if (open(my $fh, '>', $ENV{FM_LINT_CACHE_RESULT_FILE})) {
        print {$fh} "$outcome\n";
        close $fh;
    } else {
        warn "fm-lint: cannot record cache outcome: $!\n";
    }
    return if $key_wait_ms <= 0;
    if (open(my $fh, '>', "$ENV{FM_LINT_CACHE_RESULT_FILE}.wait")) {
        print {$fh} "$key_wait_ms\n";
        close $fh;
    } else {
        warn "fm-lint: cannot record cache queue time: $!\n";
    }
}
my $key = $cache eq 'off' ? undef : fingerprint();
my ($lock, $passed);
if (defined $key) {
    # An unavailable cache is an optimization failure, not a lint failure.
    require Time::HiRes;
    if (eval { make_path($cache, {mode => 0700}); 1 }
        && open($lock, '>>', "$cache/$key.lock")
        && do {
            my $started = Time::HiRes::time();
            my $got = flock($lock, LOCK_EX);
            my $error = 0 + $!;
            $key_wait_ms = int((Time::HiRes::time() - $started) * 1000);
            $! = $error;
            $got;
        }) {
        $passed = "$cache/$key.passed";
        my $locked_key = fingerprint();
        if (!defined $locked_key || $locked_key ne $key) {
            close $lock;
            undef $key;
        }
        if (defined $key && open(my $fh, '<', $passed)) {
            my $record = <$fh>;
            close $fh;
            if (defined $record && $record eq "$key\n") {
                duration_outcome('cache-hit');
                print STDERR "fm-lint: cache hit $path\n";
                exit 0;
            }
        }
    } else {
        warn "fm-lint: cache unavailable; checking $path\n";
        undef $key;
    }
}
duration_outcome('analyzed');
@execute = ($tool, @args) unless @execute;
# Cache lookup and identical-miss serialization precede slot admission. Forward
# cancellation to the cold runner, retaining the key lock until it is reaped.
my ($child, $caught);
for my $name (qw(HUP INT TERM)) {
    $SIG{$name} = sub { $caught = $name; kill 'TERM', $child if $child; };
}
$child = fork();
die "fm-lint-cache: fork: $!\n" unless defined $child;
if (!$child) {
    exec {$execute[0]} @execute;
    warn "fm-lint-cache: exec $execute[0]: $!\n";
    require POSIX;
    POSIX::_exit(127);
}
kill 'TERM', $child if $caught;
my $reaped;
while (($reaped = waitpid($child, 0)) == -1 && $!{EINTR}) { }
my $status = $reaped == $child ? $? : 127 << 8;
my $rc = ($status & 127) ? 128 + ($status & 127) : $status >> 8;
if ($rc == 0 && defined $key) {
    my $after = fingerprint();
    if (defined $after && $after eq $key && open(my $fh, '>', $passed)) {
        print {$fh} "$key\n";
        close $fh;
    }
}
exit $rc;
