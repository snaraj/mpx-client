#ifndef MPX_CLIENT_H
#define MPX_CLIENT_H
#include <stdbool.h>
#include <stdint.h>

// Handles and IDs are nonzero. Indices are zero based. Calls may block.
// No callbacks into the caller. Use from the control or preparation thread.
uint64_t mpx_queue_create(void);
void mpx_queue_destroy(uint64_t q);
uint64_t mpx_enqueue(uint64_t q, uint64_t track);
uint64_t mpx_count(uint64_t q);
uint64_t mpx_occurrence(uint64_t q, uint64_t index);
uint64_t mpx_track(uint64_t q, uint64_t occurrence);
uint64_t mpx_current(uint64_t q);
bool mpx_select(uint64_t q, uint64_t occurrence);
bool mpx_move(uint64_t q, uint64_t occurrence, uint64_t to_index);
bool mpx_remove(uint64_t q, uint64_t occurrence);
bool mpx_advance(uint64_t q);

// Wave operations serialize on each handle independently. Close waits for
// any operation using the reader. After close, stale handles fail. Close
// cannot interrupt a read already in progress.
// Supply a valid NUL-terminated filesystem path for this call only.
uint64_t mpx_wave_open(const char *path);
void mpx_wave_close(uint64_t w);
uint64_t mpx_wave_frames(uint64_t w);
uint32_t mpx_wave_rate(uint64_t w);
uint16_t mpx_wave_channels(uint64_t w);
uint16_t mpx_wave_bits(uint64_t w);
bool mpx_wave_seek(uint64_t w, uint64_t frame);
// Exclusive writable storage for byte_capacity bytes. Returns frame count,
// 0 at EOF, -1 on failure. The buffer is never retained.
int64_t mpx_wave_read(uint64_t w, uint8_t *data, uint32_t byte_capacity);
#endif
