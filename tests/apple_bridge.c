// Compile against the public header and link the actual Rust archive.
// All I/O is confined to synthetic regular files in the temporary build tree.
#include "../include/mpx_client.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static void check_pcm(void) {
    _Alignas(4) static const uint8_t mono[] = {0xaa, 0,128, 0,0, 255,127};
    _Alignas(4) static const uint8_t stereo[] = {
        0xaa, 0,0,128, 255,255,127, 255,255,255, 1,0,0, 0,0,0, 0,0,192
    };
    float left[] = {2,2,2,2,2};
    float right[] = {2,2,2,2,2};
    assert(!mpx_pcm_planar(NULL, 6, 16, 3, left + 1, NULL));
    assert(!mpx_pcm_planar(mono + 1, 6, 16, 3, NULL, NULL));
    assert(!mpx_pcm_planar(mono + 1, 6, 16, 0, left + 1, NULL));
    assert(!mpx_pcm_planar(stereo + 1, 18, 20, 3, left + 1, right + 1));
    assert(!mpx_pcm_planar(stereo + 1, 17, 24, 3, left + 1, right + 1));
    assert(!mpx_pcm_planar(stereo + 1, 18, 24, 3, left + 1, NULL));
    for (int i = 0; i < 5; ++i) assert(left[i] == 2 && right[i] == 2);
    assert(mpx_pcm_planar(mono + 1, 6, 16, 3, left + 1, NULL));
    assert(left[1] == -1 && left[2] == 0 && left[3] == 32767.0f / 32768.0f);
    assert(mpx_pcm_planar(stereo + 1, 18, 24, 3, left + 1, right + 1));
    assert(left[1] == -1 && left[2] == -1.0f / 8388608.0f && left[3] == 0);
    assert(right[1] == 8388607.0f / 8388608.0f && right[2] == 1.0f / 8388608.0f && right[3] == -0.5f);
    assert(left[0] == 2 && left[4] == 2 && right[0] == 2 && right[4] == 2);

    static const uint8_t silence[115201] = {0};
    static float a[19201], b[19201];
    a[19200] = b[19200] = 2;
    assert(!mpx_pcm_planar(silence, 38402, 16, 19201, a, NULL));
    assert(!mpx_pcm_planar(silence, 115201, 24, 19200, a, b));
    assert(mpx_pcm_planar(silence, 115200, 24, 19200, a, b));
    assert(a[19200] == 2 && b[19200] == 2);
}

static void check_queue(void) {
    uint64_t q[32];
    for (size_t i = 0; i < 32; ++i) {
        q[i] = mpx_queue_create();
        assert(q[i] && (!i || q[i] != q[i-1]));
    }
    assert(!mpx_queue_create());
    assert(!mpx_enqueue(q[0], 0));
    uint64_t a = mpx_enqueue(q[0], 77);
    uint64_t b = mpx_enqueue(q[0], 77);
    assert(a && b && a != b && !mpx_current(q[0]));
    assert(mpx_count(q[0]) == 2 && !mpx_count(q[1]));
    assert(!mpx_select(q[1], a) && !mpx_wave_seek(q[0], 0));
    assert(!mpx_occurrence(q[0], UINT64_MAX) && !mpx_move(q[0], a, UINT64_MAX));
    assert(mpx_select(q[0], b) && mpx_move(q[0], b, 0));
    assert(mpx_track_at(q[0], 0) == 77 && !mpx_track_at(q[1], 0));
    assert(!mpx_track_at(q[0], 2) && !mpx_track_at(q[0], UINT64_MAX));
    assert(!mpx_queue_without_copy(q[0], 77, 77)); // All handles in use.
    assert(mpx_current(q[0]) == b && mpx_count(q[0]) == 2);
    assert(mpx_occurrence(q[0], 0) == b && mpx_track(q[0], b) == 77);
    assert(!mpx_remove(q[0], b));
    assert(mpx_advance(q[0]) && mpx_current(q[0]) == a);
    assert(!mpx_advance(q[0]) && !mpx_current(q[0]));
    for (size_t i = 0; i < 32; ++i) mpx_queue_destroy(q[i]);
    mpx_queue_destroy(q[0]);
    uint64_t next = mpx_queue_create();
    assert(next && next != q[0] && !mpx_enqueue(q[0], 99));
    mpx_queue_destroy(next);
}

