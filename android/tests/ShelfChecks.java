package org.example.mpxlocal;

import java.io.BufferedInputStream;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.File;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.UUID;

public final class ShelfChecks {
    private static final String[] TITLES = {"Still Water", "Quiet Roads", "Last Light"};

    private static void check(boolean condition) {
        if (!condition) throw new AssertionError();
    }

    private static byte[] saved(Shelf shelf) throws IOException {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        shelf.write(bytes);
        return bytes.toByteArray();
    }

    private static void reject(byte[] data, File root) {
        try {
            Shelf.read(new ByteArrayInputStream(data), root);
            throw new AssertionError("Accepted invalid session");
        } catch (IOException expected) { }
    }

    private static void restore(Shelf shelf, File root) throws IOException {
        Shelf.Entry first = shelf.append(shelf.tracks.get(0));
        Shelf.Entry second = shelf.append(shelf.tracks.get(0));
        check(first != second && shelf.select(second));
        shelf.position = 3500;
        byte[] baseline = saved(shelf);
        check(shelf.move(first, 1));
        Shelf resumed = Shelf.read(new ByteArrayInputStream(baseline), root);
        check(resumed.position == 3500 && resumed.selected == resumed.entries.get(1));
        check(!resumed.remove(resumed.selected) && resumed.remove(resumed.entries.get(0)));
        check(resumed.entries.get(0) == resumed.selected);
        check(resumed.tracks.get(0).matches("still") && resumed.tracks.get(1).matches("quiet")
                && resumed.tracks.get(2).matches("last") && !resumed.tracks.get(2).matches("still"));
        check(resumed.tracks.get(0).matches("inlet") && resumed.tracks.get(1).matches("paper glass")
                && resumed.tracks.get(2).matches("wind") && resumed.tracks.get(2).matches("ridge")
                && !resumed.tracks.get(1).matches("ridge") && !resumed.tracks.get(2).matches("inlet"));
        check(Shelf.clean("   S\u202ek\ny   ").equals("Sky"));
        for (int i = 0; i < baseline.length; i++) reject(Arrays.copyOf(baseline, i), root);
        reject(Arrays.copyOf(baseline, baseline.length + 1), root);
        for (int index : new int[] {0, 4, baseline.length - 12, baseline.length - 8, baseline.length - 4}) {
            byte[] damaged = baseline.clone();
            ByteBuffer.wrap(damaged).putInt(index, Integer.MAX_VALUE);
            reject(damaged, root);
        }
        byte[] noSelection = baseline.clone();
        ByteBuffer.wrap(noSelection).putInt(baseline.length - 8, -1);
        reject(noSelection, root);
        File removed = resumed.tracks.get(0).file(root);
        Files.delete(removed.toPath());
        reject(baseline, root);
        System.out.println("Duplicate resume, title/artist/album matches, missing copy and invalid checkpoints passed.");
    }

    private static void libraryTitles() throws IOException {
        Shelf shelf = new Shelf();
        Shelf.Track solo = new Shelf.Track(UUID.randomUUID(), "Solo", "", "", 44, 44100, 2, 1000, null);
        Shelf.Track first = new Shelf.Track(UUID.randomUUID(), "Quiet", "Inlet", "Fog", 44, 44100, 2, 1000, null);
        Shelf.Track second = new Shelf.Track(UUID.randomUUID(), "Quiet", "Inlet", "Fog", 44, 44100, 2, 1000, null);
        Shelf.Track third = new Shelf.Track(UUID.randomUUID(), "Quiet", "Ridge", "Sun", 44, 44100, 2, 1000, null);
        shelf.tracks.addAll(Arrays.asList(solo, first));
        check(shelf.libraryTitles().get(first).equals("Quiet"));
        shelf.tracks.addAll(Arrays.asList(second, third));
        IdentityHashMap<Shelf.Track, String> titles = shelf.libraryTitles();
        check(titles.get(solo).equals("Solo"));
        check(first.matches("fog") && second.matches("fog") && !third.matches("fog"));
        check(titles.get(first).equals("Quiet, library item 2"));
        check(titles.get(second).equals("Quiet, library item 3"));
        check(!first.matches("ridge") && !second.matches("ridge") && third.matches("ridge"));
        check(titles.get(third).equals("Quiet, library item 4"));
        Shelf.Entry a = shelf.append(second);
        Shelf.Entry b = shelf.append(first);
        Shelf.Entry c = shelf.append(second);
        check(a != c && shelf.select(c) && shelf.move(c, 1));
        check(shelf.selected == c && shelf.entries.equals(Arrays.asList(a, c, b)));
        check(c.track == second && b.track == first && c.track.title.equals("Quiet"));
        System.out.println("Duplicate action titles, filters and queue selection passed.");
    }

