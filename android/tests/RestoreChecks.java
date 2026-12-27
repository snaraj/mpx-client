package org.example.mpxlocal;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.StandardOpenOption;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.UUID;

// Runs against disposable copies of three generated WAVs only. Every restore
// below starts a new VM and reads the saved checkpoint from disk.
public final class RestoreChecks {
    private static void check(boolean ok) {
        if (!ok) throw new AssertionError();
    }

    private static Shelf.Track copy(Path root, byte[] data) throws Exception {
        UUID id = UUID.randomUUID();
        File dest = root.resolve(id + ".wav").toFile();
        WavCopy format = WavCopy.save(new ByteArrayInputStream(data), data.length, Shelf.QUOTA, dest);
        byte[] pin = format.pin();
        check(Arrays.equals(pin, MessageDigest.getInstance("SHA-256").digest(data)));
        Shelf.Track track = new Shelf.Track(id, "Test", "", "", format.bytes,
                format.rate, format.channels, 11000, pin);
        pin[0] ^= 1;
        check(!Arrays.equals(pin, format.pin()));
        return track;
    }

    private static byte[] encode(Shelf shelf) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        shelf.write(out);
        return out.toByteArray();
    }

    private static void child(Path root, String mode) throws Exception {
        Shelf shelf;
        check(Files.isRegularFile(root.resolve("session")));
        try (InputStream input = Files.newInputStream(root.resolve("session"))) {
            shelf = Shelf.read(input, root.toFile());
        } catch (IOException refused) {
            if ("refuse".equals(mode)) return;
            throw refused;
        }
        if ("refuse".equals(mode)) throw new AssertionError("Unexpected restore");
        check(shelf.position == 10000 && shelf.entries.size() == 5);
        check(shelf.selected == shelf.entries.get(2) && shelf.entries.get(0) != shelf.selected);
        int i = 0;
        for (int index : new int[]{0, 1, 0, 1, 0})
            check(shelf.entries.get(i++).track == shelf.tracks.get(index));
        check(shelf.tracks.size() == 3);
        for (int j = 0; j < 3; j++) {
            boolean legacy = mode.equals("legacy") || (mode.equals("mixed") && j < 2);
            check(shelf.tracks.get(j).legacy() == legacy);
        }
        if (!mode.equals("legacy"))
            check(Arrays.equals(encode(shelf), Files.readAllBytes(root.resolve("session"))));
        check(shelf.move(shelf.selected, 0) && !shelf.remove(shelf.selected) && shelf.position == 10000);
    }

    private static void restore(Path root, String mode) throws Exception {
        String java = Paths.get(System.getProperty("java.home"), "bin", "java").toString();
        Process test = new ProcessBuilder(java, "-Xmx32m", "-cp",
                System.getProperty("java.class.path"), RestoreChecks.class.getName(),
                root.toString(), mode).inheritIO().start();
        check(test.waitFor() == 0);
    }

    private static void changed(Path root, Path path, byte[] original, byte[] bad,
                                String restored) throws Exception {
        byte[] committed = Files.readAllBytes(root.resolve("session"));
        try {
            Files.write(path, bad);
            restore(root, "refuse");
            check(Arrays.equals(bad, Files.readAllBytes(path)));
        } finally {
            Files.write(path, original);
        }
        check(Arrays.equals(committed, Files.readAllBytes(root.resolve("session"))));
        restore(root, restored);
    }

    private static byte[] legacy(Shelf shelf) throws IOException {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        DataOutputStream out = new DataOutputStream(bytes);
        out.writeInt(0x4d505801);
        out.writeInt(shelf.tracks.size());
        for (Shelf.Track t : shelf.tracks) {
            out.writeLong(t.id.getMostSignificantBits());
            out.writeLong(t.id.getLeastSignificantBits());
            out.writeUTF(t.title);
            out.writeUTF(t.artist);
            out.writeUTF(t.album);
            out.writeLong(t.bytes);
            out.writeInt(t.rate);
            out.writeInt(t.channels);
            out.writeInt(t.duration);
        }
        out.writeInt(shelf.entries.size());
        for (Shelf.Entry e : shelf.entries) out.writeInt(shelf.tracks.indexOf(e.track));
        out.writeInt(shelf.entries.indexOf(shelf.selected));
        out.writeInt(shelf.position);
        return bytes.toByteArray();
    }

    public static void main(String[] args) throws Exception {
        Path root = Paths.get(args[0]).toFile().getCanonicalFile().toPath();
        if (args.length == 2) {
            child(root, args[1]);
            return;
        }
        check(args.length == 4);
        Files.createDirectory(root);
        Shelf shelf = new Shelf();
        for (int i = 1; i <= 3; i++) shelf.tracks.add(copy(root, Files.readAllBytes(Paths.get(args[i]))));
        for (int index : new int[]{0, 1, 0, 1, 0}) check(shelf.append(shelf.tracks.get(index)) != null);
        check(shelf.select(shelf.entries.get(2)));
        shelf.position = 10000;
        Path session = root.resolve("session");
        byte[] saved = encode(shelf);
        Files.write(session, saved, StandardOpenOption.CREATE_NEW);
        restore(root, "ok");

        for (Shelf.Track t : shelf.tracks) {
            Path file = t.file(root.toFile()).toPath();
            byte[] original = Files.readAllBytes(file);
            for (int at : new int[]{0, original.length / 2, original.length - 1}) {
                byte[] bad = original.clone();
                bad[at] ^= 1;
                changed(root, file, original, bad, "ok");
            }
        }
        System.out.println("Equal-size changes refused and exact recovery: selected 3, queued 3, unqueued 3.");

        byte[] raw = Files.readAllBytes(Paths.get(args[1]));
        for (int at : new int[]{36, 65536, raw.length - 1}) {
            File temp = root.resolve("partial.wav").toFile();
            try {
                WavCopy.save(new ByteArrayInputStream(raw, 0, at), raw.length, Shelf.QUOTA, temp);
                throw new AssertionError("Short read accepted");
            } catch (IOException expected) {
                check(!temp.exists());
            }
            restore(root, "ok");
        }
        // Attempt a cold restore with the selected file changed during an
        // interrupted import. The previous save must remain authoritative.
        Path selected = shelf.selected.track.file(root.toFile()).toPath();
        byte[] altered = raw.clone();
        altered[raw.length / 2] ^= 1;
        // Uncommitted files represent an interrupted copy and a truncated next
        // checkpoint. This is a host model, not Android AtomicFile recovery.
        Files.write(root.resolve("orphan.wav"), Arrays.copyOf(raw, 65536), StandardOpenOption.CREATE_NEW);
        Files.write(root.resolve("session.new"), Arrays.copyOf(saved, saved.length / 2), StandardOpenOption.CREATE_NEW);
        changed(root, selected, raw, altered, "ok");
        check(Arrays.equals(saved, Files.readAllBytes(session)));
        System.out.println("Three short imports cleaned. Interrupted save rejected changed media, original resumed.");

        int kind = 8 + 16 + 3 * 2 + "Test".length() + 8 + 3 * 4;
        check(saved[kind] == 1);
        for (int i : new int[]{0, 2, 255, 'L'}) {
            byte[] malformed = saved.clone();
            malformed[kind] = (byte) i;
            changed(root, session, saved, malformed, "ok");
        }
        byte[] badPin = saved.clone();
        badPin[kind + 1] ^= 1;
        changed(root, session, saved, badPin, "ok");
        changed(root, session, saved, Arrays.copyOf(saved, kind + 32), "ok");
        changed(root, session, saved, Arrays.copyOf(saved, saved.length + 1), "ok");
        byte[] badVersion = saved.clone();
        ByteBuffer.wrap(badVersion).putInt(0x4d505803);
        changed(root, session, saved, badVersion, "ok");
        byte[] cleared = saved.clone();
        Arrays.fill(cleared, kind, kind + 33, (byte) 0);
        changed(root, session, saved, cleared, "ok");
        System.out.println("Nine invalid checkpoints refused, including a fully cleared verification record.");

        byte[] old = legacy(shelf);
        check(saved.length == old.length + 3 * 33);
        Files.write(session, old);
        restore(root, "legacy");
        Shelf mixed = Shelf.read(new ByteArrayInputStream(old), root.toFile());
        mixed.tracks.set(2, copy(root, Files.readAllBytes(Paths.get(args[3]))));
        byte[] upgraded = encode(mixed);
        Files.write(session, upgraded);
        restore(root, "mixed");
        byte[] padding = upgraded.clone();
        padding[kind + 1] = 1;
        changed(root, session, upgraded, padding, "mixed");
        Path pinned = mixed.tracks.get(2).file(root.toFile()).toPath();
        byte[] original = Files.readAllBytes(pinned);
        byte[] bad = original.clone();
        bad[bad.length / 2] ^= 1;
        changed(root, pinned, original, bad, "mixed");
        System.out.println("V1 all unverified. Mixed V2 kept 2 legacy + 1 pinned, refused nonzero padding and changed import.");
    }
}