static void check_copy_removal(void) {
    uint64_t q = mpx_queue_create();
    assert(q && !mpx_queue_without_copy(0, 1, 1));
    assert(!mpx_queue_without_copy(q, 0, 1));
    assert(!mpx_queue_without_copy(q, 1, 0));
    assert(!mpx_queue_without_copy(q, 1, 501));
    assert(!mpx_queue_without_copy(q, UINT64_MAX, 500));
    assert(!mpx_queue_without_copy(q, 2, 1));
    uint64_t a = mpx_enqueue(q, 3);
    uint64_t b = mpx_enqueue(q, 2);
    uint64_t c = mpx_enqueue(q, 3);
    uint64_t d = mpx_enqueue(q, 1);
    uint64_t e = mpx_enqueue(q, 2);
    assert(a && b && c && d && e && mpx_select(q, c));
    assert(!mpx_queue_without_copy(q, 1, 2)); // Existing copy 3 outside catalog.
    uint64_t kept = mpx_queue_without_copy(q, 2, 3);
    uint64_t cleared = mpx_queue_without_copy(q, 3, 3);
    assert(kept && cleared && kept != cleared && kept != q && cleared != q);
    assert(mpx_count(kept) == 3 && mpx_current(kept) == c);
    assert(mpx_occurrence(kept, 0) == a && mpx_occurrence(kept, 1) == c);
    assert(mpx_occurrence(kept, 2) == d && mpx_track(kept, d) == 1);
    assert(mpx_track_at(kept, 0) == 2 && mpx_track_at(kept, 1) == 2);
    assert(mpx_track_at(kept, 2) == 1 && !mpx_track_at(kept, 3));
    assert(mpx_track(kept, a) == 2 && mpx_track(kept, c) == 2);
    assert(!mpx_select(kept, b) && !mpx_select(kept, e));
    assert(mpx_enqueue(kept, 1) == e + 1);
    assert(!mpx_current(cleared) && mpx_count(cleared) == 3);
    assert(!mpx_track(cleared, c) && mpx_track(cleared, b) == 2);
    mpx_queue_destroy(cleared);
    assert(!mpx_queue_without_copy(cleared, 1, 2));
    assert(mpx_current(q) == c && mpx_count(q) == 5);
    assert(mpx_track(q, c) == 3 && mpx_track(q, e) == 2);
    mpx_queue_destroy(q);
    assert(!mpx_track_at(q, 0) && mpx_track_at(kept, 2) == 1);
    assert(!mpx_queue_without_copy(q, 2, 3));
    assert(mpx_advance(kept) && mpx_current(kept) == d);
    mpx_queue_destroy(kept);
}

static mpx_local_copy local_copy(uint64_t track, unsigned label) {
    mpx_local_copy copy = {.track = track, .bytes = 444, .frames = 100};
    char text[37];
    assert(snprintf(text, sizeof text, "00000000-0000-4000-8000-%012X", label) == 36);
    memcpy(copy.uuid, text, sizeof copy.uuid);
    memset(copy.sha256, 'a', sizeof copy.sha256); // Distinct copies of equal bytes.
    return copy;
}

static void reject_restore(const uint8_t *data, uint32_t length,
                           const mpx_local_copy *copies, uint32_t count) {
    uint64_t frame = 123;
    assert(!mpx_playlist_restore(data, length, true, copies, count, &frame));
    assert(frame == 123);
}

static void check_source_playlist(uint8_t *data, uint32_t n, const mpx_local_copy *original) {
    // Reuse the encoded duplicate selection with a different server and
    // same-length library. Map the two original IDs to new local UUIDs.
    assert(n > 19 && data[5] == 1 && data[13] == 5);
    data[5] = 7;
    memcpy(data + 14, "inlet", 5);
    const mpx_playlist_source selected = {
        .server = 7, .revision = 0, .library_len = 5, .playlist_len = 11,
        .library = "inlet", .playlist = "saved-queue",
    };
    mpx_source_copy mapped[2] = {
        {.local = local_copy(2, 20), .id_len = 36},
        {.local = local_copy(4, 21), .id_len = 36},
    };
    memcpy(mapped[0].id, original[1].uuid, 36);
    memcpy(mapped[1].id, original[0].uuid, 36);
    mapped[1].id[36] = 'x'; // Outside the declared ID.
    uint64_t frame = 123;
    uint64_t q = mpx_source_playlist_restore(data, n, true, &selected, mapped, 2, &frame);
    assert(q && frame == 99 && mpx_count(q) == 3);
    assert(mpx_track_at(q, 0) == 4 && mpx_track_at(q, 1) == 2 && mpx_track_at(q, 2) == 2);
    assert(mpx_current(q) == mpx_occurrence(q, 2));
    mpx_queue_destroy(q);

    frame = 123;
    assert(!mpx_source_playlist_restore(data, n, false, &selected, mapped, 2, &frame));
    assert(!mpx_source_playlist_restore(data, n, true, NULL, mapped, 2, &frame));
    assert(!mpx_source_playlist_restore(data, n, true, &selected, NULL, 2, &frame));
    assert(!mpx_source_playlist_restore(data, n, true, &selected, mapped, 2, NULL));
    assert(!mpx_source_playlist_restore(data, n, true, &selected, mapped, 1, &frame));
    assert(frame == 123);
    for (unsigned fault = 0; fault < 13; ++fault) {
        mpx_playlist_source source = selected;
        mpx_source_copy bad[] = {mapped[0], mapped[1]};
        switch (fault) {
        case 0: source.server++; break;
        case 1: source.revision++; break;
        case 2: source.library[0] = 'I'; break;
        case 3: source.playlist[0] = 'S'; break;
        case 4: source.library_len = 0; break;
        case 5: source.playlist_len = 65; break;
        case 6: bad[1].id_len = 65; break;
        case 7: memcpy(bad[1].id, bad[0].id, 36); break;
        case 8: memcpy(bad[1].local.uuid, bad[0].local.uuid, 36); break;
        case 9: bad[1].local.track = bad[0].local.track; break;
        case 10: bad[1].local.bytes += 2; break;
        case 11: bad[1].local.sha256[0] = 'b'; break;
        case 12: bad[0].local.frames = 99; break;
        }
        assert(!mpx_source_playlist_restore(data, n, true, &source, bad, 2, &frame));
        assert(frame == 123);
    }
}

