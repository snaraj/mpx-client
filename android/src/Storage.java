package org.example.mpxlocal;

import android.content.ContentResolver;
import android.database.Cursor;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.media.MediaMetadataRetriever;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructStat;
import android.util.AtomicFile;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.util.Arrays;
import java.util.UUID;

// Called on the single storage worker. The file provider never receives a
// writable descriptor or supplies a destination path.
final class Storage {
    private final File root;
    private final AtomicFile session;

    Storage(File folder) throws IOException {
        root = folder.getCanonicalFile();
        if (!root.isDirectory()) throw new IOException();
        session = new AtomicFile(new File(root, "session"));
    }

    Shelf load() throws IOException {
        try (FileInputStream in = session.openRead()) {
            if (in.getChannel().size() > Shelf.MAX_SESSION) throw new IOException();
            return Shelf.read(new BufferedInputStream(in), root);
        } catch (FileNotFoundException absent) {
            if (session.getBaseFile().exists()) throw absent;
            return new Shelf();
        }
    }

    void save(Shelf shelf) throws IOException {
        ByteArrayOutputStream data = new ByteArrayOutputStream();
        shelf.write(data);
        if (data.size() > Shelf.MAX_SESSION) throw new IOException();
        FileOutputStream out = session.startWrite();
        try {
            data.writeTo(out);
            session.finishWrite(out);
        } catch (IOException | RuntimeException failure) {
            session.failWrite(out);
            throw failure;
        }
        try (FileInputStream in = session.openRead()) {
            if (in.getChannel().size() != data.size()) throw new IOException();
            byte[] saved = new byte[data.size()];
            new java.io.DataInputStream(in).readFully(saved);
            if (!Arrays.equals(saved, data.toByteArray())) throw new IOException();
        }
    }

    Shelf.Track copy(ContentResolver resolver, Uri source) throws IOException {
        if (!ContentResolver.SCHEME_CONTENT.equals(source.getScheme())) throw new IOException();
        // Count interrupted imports too, so a failed write cannot bypass quota.
        long available = Shelf.QUOTA;
        File[] files = root.listFiles();
        if (files == null) throw new IOException();
        for (File file : files) if (file.getName().endsWith(".wav")) available -= file.length();
        if (available < 44) throw new IOException();
        UUID id = UUID.randomUUID();
        File copy = new File(root, id + ".wav");
        ParcelFileDescriptor descriptor = resolver.openFileDescriptor(source, "r");
        if (descriptor == null) throw new IOException();
        WavCopy format = null;
        try {
            try (FileInputStream input = new ParcelFileDescriptor.AutoCloseInputStream(descriptor)) {
                StructStat info = Os.fstat(input.getFD());
                if (!OsConstants.S_ISREG(info.st_mode)) throw new IOException();
                format = WavCopy.save(input, info.st_size, available, copy);
            } catch (ErrnoException failure) {
                throw new IOException();
            }
            return inspect(copy, id, format, name(resolver, source));
        } catch (IOException | RuntimeException failure) {
            if (format != null && !copy.delete()) throw new IOException();
            throw failure;
        }
    }

    private static String name(ContentResolver resolver, Uri uri) {
        String[] columns = { OpenableColumns.DISPLAY_NAME };
        try (Cursor row = resolver.query(uri, columns, null, null, null)) {
            if (row != null && row.moveToFirst()) {
                String label = Shelf.clean(row.getString(0));
                if (!label.isEmpty() && !label.contains("/") && !label.contains("\\")) return label;
            }
        } catch (RuntimeException ignored) {
            // Optional display name. Never fall back to a provider URI.
        }
        return "Untitled recording";
    }

    private static Shelf.Track inspect(File copy, UUID id, WavCopy format, String fallback) throws IOException {
        long length = copy.length();
        if (length != format.bytes) throw new IOException();
        int channels = format.channels;
        int rate = format.rate;
        MediaExtractor extractor = new MediaExtractor();
        long duration;
        try (FileInputStream in = new FileInputStream(copy)) {
            extractor.setDataSource(in.getFD());
            if (extractor.getTrackCount() != 1) throw new IOException();
            MediaFormat audio = extractor.getTrackFormat(0);
            if (!"audio/raw".equals(audio.getString(MediaFormat.KEY_MIME))
                    || audio.getInteger(MediaFormat.KEY_CHANNEL_COUNT) != channels
                    || audio.getInteger(MediaFormat.KEY_SAMPLE_RATE) != rate)
                throw new IOException();
            duration = audio.getLong(MediaFormat.KEY_DURATION) / 1000;
            if (duration < 1 || duration > length * 1000 / (rate * channels * 2)) throw new IOException();
            extractor.selectTrack(0);
            if (extractor.getSampleTime() < 0) throw new IOException();
        } finally {
            extractor.release();
        }

        MediaMetadataRetriever tags = new MediaMetadataRetriever();
        try (FileInputStream in = new FileInputStream(copy)) {
            tags.setDataSource(in.getFD());
            String title = Shelf.clean(tags.extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE));
            String artist = Shelf.clean(tags.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ARTIST));
            String album = Shelf.clean(tags.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ALBUM));
            if (title.isEmpty() || artist.isEmpty() || album.isEmpty()) {
                DisplayTags extra = DisplayTags.read(copy);
                if (title.isEmpty()) title = extra.title;
                if (artist.isEmpty()) artist = extra.artist;
                if (album.isEmpty()) album = extra.album;
            }
            return new Shelf.Track(id, title.isEmpty() ? fallback : title, artist, album,
                    length, rate, channels, (int) duration, format.pin());
        } finally {
            tags.release();
        }
    }
}
