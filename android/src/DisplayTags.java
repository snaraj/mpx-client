package org.example.mpxlocal;

import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;

// Optional display fallback for a single LIST/INFO between the accepted
// 36-byte PCM16 prefix and final data chunk. Never scan samples for strings.
final class DisplayTags {
    private static final int LIMIT = 65_536;
    private static final DisplayTags NONE = new DisplayTags("", "", "");
    final String title, artist, album;

    private DisplayTags(String title, String artist, String album) {
        this.title = title;
        this.artist = artist;
        this.album = album;
    }

    static DisplayTags read(File copy) throws IOException {
        try (RandomAccessFile input = new RandomAccessFile(copy, "r")) {
            long length = input.length();
            if (length < 56) return NONE;
            input.seek(36);
            if (input.readInt() != 0x4c495354) return NONE; // LIST
            int size = Integer.reverseBytes(input.readInt());
            if (size < 4 || size > LIMIT || (size & 1) != 0 || 52L + size >= length) return NONE;
            byte[] payload = new byte[size];
            input.readFully(payload);
            if (input.readInt() != 0x64617461) return NONE; // data
            int data = Integer.reverseBytes(input.readInt());
            if (data <= 0 || (data & 1) != 0 || 52L + size + data != length) return NONE;
            return parse(payload);
        }
    }

    static DisplayTags parse(byte[] payload) {
        if (payload.length < 4 || payload.length > LIMIT) return NONE;
        ByteBuffer input = ByteBuffer.wrap(payload).order(ByteOrder.LITTLE_ENDIAN);
        if (input.getInt() != 0x4f464e49) return NONE; // INFO
        String[] values = {"", "", ""};
        while (input.hasRemaining()) {
            if (input.remaining() < 8) return NONE;
            int key = input.getInt();
            int size = input.getInt();
            if (size < 0 || size > input.remaining()) return NONE;
            int start = input.position();
            int field = key == 0x4d414e49 ? 0  // INAM
                    : key == 0x54524149 ? 1   // IART
                    : key == 0x44525049 ? 2 : -1; // IPRD
            if (field >= 0) {
                if (!values[field].isEmpty() || size < 2 || size > 121
                        || payload[start + size - 1] != 0) return NONE;
                for (int i = start; i < start + size - 1; i++) {
                    if (payload[i] < 32 || payload[i] > 126) return NONE;
                }
                String value = new String(payload, start, size - 1, StandardCharsets.US_ASCII).trim();
                if (value.isEmpty()) return NONE;
                values[field] = value;
            }
            input.position(start + size);
            if ((size & 1) != 0 && (!input.hasRemaining() || input.get() != 0)) return NONE;
        }
        return new DisplayTags(values[0], values[1], values[2]);
    }
}