static void check_playlist(void) {
    static uint8_t data[70001], short_output[70000];
    static mpx_local_copy copies[501];
    copies[0] = local_copy(500, 10);
    copies[1] = local_copy(1, 11);
    copies[2] = local_copy(3, 12);
    uint64_t q = mpx_queue_create(), frame = 123;
    assert(q && !mpx_playlist_encode(q, 0, 0, copies, 2, data, 70000));
    uint64_t first = mpx_enqueue(q, 1);
    assert(first && mpx_enqueue(q, 500) && mpx_enqueue(q, 1));
    assert(!mpx_playlist_encode(q, 0, 1, copies, 2, data, 70000));
    uint32_t n = mpx_playlist_encode(q, 0, 0, copies, 2, data, 70000);
    assert(n && n < 70000);
    uint64_t other = mpx_playlist_restore(data, n, true, copies, 2, &frame);
    assert(other && other != q && !mpx_current(other) && !frame);
    mpx_queue_destroy(other);

    // Move the original first occurrence behind the other copy of its track.
    assert(mpx_select(q, first) && mpx_move(q, first, 2));
    assert(!mpx_playlist_encode(q, 0, 0, copies, 2, data, 70000));
    assert(!mpx_playlist_encode(q, mpx_occurrence(q, 1), 99, copies, 2, data, 70000));
    assert(!mpx_playlist_encode(q, first, 100, copies, 2, data, 70000));
    assert(!mpx_playlist_encode(q, first, 99, copies, 2, NULL, 70000));
    assert(!mpx_playlist_encode(q, first, 99, copies, 2, data, 70001));
    assert(!mpx_playlist_encode(q, first, 99, NULL, 2, data, 70000));
    for (uint32_t count = 0; count <= 3; ++count) {
        if (count != 2) assert(!mpx_playlist_encode(q, first, 99, copies, count, data, 70000));
    }
    n = mpx_playlist_encode(q, first, 99, copies, 2, data, 70000);
    assert(n > 19 && n < 70000);
    short_output[0] = 123;
    assert(!mpx_playlist_encode(q, first, 99, copies, 2, short_output, n - 1));
    assert(short_output[0] == 123);
    assert(mpx_playlist_encode(q, first, 99, copies, 2, short_output, n) == n);
    assert(!memcmp(data, short_output, n));
    check_source_playlist(short_output, n, copies);
    mpx_local_copy remapped[] = {copies[1], copies[0]};
    remapped[0].track = 2;
    remapped[1].track = 4;
    other = mpx_playlist_restore(data, n, true, remapped, 2, &frame);
    assert(other && other != q && mpx_count(other) == 3 && frame == 99);
    assert(mpx_track_at(other, 0) == 4 && mpx_track_at(other, 1) == 2);
    assert(mpx_track_at(other, 2) == 2 && mpx_current(other) == mpx_occurrence(other, 2));
    assert(!mpx_advance(other) && !mpx_current(other) && mpx_current(q) == first);
    mpx_queue_destroy(other);
    assert(!mpx_playlist_encode(other, first, 99, copies, 2, data, 70000));
    assert(!mpx_playlist_restore(data, n, false, copies, 2, &frame) && frame == 99);
    assert(!mpx_playlist_restore(data, n, true, copies, 2, NULL));
    reject_restore(NULL, n, copies, 2);
    reject_restore(data, n, NULL, 2);
    reject_restore(data, n, copies, 1);
    reject_restore(data, n, copies, 3);
    reject_restore(data, n, copies, 501);
    reject_restore(data, n - 1, copies, 2);
    reject_restore(data, n + 1, copies, 2);
    reject_restore(data, 70001, copies, 2);
    assert(data[13] == 5 && !memcmp(data + 14, "local", 5));
    data[14] = 'L';
    reject_restore(data, n, copies, 2);
    data[14] = 'l';

    mpx_local_copy bad[] = {copies[0], copies[1]};
    for (unsigned fault = 0; fault < 10; ++fault) {
        bad[1] = copies[1];
        switch (fault) {
        case 0: bad[1].track = 0; break;
        case 1: bad[1].track = 501; break;
        case 2: bad[1].track = bad[0].track; break;
        case 3: memcpy(bad[1].uuid, bad[0].uuid, 36); break;
        case 4: bad[1].uuid[35] = 'b'; break;
        case 5: bad[1].uuid[8] = '0'; break;
        case 6: bad[1].sha256[63] = 'A'; break;
        case 7: bad[1].frames = 99; break;
        case 8: bad[1].frames = 0; break;
        case 9: bad[1].bytes = UINT64_MAX; break;
        }
        assert(!mpx_playlist_encode(q, first, 99, bad, 2, short_output, 70000));
        reject_restore(data, n, bad, 2);
    }
    bad[1] = copies[1];
    bad[1].sha256[63] = 'f';
    reject_restore(data, n, bad, 2);
    bad[1] = copies[1];
    bad[1].bytes += 2;
    reject_restore(data, n, bad, 2);

    // Failed operations must leave all remaining handle slots available.
    uint64_t handles[31];
    for (unsigned i = 0; i < 31; ++i) assert((handles[i] = mpx_queue_create()) != 0);
    reject_restore(data, n, copies, 2);
    for (unsigned i = 0; i < 31; ++i) mpx_queue_destroy(handles[i]);
    mpx_queue_destroy(q);
    q = mpx_queue_create();
    for (unsigned i = 0; i < 500; ++i) {
        copies[i] = local_copy(500 - i, i);
        assert(mpx_enqueue(q, i + 1));
    }
    uint64_t last = mpx_occurrence(q, 499);
    assert(mpx_select(q, last));
    n = mpx_playlist_encode(q, last, 0, copies, 500, data, 70000);
    mpx_queue_destroy(q);
    other = mpx_playlist_restore(data, n, true, copies, 500, &frame);
    assert(n && other && !frame && mpx_count(other) == 500);
    assert(mpx_current(other) == mpx_occurrence(other, 499));
    for (unsigned i = 0; i < 500; ++i) assert(mpx_track_at(other, i) == i + 1);
    mpx_queue_destroy(other);
}