    private static void literalTitles(Shelf source, File root) throws IOException {
        Shelf shelf = new Shelf();
        String base = "Quiet, library item 2";
        String[] names = {"Quiet", "Quiet", base, base + ", label 2"};
        for (int i = 0; i < names.length; i++) {
            Shelf.Track wav = source.tracks.get(i % 3);
            shelf.tracks.add(new Shelf.Track(i == 3 ? UUID.randomUUID() : wav.id,
                    names[i], i == 1 ? "Ridge" : "Inlet", "", wav.bytes, wav.rate, wav.channels, wav.duration, null));
            if (i == 2) check(shelf.libraryTitles().get(shelf.tracks.get(1)).equals(base + ", label 2"));
        }
        Shelf.Track target = shelf.tracks.get(1);
        shelf.append(target);
        check(shelf.select(shelf.append(target)));
        shelf.position = 3500;
        File extra = shelf.tracks.get(3).file(root);
        Files.copy(source.tracks.get(0).file(root).toPath(), extra.toPath());
        Shelf restored;
        try {
            restored = Shelf.read(new ByteArrayInputStream(saved(shelf)), root);
        } finally {
            Files.delete(extra.toPath());
        }
        for (Shelf view : Arrays.asList(shelf, restored)) {
            IdentityHashMap<Shelf.Track, String> labels = view.libraryTitles();
            check(labels.get(view.tracks.get(0)).equals("Quiet, library item 1"));
            check(labels.get(view.tracks.get(1)).equals(base + ", label 3"));
            for (int i = 0; i < names.length; i++) {
                Shelf.Track track = view.tracks.get(i);
                check(track.title.equals(names[i]) && track.matches("ridge") == (i == 1));
                check(track.matches("label") == (i == 3));
                if (i >= 2) check(labels.get(track).equals(names[i]));
            }
            check(view.selected == view.entries.get(1) && view.position == 3500);
            check(view.selected.track == view.tracks.get(1) && view.selected.track.id.equals(target.id));
        }
        for (int n = 3; shelf.tracks.size() < Shelf.LIMIT; n++) {
            shelf.tracks.add(new Shelf.Track(UUID.randomUUID(), base + ", label " + n,
                    "", "", 44, 44100, 2, 1000, null));
        }
        IdentityHashMap<Shelf.Track, String> labels = shelf.libraryTitles();
        check(labels.get(target).equals(base + ", label 499"));
        check(new HashSet<>(labels.values()).size() == 500);
        System.out.println("Literal action labels, filtered duplicates, checkpoint and 500 titles passed.");
    }

    private static void delayedActivation(Shelf shelf) {
        Foreground foreground = new Foreground();
        Shelf.Entry first = shelf.append(shelf.tracks.get(0));
        Shelf.Entry second = shelf.append(shelf.tracks.get(0));
        check(shelf.select(first));
        shelf.position = 3500;
        foreground.resumed = true;
        Runnable click = () -> foreground.invoke(() -> shelf.select(second));
        foreground.resumed = false;
        click.run();
        check(shelf.selected == first && shelf.position == 3500);
        foreground.resumed = true;
        click.run();
        check(shelf.selected == second && shelf.position == 0);
        System.out.println("Late row activation ignored after pause. Foreground selection passed.");
    }

    private static void oracle(Shelf shelf) throws IOException {
        IdentityHashMap<Shelf.Entry, Integer> ids = new IdentityHashMap<>();
        DataInputStream in = new DataInputStream(new BufferedInputStream(System.in));
        check(in.readUnsignedShort() == Shelf.LIMIT);
        int steps = in.readUnsignedShort();
        check(steps == 6000);
        for (int step = 0; step < steps; step++) {
            int op = in.readUnsignedShort();
            int from = in.readUnsignedShort();
            int to = in.readUnsignedShort();
            Shelf.Entry row = from < shelf.entries.size() ? shelf.entries.get(from) : null;
            boolean result;
            switch (op) {
                case 0:
                    Shelf.Entry next = shelf.append(shelf.tracks.get(from));
                    if (next != null) ids.put(next, ids.size() + 1);
                    result = next != null;
                    break;
                case 1: result = shelf.select(row); break;
                case 2: result = shelf.move(row, to); break;
                case 3: result = shelf.remove(row); break;
                case 4: result = shelf.advance(); break;
                default: throw new AssertionError();
            }
            check(result == (in.readUnsignedShort() == 1));
            check(in.readUnsignedShort() == (shelf.selected == null ? 0 : ids.get(shelf.selected)));
            check(in.readUnsignedShort() == shelf.entries.size());
            for (Shelf.Entry item : shelf.entries) {
                check(in.readUnsignedShort() == ids.get(item));
                check(in.readUnsignedShort() == shelf.tracks.indexOf(item.track) + 1);
            }
        }
        check(shelf.entries.size() == Shelf.LIMIT && in.read() == -1);
        System.out.println("Matched Rust on " + steps + " local edits, selection and full occurrence order.");
    }

