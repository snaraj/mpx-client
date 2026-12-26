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

int main(void) {
    check_pcm();
    check_queue();
    check_copy_removal();
    check_stream();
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
