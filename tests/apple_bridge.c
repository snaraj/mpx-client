// Compile against the public header and link the actual Rust archive.
// All I/O is confined to synthetic regular files in the temporary build tree.
#include "../include/mpx_client.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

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

int main(void) {
    check_queue();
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
