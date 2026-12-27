package org.liny.phone;

import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;
import java.util.function.Predicate;

/** One writer per pairing, surviving a reclaimed renderer. Only typing is coalesced. */
final class DraftWriter {
    private static final ScheduledThreadPoolExecutor worker = new ScheduledThreadPoolExecutor(1, task -> {
        Thread thread = new Thread(task, "Liny-Drafts");
        thread.setDaemon(true);
        return thread;
    });
    static { worker.setRemoveOnCancelPolicy(true); }

    // The bridge already escaped the JSON. Keep the two unchanged parts separate
    // until a checkpoint, so typing never copies all the other conversations.
    private static final class Frame {
        final String before, row, after;
        Frame(String before, String row, String after) {
            this.before = before;
            this.row = row;
            this.after = after;
        }
        String json() { return before.isEmpty() ? row : before + row + after; }
    }

    private final PairingState pairing;
    private final Predicate<String> commit;
    private final Runnable warn;
    private final Object disk = new Object();
    private ScheduledFuture<?> timer;
    private long started;
    private Object owner;
    private Frame template, pending;
    private boolean failed;

    DraftWriter(PairingState pairing, Predicate<String> commit, Runnable warn) {
        this.pairing = pairing;
        this.commit = commit;
        this.warn = warn;
    }

    synchronized boolean stage(Object source, String before, String row, String after) {
        if (!pairing.isCurrent() || before == null || row == null || after == null || row.isEmpty()) return false;
        if (before.isEmpty()) {
            if (owner != source || template == null || !after.isEmpty()) return false;
            before = template.before;
            after = template.after;
        }
        owner = source;
        template = pending = new Frame(before, row, after);
        long now = System.nanoTime();
        if (timer == null) started = now;
        // An abrupt kill has no lifecycle callback. Bound the normal scheduling
        // delay during continuous typing, without doing Keystore I/O per key.
        schedule(Math.min(140, Math.max(0, 650 - TimeUnit.NANOSECONDS.toMillis(now - started))));
        return true;
    }

    private void cancelTimer() {
        if (timer != null) timer.cancel(false);
        timer = null;
    }

    private void schedule(long millis) {
        // A keystroke racing onPause must not postpone its immediate flush.
        if (timer != null && timer.getDelay(TimeUnit.NANOSECONDS) <= 0) return;
        cancelTimer();
        timer = worker.schedule(() -> { checkpoint(false); }, millis, TimeUnit.MILLISECONDS);
    }

    synchronized void flushSoon() {
        if (pending != null) schedule(0);
    }

    synchronized void detach(Object source) {
        if (owner == source) {
            owner = null;
            template = null;
        }
        flushSoon();
    }

    synchronized String pendingValue() {
        return pending == null ? null : pending.json();
    }

    boolean migrate(long attempt, PairingState.Migration migration) throws Exception {
        Frame frame;
        synchronized (this) { frame = pending; }
        // Optimistically encrypt outside the locks. A full replacement, deletion
        // or another input can finish here. Never reuse an editor prepared for
        // an older frame, even when the new value has already reached disk.
        BooleanSupplier edit = migration.prepare(frame == null ? null : frame.json());
        synchronized (disk) {
            synchronized (this) {
                if (!pairing.isCurrent()) return false;
                if (frame != pending) edit = migration.prepare(pendingValue());
                if (!pairing.save(attempt, edit)) return false;
                cancelTimer();
                pending = template = null;
                owner = null;
                return true;
            }
        }
    }

    boolean replace(String full) {
        synchronized (disk) {
            Frame frame = new Frame("", full == null ? "" : full, "");
            synchronized (this) {
                if (!pairing.isCurrent()) return false;
                cancelTimer();
                owner = null;
                template = null;
                pending = frame;
            }
            // Commit this exact envelope even if another editor starts typing.
            return persist(frame);
        }
    }

    private boolean persist(Frame frame) {
        boolean ok = commit.test(frame.json());
        synchronized (this) {
            if (ok && pending == frame) pending = null;
            if (!ok && !failed && pairing.isCurrent()) warn.run();
            failed = !ok;
        }
        return ok;
    }

    private boolean checkpoint(boolean lifecycle) {
        synchronized (disk) {
            Frame frame;
            synchronized (this) {
                cancelTimer();
                frame = pending;
            }
            if (frame == null) return true;
            if (!pairing.isCurrent() || !persist(frame)) return false;
            if (!lifecycle) return true;
            // Include an IME commit racing the first write. Take a final barrier
            // instead of chasing a continuously typing second window forever.
            synchronized (this) {
                if (pending == null) return true;
                cancelTimer();
                return pairing.isCurrent() && persist(pending);
            }
        }
    }

    boolean flush() { return checkpoint(true); }
}
