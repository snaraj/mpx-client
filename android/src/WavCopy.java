package org.example.mpxlocal;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

final class WavCopy {
    final int rate, channels;

    // Fixed-prefix eligibility only. The platform owns container traversal,
    // metadata extraction and audio decoding. Accept standard fmt-first PCM16.
    private WavCopy(byte[] prefix, long length) throws IOException {
        ByteBuffer head = ByteBuffer.wrap(prefix).order(ByteOrder.LITTLE_ENDIAN);
        channels = head.getShort(22);
        rate = head.getInt(24);
        if (head.getInt(0) != 0x46464952 || head.getInt(4) + 8L != length
                || head.getInt(8) != 0x45564157 || head.getInt(12) != 0x20746d66
                || head.getInt(16) != 16 || head.getShort(20) != 1 || head.getShort(34) != 16
                || channels < 1 || channels > 2 || rate < 8000 || rate > 192000
                || head.getShort(32) != channels * 2 || head.getInt(28) != channels * 2 * rate)
            throw new IOException();
    }

    // Destination is a new UUID in app-private storage. Never overwrite a copy.
    static WavCopy save(InputStream input, long length, long available, File file) throws IOException {
        if (length <= 44 || length > Math.min(Shelf.MAX_FILE, available)) throw new IOException();
        byte[] prefix = new byte[36];
        new java.io.DataInputStream(input).readFully(prefix);
        WavCopy format = new WavCopy(prefix, length);
        if (!file.createNewFile()) throw new IOException();
        try (FileOutputStream out = new FileOutputStream(file)) {
            out.write(prefix);
            long remaining = length - prefix.length;
            byte[] buffer = new byte[65536];
            while (remaining > 0) {
                int n = input.read(buffer, 0, (int) Math.min(remaining, buffer.length));
                if (n <= 0) throw new IOException();
                out.write(buffer, 0, n);
                remaining -= n;
            }
            if (input.read() != -1) throw new IOException();
            out.getFD().sync();
        } catch (IOException | RuntimeException failure) {
            if (!file.delete()) throw new IOException();
            throw failure;
        }
        return format;
    }
}