// 200 ms of synthetic stereo PCM24 at 192 kHz, split across two ranges.
enum { PCM = 230400, LENGTH = PCM + 44 };
static const char track[] = "00000000000000000000000000000042";
static const char digest[] = "ad24457dac4dab79e338ad402b77021883be0ceb9904079b59c6d243bc9bc197";
static uint8_t recording[LENGTH] = {
    'R','I','F','F',0x24,0x84,3,0,'W','A','V','E','f','m','t',' ',
    16,0,0,0,1,0,2,0,0,0xee,2,0,0,0x94,0x11,0,6,0,24,0,
    'd','a','t','a',0,0x84,3,0
};
enum failure { NONE, RETIRED, TRUNCATED, WRONG_OFFSET, OVERSIZED };
struct observer {
    unsigned calls;
    unsigned fail_on;
    enum failure failure;
    uint64_t offset;
};

static int32_t exchange(void *context, uint64_t offset, uint32_t count,
                        uint8_t *frame, uint32_t capacity) {
    struct observer *observer = context;
    assert(count && count <= 131072 && offset <= LENGTH - count);
    assert(capacity == 8 + count + 512);
    observer->offset = offset;
    enum failure failure = ++observer->calls == observer->fail_on ? observer->failure : NONE;
    if (failure == RETIRED) return -1;
    if (failure == OVERSIZED) return (int32_t)capacity + 1;
    memcpy(frame, "\0MPX", 4);
    for (unsigned i = 0; i < 4; ++i) frame[7-i] = (uint8_t)(count >> (8*i));
    memcpy(frame + 8, recording + offset, count);
    int n = snprintf((char *)frame + 8 + count, 512,
        "{\"ok\":true,\"result\":{\"mime\":\"audio/wav\",\"offset\":%llu,"
        "\"sha256\":\"%s\",\"size\":%d,\"track\":\"%s\"}}\n",
        (unsigned long long)offset + (failure == WRONG_OFFSET), digest, LENGTH, track);
    assert(n > 0 && n < 512);
    return (int32_t)(8 + count) + n - (failure == TRUNCATED);
}

