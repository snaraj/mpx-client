package org.example.mpxlocal;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.Locale;
import java.util.UUID;

// Local UI state only. Object identity distinguishes repeated rows during a
// session. The saved selected index distinguishes them after process death.
final class Shelf {
    private static final int LEGACY = 0x4d505801, PINNED = 0x4d505802;
    // Zero-filled storage must never silently convert a digest into a legacy row.
    private static final int LEGACY_ROW = 'L', HASHED_ROW = 1;
    private static final byte[] UNVERIFIED = new byte[32];
    static final int LIMIT = 500;
    static final long MAX_FILE = 512L << 20;
    static final long QUOTA = 2L << 30;
    static final int MAX_SESSION = 2 << 20;

    static final class Track {
        final UUID id;
        final String title, artist, album;
        final long bytes;
        final int rate, channels, duration;
        private final byte[] sha256;

        Track(UUID id, String title, String artist, String album, long bytes,
              int rate, int channels, int duration, byte[] pin) throws IOException {
            if (pin != null && pin.length != 32) throw new IOException();
            sha256 = pin == null ? null : pin.clone();
            if (title.isEmpty() || !title.equals(clean(title)) || !artist.equals(clean(artist))
                    || !album.equals(clean(album)) || bytes < 44 || bytes > MAX_FILE
                    || rate < 8000 || rate > 192000 || channels < 1 || channels > 2
                    || duration < 1 || duration > 36_000_000) throw new IOException();
            this.id = id;
            this.title = title;
            this.artist = artist;
            this.album = album;
            this.bytes = bytes;
            this.rate = rate;
            this.channels = channels;
            this.duration = duration;
        }

        File file(File root) { return new File(root, id + ".wav"); }

        boolean legacy() { return sha256 == null; }

        boolean sharesAlbum(Track copy) {
            return this == copy || (!album.isEmpty() && !artist.isEmpty()
                    && album.equals(copy.album) && artist.equals(copy.artist));
        }

        boolean matches(String lower) {
            return title.toLowerCase(Locale.ROOT).contains(lower)
                || artist.toLowerCase(Locale.ROOT).contains(lower)
                || album.toLowerCase(Locale.ROOT).contains(lower);
        }
    }

    static String clean(String raw) {
        if (raw == null) return "";
        StringBuilder value = new StringBuilder();
        for (int i = 0; i < raw.length() && i < 256 && value.length() < 120;) {
            int cp = raw.codePointAt(i);
            i += Character.charCount(cp);
            if (value.length() + Character.charCount(cp) > 120) break;
            int type = Character.getType(cp);
            if (!Character.isISOControl(cp) && type != Character.FORMAT
                    && type != Character.SURROGATE && type != Character.LINE_SEPARATOR
                    && type != Character.PARAGRAPH_SEPARATOR) value.appendCodePoint(cp);
        }
        return value.toString().trim();
    }

    static final class Entry {
        final Track track;
        private Entry(Track track) { this.track = track; }
    }

    final ArrayList<Track> tracks = new ArrayList<>();
    final ArrayList<Entry> entries = new ArrayList<>();
    Entry selected;
    int position;

    // Compute once on restore or import, before filtering. A repeated title
    // stays qualified even when a search leaves just one matching row.
    IdentityHashMap<Track, String> libraryTitles() {
        HashMap<String, Integer> counts = new HashMap<>();
        for (Track track : tracks) counts.put(track.title, counts.getOrDefault(track.title, 0) + 1);
        IdentityHashMap<Track, String> titles = new IdentityHashMap<>();
        for (int i = 0; i < tracks.size(); i++) {
            Track track = tracks.get(i);
            String title = track.title;
            if (counts.get(title) > 1) {
                // The item number distinguishes generated labels. Reserve all literal titles.
                String base = title + ", library item " + (i + 1);
                title = base;
                for (int suffix = 2; counts.containsKey(title); suffix++) {
                    title = base + ", label " + suffix;
                }
            }
            titles.put(track, title);
        }
        return titles;
    }

    Shelf snapshot() {
        Shelf copy = new Shelf();
        copy.tracks.addAll(tracks);
        copy.entries.addAll(entries);
        copy.selected = selected;
        copy.position = position;
        return copy;
    }

