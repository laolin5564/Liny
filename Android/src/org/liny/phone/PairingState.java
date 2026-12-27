package org.liny.phone;

import java.io.IOException;
import java.util.function.BooleanSupplier;
import java.util.function.Predicate;

/**
 * All activities and WebView bridges share the paired storage in this process.
 * Each captures the state it opened. A replacement retires that state even when
 * the token is unchanged (migration) or the phone returns to being unpaired.
 */
final class PairingState {
    private static volatile PairingState current = new PairingState();
    private long latest;
    private DraftWriter drafts;

    private PairingState() {}
    static PairingState current() { return current; }
    boolean isCurrent() { return current == this; }

    // A newer connection takes precedence regardless of network completion order.
    synchronized long begin() { return isCurrent() ? ++latest : 0; }

    synchronized DraftWriter drafts(Predicate<String> commit, Runnable warn) {
        if (drafts == null) drafts = new DraftWriter(this, commit, warn);
        return drafts;
    }

    interface Migration {
        // null preserves the current disk value. Empty text explicitly clears it.
        BooleanSupplier prepare(String pending) throws Exception;
    }

    boolean migrate(long attempt, Migration migration) throws Exception {
        DraftWriter writer;
        synchronized (this) {
            if (!isCurrent() || attempt == 0 || attempt != latest) return false;
            writer = drafts;
            // Do not let the first bridge register between this check and save.
            if (writer == null) return save(attempt, migration.prepare(null));
        }
        // Lock order for the final commit is disk -> writer -> pairing.
        // Never wait for the writer while holding the pairing monitor.
        return writer.migrate(attempt, migration);
    }

    synchronized boolean save(long attempt, BooleanSupplier commit) throws IOException {
        if (!isCurrent() || attempt == 0 || attempt != latest) return false;
        if (!commit.getAsBoolean()) throw new IOException("配对信息写入失败。");
        current = new PairingState();
        return true;
    }

    synchronized boolean clear(BooleanSupplier commit) {
        if (!isCurrent() || !commit.getAsBoolean()) return false;
        current = new PairingState();
        return true;
    }

    synchronized boolean writeWork(Runnable apply) {
        if (!isCurrent()) return false;
        apply.run();
        return true;
    }
}