static void check_stream(void) {
    for (size_t i = 0; i < PCM; ++i) recording[44+i] = (uint8_t)(i % 251);
    struct observer observer = {0};
    mpx_wave_layout layout;
    assert(!mpx_stream_probe(0, "east", track, digest, LENGTH, &observer, exchange, &layout));
    assert(!mpx_stream_probe(1, NULL, track, digest, LENGTH, &observer, exchange, &layout));
    assert(!mpx_stream_probe(1, "east", "bad", digest, LENGTH, &observer, exchange, &layout));
    assert(!mpx_stream_probe(1, "east", track, digest, LENGTH, &observer, NULL, &layout));
    assert(observer.calls == 0);
    observer = (struct observer){.fail_on = 1, .failure = RETIRED};
    assert(!mpx_stream_probe(1, "east", track, digest, LENGTH, &observer, exchange, &layout));
    assert(observer.calls == 1 && !layout.frames);
    observer = (struct observer){0};
    assert(mpx_stream_probe(1, "east", track, digest, LENGTH, &observer, exchange, &layout));
    assert(observer.calls == 1 && observer.offset == 0 && layout.data_start == 44);
    assert(layout.frames == 38400 && layout.rate == 192000 && layout.channels == 2 && layout.bits == 24);

    static uint8_t output[PCM];
    assert(mpx_stream_read(1, "east", track, digest, LENGTH, &observer, exchange, &layout,
                           0, output, PCM) == 38400);
    assert(observer.calls == 3 && observer.offset == 44 + 131072 && !memcmp(output, recording + 44, PCM));
    assert(mpx_stream_read(1, "east", track, digest, LENGTH, &observer, exchange, &layout,
                           38399, output, 13) == 1);
    assert(observer.calls == 4 && observer.offset == LENGTH - 6 && !memcmp(output, recording + LENGTH - 6, 6));
    assert(mpx_stream_read(1, "east", track, digest, LENGTH, &observer, exchange, &layout,
                           38400, output, 6) == 0);
    assert(mpx_stream_read(1, "east", track, digest, LENGTH, &observer, exchange, &layout,
                           UINT64_MAX, output, 6) == -1);
    assert(mpx_stream_read(2, "east", track, digest, LENGTH, &observer, exchange, &layout,
                           0, output, 6) == -1);
    assert(mpx_stream_read(1, "west", track, digest, LENGTH, &observer, exchange, &layout,
                           0, output, 6) == -1);
    mpx_wave_layout invalid = layout;
    invalid.frames = UINT64_MAX;
    assert(mpx_stream_read(1, "east", track, digest, LENGTH, &observer, exchange, &invalid,
                           0, output, 6) == -1);
    assert(observer.calls == 4);
    assert(mpx_stream_read(1, "east", track, digest, LENGTH, &observer, exchange, &layout,
                           0, output, PCM/2) == 19200);
    assert(observer.calls == 5 && observer.offset == 44);
    for (int fault = RETIRED; fault <= OVERSIZED; ++fault) {
        memset(output, 0xff, PCM);
        observer = (struct observer){.fail_on = 2, .failure = (enum failure)fault};
        assert(mpx_stream_read(1, "east", track, digest, LENGTH, &observer, exchange, &layout,
                               0, output, PCM) == -1);
        assert(observer.calls == 2);
        for (size_t i = 0; i < PCM; ++i) assert(!output[i]);
    }
}

// Four original, synthetic verbatim FLAC frames. Keep CRCs and SHA-256
// pinned independently of the decoder. No files or playback devices.
enum { BLOCK = 4096, TOTAL = 4 * BLOCK };
enum flac_fault { CLEAN, MIME, UNKNOWN_LENGTH, CUT, LOST, FINAL_CRC, CANCEL, FLAC_RETIRED };
struct flac_test {
    uint8_t encoded[42 + 4 * 10 + TOTAL * 6];
    const char *sha;
    unsigned size, width, offset, position, callbacks;
    enum flac_fault fault;
};

static uint32_t pattern(unsigned sample, unsigned channel) {
    return sample * 0x4021u + channel * 0x808080u;
}

static void make_flac(struct flac_test *t, unsigned width) {
    static const uint8_t checks[2][4][3] = {
        {{194,138,156}, {197,203,34}, {204,33,148}, {203,147,126}},
        {{150,36,161}, {145,168,1}, {152,134,218}, {159,39,126}}
    };
    t->width = width;
    t->sha = width == 2 ? "c28513fbc89b3db83511bf20ba533748ca7cda38e68fef71aa838d4e8911eb6b"
                        : "94ca871314896ac53a36f114917ea5ee58fc0acaefd9dee84f6c063b42bf13c6";
    uint8_t *p = t->encoded;
    memset(p, 0, 42);
    memcpy(p, "fLaC\x80\0\0\x22\x10\0\x10\0", 12);
    uint64_t info = (UINT64_C(44100) << 44) | (UINT64_C(1) << 41)
                  | ((uint64_t)(width * 8 - 1) << 36) | TOTAL;
    for (unsigned i = 0; i < 8; ++i) p[25-i] = (uint8_t)(info >> (8*i));
    p += 42;
    for (unsigned b = 0; b < 4; ++b) {
        const uint8_t *crc = checks[width - 2][b];
        *p++ = 255; *p++ = 248; *p++ = 201;
        *p++ = width == 2 ? 24 : 28;
        *p++ = (uint8_t)b; *p++ = crc[0];
        for (unsigned c = 0; c < 2; ++c) {
            *p++ = 2;
            for (unsigned i = 0; i < BLOCK; ++i) {
                uint32_t sample = pattern(b * BLOCK + i, c);
                for (unsigned j = width; j; --j) *p++ = (uint8_t)(sample >> (8*(j-1)));
            }
        }
        *p++ = crc[1]; *p++ = crc[2];
    }
    t->size = (unsigned)(p - t->encoded);
    assert(t->size == 82 + TOTAL * 2 * width);
}

