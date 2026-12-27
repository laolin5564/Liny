package org.liny.phone;

import java.io.IOException;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BooleanSupplier;

/** Synthetic checkpoints. No Android SDK, service, device, or real pairing. */
public final class DraftWriterTest {
    private static void check(boolean ok, String reason) {
        if (!ok) throw new AssertionError(reason);
    }

    private static void migration(String next, boolean staged) throws Exception {
        PairingState state = PairingState.current();
        AtomicReference<String> disk = new AtomicReference<>("P0");
        AtomicBoolean writable = new AtomicBoolean();
        AtomicInteger warnings = new AtomicInteger();
        DraftWriter writer = state.drafts(value -> writable.get() && state.writeWork(() -> disk.set(value)),
            warnings::incrementAndGet);
        check(!writer.replace("P1") && !writer.flush() && warnings.get() == 1, "lost low-space failure");
        long attempt = state.begin();
        try {
            state.migrate(attempt, pending -> () -> false);
            throw new AssertionError("failed migration returned success");
        } catch (IOException expected) {
            check(state.isCurrent() && "P1".equals(writer.pendingValue()), "retry discarded the pending edit");
        }

        AtomicBoolean first = new AtomicBoolean(true);
        check(state.migrate(attempt, pending -> {
            if (first.getAndSet(false)) {
                check("P1".equals(pending), "expected old migration snapshot");
                writable.set(!staged);
                // Pause migration preparation while a separate bridge writes.
                // A reversed lock order or blocking the writer here times out.
                check(CompletableFuture.supplyAsync(() -> staged
                    ? writer.stage(writer, "[", next, "]") : writer.replace(next))
                    .get(3, TimeUnit.SECONDS), "newer edit was refused");
            }
            return () -> {
                if (pending != null) disk.set(pending);
                return true;
            };
        }), "migration failed");
        check((staged ? "[" + next + "]" : next).equals(disk.get()), "P1 replaced P2");
        check(writer.pendingValue() == null && !writer.stage(writer, "[", "late", "]")
            && !writer.replace("late"), "old bridge wrote after migration");
    }

    private static void refusedRemoval() {
        PairingState state = PairingState.current();
        AtomicBoolean writable = new AtomicBoolean();
        AtomicReference<String> disk = new AtomicReference<>("旧稿");
        DraftWriter writer = state.drafts(value -> writable.get() && state.writeWork(() -> disk.set(value)), () -> {});
        check(!writer.replace("末字"), "storage should reject the new draft");
        BooleanSupplier remove = () -> writable.get() && disk.getAndSet(null) != null;
        // A boolean-returning method reference also fits the old Runnable:
        // this regression must catch the discarded failure, not a compile error.
        check(!state.clear(remove::getAsBoolean), "reported removal despite a refused commit");
        check(state.isCurrent() && "旧稿".equals(disk.get()) && "末字".equals(writer.pendingValue()),
            "refused removal retired the original draft writer");
        writable.set(true);
        check(writer.flush() && "末字".equals(disk.get()), "could not save after freeing space");
        check(state.clear(remove::getAsBoolean) && !state.isCurrent() && disk.get() == null,
            "removal did not complete on retry");
        check(!writer.replace("迟到输入") && disk.get() == null, "old writer revived removed data");
    }

    private static void lifecycle() {
        PairingState state = PairingState.current();
        AtomicReference<DraftWriter> bridge = new AtomicReference<>();
        AtomicReference<String> disk = new AtomicReference<>();
        DraftWriter writer = state.drafts(value -> {
            disk.set(value);
            if ("[末zi]".equals(value)) check(bridge.get().stage(bridge, "", "末字", ""), "late IME rejected");
            return true;
        }, () -> { throw new AssertionError("unexpected failure"); });
        bridge.set(writer);
        check(writer.stage(bridge, "[", "末zi", "]"), "initial input");
        check(writer.flush() && "[末字]".equals(disk.get()), "onStop missed final character");
        check(writer.stage(bridge, "", "旧机", "") && state.clear(() -> { disk.set(null); return true; }), "clear");
        check(!writer.replace("旧机") && disk.get() == null, "retired writer repopulated a cleared pairing");
    }

    public static void main(String[] args) throws Exception {
        PairingState legacy = PairingState.current();
        check(legacy.migrate(legacy.begin(), pending -> () -> pending == null), "legacy work must be preserved");
        migration("P2", false);
        migration("", false);
        migration("末字", true);
        lifecycle();
        refusedRemoval();
        System.out.println("DraftWriter passed: migration, deletion, pending input, low space, IME and pairing retirement");
    }
}