    Entry append(Track track) {
        if (entries.size() >= LIMIT || !tracks.contains(track)) return null;
        Entry entry = new Entry(track);
        entries.add(entry);
        return entry;
    }

    boolean select(Entry entry) {
        if (!entries.contains(entry)) return false;
        selected = entry;
        position = 0;
        return true;
    }

    Entry previous() {
        int index = entries.indexOf(selected);
        return index > 0 ? entries.get(index - 1) : null;
    }

    boolean advance() {
        int next = entries.indexOf(selected) + 1;
        selected = next > 0 && next < entries.size() ? entries.get(next) : null;
        position = 0;
        return selected != null;
    }

    boolean move(Entry entry, int to) {
        if (to < 0 || to >= entries.size() || !entries.remove(entry)) return false;
        entries.add(to, entry);
        return true;
    }

    boolean remove(Entry entry) {
        return selected != entry && entries.remove(entry);
    }

    // Internal, bounded, versioned app checkpoint. No path or provider URI is stored.
    void write(OutputStream stream) throws IOException {
        DataOutputStream out = new DataOutputStream(stream);
        out.writeInt(PINNED);
        out.writeInt(tracks.size());
        for (Track t : tracks) {
            out.writeLong(t.id.getMostSignificantBits());
            out.writeLong(t.id.getLeastSignificantBits());
            out.writeUTF(t.title);
            out.writeUTF(t.artist);
            out.writeUTF(t.album);
            out.writeLong(t.bytes);
            out.writeInt(t.rate);
            out.writeInt(t.channels);
            out.writeInt(t.duration);
            // A legacy row never acquires a pin by resaving the current disk contents.
            out.writeByte(t.legacy() ? LEGACY_ROW : HASHED_ROW);
            out.write(t.legacy() ? UNVERIFIED : t.sha256);
        }
        out.writeInt(entries.size());
        for (Entry entry : entries) out.writeInt(tracks.indexOf(entry.track));
        out.writeInt(entries.indexOf(selected));
        out.writeInt(position);
        out.flush();
    }

    static Shelf read(InputStream stream, File root) throws IOException {
        DataInputStream in = new DataInputStream(stream);
        int version = in.readInt();
        if (version != LEGACY && version != PINNED) throw new IOException();
        Shelf shelf = new Shelf();
        int count = in.readInt();
        if (count < 0 || count > LIMIT) throw new IOException();
        HashSet<UUID> ids = new HashSet<>();
        long remaining = QUOTA;
        for (int i = 0; i < count; i++) {
            UUID id = new UUID(in.readLong(), in.readLong());
            Track track = new Track(id, in.readUTF(), in.readUTF(), in.readUTF(),
                    in.readLong(), in.readInt(), in.readInt(), in.readInt(),
                    version == LEGACY ? null : readPin(in));
            File file = track.file(root);
            remaining -= track.bytes;
            if (remaining < 0 || !ids.add(id) || !file.isFile() || file.length() != track.bytes
                    || !file.getCanonicalFile().equals(file)) throw new IOException();
            shelf.tracks.add(track);
        }
        int rows = in.readInt();
        if (rows < 0 || rows > LIMIT) throw new IOException();
        for (int i = 0; i < rows; i++) {
            int index = in.readInt();
            if (index < 0 || index >= count) throw new IOException();
            shelf.append(shelf.tracks.get(index));
        }
        int index = in.readInt();
        int time = in.readInt();
        if (index < -1 || index >= rows || time < 0 || in.read() != -1) throw new IOException();
        if (index >= 0) {
            shelf.selected = shelf.entries.get(index);
            if (time >= shelf.selected.track.duration) throw new IOException();
        } else if (time != 0) throw new IOException();
        shelf.position = time;
        // Reject malformed sessions and missing files before any full-file reads.
        byte[] scratch = new byte[WavCopy.BUFFER];
        for (Track track : shelf.tracks) {
            if (!track.legacy()) WavCopy.verify(track.file(root), track.bytes, track.sha256, scratch);
        }
        return shelf;
    }

    private static byte[] readPin(DataInputStream in) throws IOException {
        int kind = in.readUnsignedByte();
        byte[] pin = new byte[32];
        in.readFully(pin);
        if (kind == HASHED_ROW) return pin;
        if (kind == LEGACY_ROW && Arrays.equals(pin, UNVERIFIED)) return null;
        throw new IOException();
    }
}