static int32_t flac_range(void *context, uint64_t offset, uint32_t count,
                          uint8_t *frame, uint32_t capacity) {
    struct flac_test *t = context;
    assert(offset == t->offset && offset < t->size);
    uint32_t left = t->size - t->offset;
    assert(count == (left < 32768 ? left : 32768) && capacity == count + 520);
    if (t->fault == LOST && offset) return -1;
    memcpy(frame, "\0MPX", 4);
    for (unsigned i = 0; i < 4; ++i) frame[7-i] = (uint8_t)(count >> (8*i));
    memcpy(frame + 8, t->encoded + offset, count);
    t->offset += count;
    if (t->fault == UNKNOWN_LENGTH && offset == 0) frame[8 + 24] = 0;
    if (t->fault == FINAL_CRC && t->offset == t->size) frame[7 + count] ^= 1;
    int n = snprintf((char *)frame + 8 + count, 512,
        "{\"ok\":true,\"result\":{\"mime\":\"audio/%s\",\"offset\":%llu,"
        "\"sha256\":\"%s\",\"size\":%u,\"track\":\"%s\"}}\n",
        t->fault == MIME ? "wav" : "flac", (unsigned long long)offset, t->sha, t->size, track);
    assert(n > 0 && n < 512);
    return (int32_t)(8 + count) + n - (t->fault == CUT);
}

static bool flac_live(void *context) {
    return ((struct flac_test *)context)->fault != FLAC_RETIRED;
}

static bool flac_pcm(void *context, uint64_t frame, const uint8_t *pcm, uint32_t frames) {
    struct flac_test *t = context;
    assert(frame == t->position && frames && frames <= 16384 / (2 * t->width));
    assert(frame + frames <= TOTAL);
    if (!frame) assert(t->offset < t->size); // First PCM before the last range.
    ++t->callbacks;
    if (t->fault == CANCEL) return false;
    for (unsigned i = 0; i < frames; ++i) {
        for (unsigned c = 0; c < 2; ++c) {
            uint32_t sample = pattern(t->position + i, c);
            for (unsigned j = 0; j < t->width; ++j)
                assert(*pcm++ == (uint8_t)(sample >> (8*j)));
        }
    }
    t->position += frames;
    return true;
}

static bool decode_from(struct flac_test *t, const mpx_flac_layout *layout,
                        unsigned start, enum flac_fault fault) {
    t->position = start;
    t->offset = t->callbacks = 0;
    t->fault = fault;
    return mpx_stream_flac_decode(1, "east", track, t->sha, t->size, t, flac_range,
                                  layout, start, flac_live, flac_pcm);
}

static bool preview_from(struct flac_test *t, const mpx_flac_layout *layout,
                         unsigned start, enum flac_fault fault) {
    t->position = start;
    t->offset = t->callbacks = 0;
    t->fault = fault;
    return mpx_preview_flac_decode(t->encoded, t->size, layout, start, t, flac_live, flac_pcm);
}

static void check_preview(unsigned width) {
    static struct flac_test t;
    make_flac(&t, width);
    mpx_flac_layout layout = {.frames = 1};
    assert(!mpx_preview_flac_probe(NULL, 0, &layout) && !layout.frames);
    bool ok = mpx_preview_flac_probe(t.encoded, t.size, &layout);
    if (!mpx_stream_flac_available()) {
        assert(!ok && !layout.frames && !preview_from(&t, &layout, 0, CLEAN) && !t.callbacks);
        return;
    }
    assert(ok && layout.frames == TOTAL && layout.rate == 44100 && !layout.binding.server);
    assert(layout.bits == 8 * width && layout.channels == 2);
    const unsigned starts[] = {0, 1, BLOCK - 1, BLOCK, BLOCK + 1, TOTAL - 1};
    for (unsigned i = 0; i < sizeof starts / sizeof starts[0]; ++i) {
        assert(preview_from(&t, &layout, starts[i], CLEAN));
        assert(t.position == TOTAL && t.callbacks && !t.offset);
    }
    assert(!preview_from(&t, &layout, TOTAL, CLEAN) && !t.callbacks);
    assert(!preview_from(&t, &layout, TOTAL - 1, FLAC_RETIRED) && !t.callbacks);
    assert(!preview_from(&t, &layout, 0, CANCEL) && t.callbacks == 1);
    assert(!decode_from(&t, &layout, 0, CLEAN) && !t.callbacks && !t.offset);
    mpx_flac_layout changed = layout;
    changed.binding.server = 1;
    assert(!preview_from(&t, &changed, 0, CLEAN) && !t.callbacks);
    changed = layout;
    changed.frames--;
    assert(!preview_from(&t, &changed, 0, CLEAN) && !t.callbacks);
    t.size--;
    assert(!preview_from(&t, &layout, 0, CLEAN) && t.position == TOTAL - BLOCK);
    t.encoded[t.size++] ^= 1;
    assert(!preview_from(&t, &layout, 0, CLEAN) && t.position == TOTAL - BLOCK);
}