    private static void rejectCopy(File path, byte[] data, long size, long available) throws IOException {
        try {
            WavCopy.save(new ByteArrayInputStream(data), size, available, path);
            throw new AssertionError("Unexpected copy");
        } catch (IOException expected) {
            check(!path.exists());
        }
    }

    private static void empty(DisplayTags tags) {
        check(tags.album.isEmpty() && tags.artist.isEmpty() && tags.title.isEmpty());
    }

    private static void tags(File root, byte[] data) throws IOException {
        // One odd-sized INAM with NUL and padding.
        byte[] good = {'I','N','F','O','I','N','A','M',3,0,0,0,'A','B',0,0};
        check(DisplayTags.parse(good).title.equals("AB"));
        for (int i = 0; i < good.length; i++) empty(DisplayTags.parse(Arrays.copyOf(good, i)));
        for (int index : new int[] {0, 8, 11, 12, 14, 15}) {
            byte[] bad = good.clone();
            bad[index] = -1;
            empty(DisplayTags.parse(bad));
        }
        byte[] repeated = Arrays.copyOf(good, 28);
        System.arraycopy(good, 4, repeated, 16, 12);
        empty(DisplayTags.parse(repeated));
        byte[] large = Arrays.copyOf(good, 134);
        large[8] = 122;
        Arrays.fill(large, 12, 133, (byte) 'q');
        empty(DisplayTags.parse(large));
        empty(DisplayTags.parse(new byte[65_537]));
        File probe = new File(root, "untagged.wav");
        try {
            Files.write(probe.toPath(), Arrays.copyOf(data, 44));
            empty(DisplayTags.read(probe));
            for (int index : new int[] {36, 40, 43, 44}) {
                byte[] damaged = data.clone();
                damaged[index] = -1;
                Files.write(probe.toPath(), damaged);
                empty(DisplayTags.read(probe));
            }
        } finally {
            Files.deleteIfExists(probe.toPath());
        }
        System.out.println("Display tags: three fields, missing, truncated, duplicate, invalid ASCII and limits passed.");
    }

    private static void copies(File root, byte[] data) throws IOException {
        File path = new File(root, "probe.wav");
        try {
            int length = data.length;
            rejectCopy(path, data, length, length - 1);
            rejectCopy(path, data, Shelf.MAX_FILE + 1, Shelf.QUOTA);
            rejectCopy(path, Arrays.copyOf(data, length - 1), length, length);
            rejectCopy(path, Arrays.copyOf(data, length + 1), length, length);
            for (int offset : new int[] {0, 4, 8, 12, 16, 20, 22, 24, 28, 32, 34}) {
                byte[] damaged = data.clone();
                damaged[offset] ^= 0x40;
                rejectCopy(path, damaged, length, length);
            }
            WavCopy.save(new ByteArrayInputStream(data), length, length, path);
            try {
                WavCopy.save(new ByteArrayInputStream(data), length, length, path);
                throw new AssertionError("Existing copy reused");
            } catch (IOException expected) {
                check(Arrays.equals(Files.readAllBytes(path.toPath()), data));
            }
            System.out.println("Quota, partial source, length change, PCM16 prefix and no overwrite passed.");
        } finally {
            Files.deleteIfExists(path.toPath());
        }
    }

    public static void main(String[] args) throws IOException {
        File root = Files.createTempDirectory("mpx-shelf-").toFile().getCanonicalFile();
        Shelf shelf = new Shelf();
        try {
            for (int i = 0; i < 3; i++) {
                byte[] data = Files.readAllBytes(new File(args[0], "Field " + (i + 1) + ".wav").toPath());
                UUID id = UUID.randomUUID();
                WavCopy format = WavCopy.save(new ByteArrayInputStream(data), data.length,
                        Shelf.QUOTA, new File(root, id + ".wav"));
                Shelf.Track track = new Shelf.Track(id, TITLES[i],
                        i == 2 ? "Ridge" : "Paper Glass", i == 2 ? "Wind" : "Inlet",
                        data.length, 44100, i % 2 + 1, (11 + i) * 1000, format.pin());
                shelf.tracks.add(track);
                check(format.channels == track.channels && format.rate == track.rate);
                check(Arrays.equals(data, Files.readAllBytes(track.file(root).toPath())));
                DisplayTags parsed = DisplayTags.read(track.file(root));
                check(parsed.title.equals(track.title));
                check(parsed.artist.equals(track.artist) && parsed.album.equals(track.album));
                if (i == 0) {
                    copies(root, data);
                    tags(root, data);
                }
            }
            libraryTitles();
            literalTitles(shelf, root);
            delayedActivation(shelf.snapshot());
            oracle(shelf.snapshot());
            restore(shelf, root);
        } finally {
            for (Shelf.Track track : shelf.tracks) Files.deleteIfExists(track.file(root).toPath());
            Files.delete(root.toPath());
        }
    }
}