static void check_flac(unsigned width) {
    static struct flac_test t;
    make_flac(&t, width);
    t.offset = t.callbacks = 0;
    t.fault = CLEAN;
    mpx_flac_layout layout = {.frames = 1};
    bool ok = mpx_stream_flac_probe(1, "east", track, t.sha, t.size, &t, flac_range, &layout);
#ifdef MPX_EXPECT_LOCAL_FLAC
    assert(mpx_stream_flac_available() == (MPX_EXPECT_LOCAL_FLAC != 0));
#endif
    if (!mpx_stream_flac_available()) {
        assert(!ok && !layout.frames && !t.offset);
        assert(!decode_from(&t, &layout, 0, CLEAN) && !t.callbacks && !t.offset);
        return;
    }
    assert(ok && !layout.reserved && layout.rate == 44100 && layout.frames == TOTAL);
    assert(layout.bits == 8 * width && layout.channels == 2 && t.offset == 32768);
    const unsigned starts[] = {0, 1, BLOCK - 1, BLOCK, BLOCK + 1, TOTAL - 1};
    for (unsigned i = 0; i < sizeof starts / sizeof starts[0]; ++i) {
        assert(decode_from(&t, &layout, starts[i], CLEAN));
        assert(t.position == TOTAL && t.offset == t.size && t.callbacks);
    }
    assert(!decode_from(&t, &layout, TOTAL - 1, FLAC_RETIRED) && !t.callbacks && t.offset == 32768);
    assert(!decode_from(&t, &layout, TOTAL, CLEAN) && !t.offset && !t.callbacks);
    mpx_flac_layout wrong = layout;
    wrong.binding.server = 2;
    assert(!decode_from(&t, &wrong, 0, CLEAN) && !t.offset);
    wrong = layout;
    wrong.reserved = 44;
    assert(!decode_from(&t, &wrong, 0, CLEAN) && !t.offset);
    mpx_wave_layout wave;
    _Static_assert(sizeof wave == sizeof layout, "parallel C layouts");
    memcpy(&wave, &layout, sizeof wave);
    uint8_t out[6];
    assert(mpx_stream_read(1, "east", track, t.sha, t.size, &t, flac_range,
                           &wave, 0, out, sizeof out) == -1 && !t.offset);
    wrong = layout;
    wrong.frames--;
    assert(!decode_from(&t, &wrong, 0, CLEAN) && !t.callbacks);
    assert(!decode_from(&t, &layout, 0, MIME) && !t.callbacks);
    assert(!decode_from(&t, &layout, 0, CUT) && !t.callbacks);
    assert(!decode_from(&t, &layout, 0, CANCEL) && t.callbacks == 1 && t.offset == 32768);
    assert(!decode_from(&t, &layout, 0, LOST) && t.position == BLOCK && t.offset == 32768);
    assert(!decode_from(&t, &layout, 0, FINAL_CRC) && t.position == TOTAL - BLOCK);
    t.offset = 0;
    t.fault = UNKNOWN_LENGTH;
    assert(!mpx_stream_flac_probe(1, "east", track, t.sha, t.size, &t, flac_range, &layout));
    assert(!layout.frames);
}

enum chunk_fault { PARTS, EMPTY, TOO_MANY, FINAL_EOF };
struct chunks {
    const uint8_t *input;
    uint32_t length, bound, step, pos, calls;
    enum chunk_fault fault;
};

static int32_t receive_chunk(void *context, uint8_t *chunk, uint32_t capacity) {
    struct chunks *s = context;
    uint32_t remaining = s->bound - s->pos;
    assert(chunk && capacity && capacity == (remaining < 32768 ? remaining : 32768));
    ++s->calls;
    if (s->fault == EMPTY) return 0;
    if (s->fault == TOO_MANY) return (int32_t)capacity + 1;
    if (s->pos == s->length) return -1;
    uint32_t n = s->length - s->pos;
    if (n > capacity) n = capacity;
    if (n > s->step) n = s->step;
    memcpy(chunk, s->input + s->pos, n);
    s->pos += n;
    if (s->fault == FINAL_EOF && s->pos == s->length) return -1;
    return (int32_t)n;
}

static void check_receive(void) {
    enum { PROBE = 65536, CATALOG = 1048576, AUDIO = 131072, BOUND = AUDIO + 520 };
    static uint8_t input[CATALOG], frame[CATALOG];
    static const uint8_t wire[] = {0,'M','P','X',0,0,0,3,0,'\n','\r','{','}','\n'};
    struct chunks s = {.input = wire, .length = sizeof wire, .bound = 523, .step = 1};
    assert(mpx_stream_receive(NULL, receive_chunk, 3, frame, 523) == -1);
    assert(mpx_stream_receive(&s, NULL, 3, frame, 523) == -1);
    assert(mpx_stream_receive(&s, receive_chunk, 3, NULL, 523) == -1);
    assert(mpx_stream_receive(&s, receive_chunk, 3, frame, 522) == -1);
    assert(mpx_stream_receive(&s, receive_chunk, 3, frame, 524) == -1);
    assert(mpx_stream_receive(&s, receive_chunk, AUDIO + 1, frame, BOUND + 1) == -1);
    assert(mpx_stream_receive(&s, receive_chunk, 0, frame, PROBE + 1) == -1);
    assert(!s.calls);

    // All header, opaque payload and trailer boundaries, including bytewise.
    for (uint32_t step = 1; step <= sizeof wire; ++step) {
        s = (struct chunks){.input = wire, .length = sizeof wire, .bound = 523, .step = step};
        assert(mpx_stream_receive(&s, receive_chunk, 3, frame, 523) == (int32_t)sizeof wire);
        assert(!memcmp(frame, wire, sizeof wire) && s.calls == (sizeof wire + step - 1) / step);
    }
    for (int fault = EMPTY; fault <= FINAL_EOF; ++fault) {
        s = (struct chunks){.input = wire, .length = sizeof wire, .bound = 523, .step = 7,
                            .fault = (enum chunk_fault)fault};
        assert(mpx_stream_receive(&s, receive_chunk, 3, frame, 523) == -1);
        assert(s.calls == (fault == FINAL_EOF ? 2u : 1u));
    }
    s = (struct chunks){.input = wire, .length = sizeof wire, .bound = 524, .step = 1};
    assert(mpx_stream_receive(&s, receive_chunk, 4, frame, 524) == -1 && s.calls == 8);
    s = (struct chunks){.input = wire, .length = sizeof wire - 1, .bound = 523, .step = 100};
    assert(mpx_stream_receive(&s, receive_chunk, 3, frame, 523) == -1 && s.calls == 2);
    memcpy(input, wire, sizeof wire);
    input[sizeof wire] = 'x';
    s = (struct chunks){.input = input, .length = sizeof wire + 1, .bound = 523, .step = 100};
    assert(mpx_stream_receive(&s, receive_chunk, 3, frame, 523) == -1 && s.calls == 1);

    // Exact ceilings, including a final 512-byte trailer and short last read.
    memset(input, '\n', BOUND);
    memcpy(input, "\0MPX\0\2\0\0", 8);
    memset(input + 8 + AUDIO, 'x', 511);
    s = (struct chunks){.input = input, .length = BOUND, .bound = BOUND, .step = CATALOG};
    assert(mpx_stream_receive(&s, receive_chunk, AUDIO, frame, BOUND) == BOUND);
    assert(s.calls == 5 && !memcmp(input, frame, BOUND));
    input[BOUND - 1] = 'x';
    s.pos = s.calls = 0;
    assert(mpx_stream_receive(&s, receive_chunk, AUDIO, frame, BOUND) == -1 && s.calls == 5);
    for (uint32_t bound = PROBE; bound <= CATALOG; bound *= 16) {
        memset(input, 'x', bound);
        input[bound - 1] = '\n';
        s = (struct chunks){.input = input, .length = bound, .bound = bound, .step = CATALOG};
        assert(mpx_stream_receive(&s, receive_chunk, 0, frame, bound) == (int32_t)bound);
        assert(s.calls == bound / 32768 && !memcmp(input, frame, bound));
        input[bound - 1] = 'x';
        s.pos = s.calls = 0;
        assert(mpx_stream_receive(&s, receive_chunk, 0, frame, bound) == -1);
        assert(s.calls == bound / 32768);
    }
    const char *bad[] = {" \t\n", "{}\r\n", "{}\n{}\n"};
    for (unsigned i = 0; i < sizeof bad / sizeof bad[0]; ++i) {
        s = (struct chunks){.input = (const uint8_t *)bad[i], .length = (uint32_t)strlen(bad[i]),
                            .bound = PROBE, .step = PROBE};
        assert(mpx_stream_receive(&s, receive_chunk, 0, frame, PROBE) == -1 && s.calls == 1);
    }
}

int main(void) {
    check_receive();
    check_pcm();
    check_queue();
    check_copy_removal();
    check_playlist();
    check_stream();
    check_preview(2);
    check_preview(3);
    check_flac(2);
    check_flac(3);
    static const unsigned char sample[] = {
        'R','I','F','F',40,0,0,0,'W','A','V','E','f','m','t',' ',
        16,0,0,0,1,0,1,0,0x40,0x1f,0,0,0x80,0x3e,0,0,2,0,16,0,
        'd','a','t','a',4,0,0,0,0,128,255,127
    };
    const char *path = "target/apple/bridge-test.wav";
    FILE *file = fopen(path, "wbx");
    assert(file && fwrite(sample, 1, sizeof sample, file) == sizeof sample);
    assert(!fclose(file));
    assert(!mpx_wave_open(NULL) && !mpx_wave_open("."));
    uint64_t wave = mpx_wave_open(path);
    assert(!unlink(path));
    assert(wave && mpx_wave_frames(wave) == 2 && mpx_wave_rate(wave) == 8000);
    assert(mpx_wave_bits(wave) == 16 && mpx_wave_channels(wave) == 1);
    assert(!mpx_enqueue(wave, 99) && !mpx_wave_seek(wave, 3));
    assert(!mpx_queue_without_copy(wave, 1, 1));
    unsigned char data[6] = {1,1,1,1,1,1};
    assert(mpx_wave_read(wave, NULL, 1) == -1);
    assert(mpx_wave_read(wave, data, 1) == -1);
    assert(mpx_wave_read(wave, data, 4) == 2 && !memcmp(data, sample + 44, 4));
    assert(data[4] == 1 && data[5] == 1);
    assert(mpx_wave_read(wave, data, 4) == 0);
    assert(mpx_wave_seek(wave, 1) && mpx_wave_read(wave, data, 4) == 1);
    assert(data[0] == 255 && data[1] == 127);
    mpx_wave_close(wave);
    assert(mpx_wave_read(wave, data, 4) == -1);
    return 0;
}
