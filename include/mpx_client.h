#ifndef MPX_CLIENT_H
#define MPX_CLIENT_H
#include <stdbool.h>
#include <stdint.h>

// Filter one current visit. All inputs are borrowed, disjoint UTF-8, already
// case folded. Table holds three NUL-terminated fields (title, artist, album)
// per row. Supply 1..2112 initialized, exclusive bytes at matches. Results are
// per-row masks (1 title, 2 artist, 4 album). Returns 0 on success. 1 means
// incomplete/invalid regex, 2 too complex, 3 invalid input. Never authorizes.
uint8_t mpx_search_matches(const uint8_t *query, uint32_t query_bytes, bool regex,
                           const uint8_t *table, uint32_t table_bytes,
                           uint8_t *matches, uint32_t rows);

// Handles and IDs are nonzero. Indices are zero based. Calls may block.
// Use from the control or preparation thread. Only mpx_stream_* and
// mpx_preview_flac_decode call back.
uint64_t mpx_queue_create(void);
void mpx_queue_destroy(uint64_t q);
// Snapshot q without any occurrence of track. Use the original one-based
// catalog numbers (1 <= track <= track_count <= 500). Higher track numbers
// shift down by one. Retain occurrence IDs and clear a removed selection.
// Returns 0 on error, otherwise a new handle to destroy independently.
// q is unchanged. Serialize edits with the snapshot and any later swap.
uint64_t mpx_queue_without_copy(uint64_t q, uint64_t track, uint64_t track_count);
uint64_t mpx_enqueue(uint64_t q, uint64_t track);
uint64_t mpx_count(uint64_t q);
uint64_t mpx_occurrence(uint64_t q, uint64_t index);
// One-based track at a zero-based queue index, or 0 on failure.
// Serialize queue edits while pairing this with mpx_occurrence.
uint64_t mpx_track_at(uint64_t q, uint64_t index);
uint64_t mpx_track(uint64_t q, uint64_t occurrence);
uint64_t mpx_current(uint64_t q);
bool mpx_select(uint64_t q, uint64_t occurrence);
bool mpx_move(uint64_t q, uint64_t occurrence, uint64_t to_index);
bool mpx_remove(uint64_t q, uint64_t occurrence);
bool mpx_advance(uint64_t q);

// One local saved queue, independent of listener sessions and grants. Both
// calls borrow all buffers only until return. Pass valid, aligned, disjoint
// storage, immutable inputs and exclusive writable outputs. Serialize edits.
// Supply exactly one verified WAV per distinct queued copy, in any order
// (1..500 copies). Distinct local keys in 1..500 may change across restarts.
// Use the actual file size, decoded frame count and full SHA-256 of each
// stable local copy. UUIDs are uppercase hyphenated ASCII, hashes lowercase
// hex ASCII. Both fields have fixed widths without NUL terminators.
typedef struct {
    uint64_t track, bytes, frames;
    uint8_t uuid[36], sha256[64];
} mpx_local_copy;
// selected must match mpx_current(q). Supply a zero-based frame strictly
// before EOF, or zero if unselected. Returns bytes written (1..70000), or
// zero without changing output. Supply capacity in 1..70000 bytes.
uint32_t mpx_playlist_encode(uint64_t q, uint64_t selected, uint64_t frame,
                             const mpx_local_copy *copies, uint32_t count,
                             uint8_t *output, uint32_t capacity);
// Set verified only after checking all length bytes (1..70000) against
// independently retained evidence for this local save. On success, returns
// a new queue to destroy and sets *frame (zero if unselected). Occurrence IDs
// belong only to that queue. Returns zero without changing *frame on failure.
uint64_t mpx_playlist_restore(const uint8_t *data, uint32_t length, bool verified,
                              const mpx_local_copy *copies, uint32_t count, uint64_t *frame);

// Source playlist backed by independently verified local WAVs. Supply a
// trusted nonzero server key, exact library, playlist ID and revision.
// Initialize all fields. Each length counts 1..64 ASCII letters, digits
// or hyphens. Bytes past each length are ignored.
typedef struct {
    uint64_t server, revision;
    uint8_t library_len, playlist_len, library[64], playlist[64];
} mpx_playlist_source;
typedef struct {
    mpx_local_copy local;
    uint8_t id_len, id[64];
} mpx_source_copy;
// Borrow all inputs for the call only. Apply the local restore buffer,
// evidence and ownership rules above. Supply one mapping per distinct source
// copy (1..500), with distinct local UUIDs and track numbers. Set verified
// only after independently checking the exact record AND the ID-to-UUID
// mapping for this selection. No listener access or automatic playback.
// Returns a new queue and writes the paused frame (0 if unselected), or
// returns zero and leaves *frame unchanged.
uint64_t mpx_source_playlist_restore(const uint8_t *data, uint32_t length, bool verified,
                                     const mpx_playlist_source *source,
                                     const mpx_source_copy *copies, uint32_t count, uint64_t *frame);

// Borrow one immutable ID3 chunk for this call only (up to 4 MiB).
// Returns an inline PNG front picture range, or zero length. Validate the
// image format and dimensions separately before decoding.
typedef struct { uint32_t offset, length; } mpx_cover_span;
mpx_cover_span mpx_wave_front_cover(const uint8_t *tag, uint32_t length);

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

// Receive one authenticated reply on a worker with one request in flight.
// The callback must enforce the deadline and check retirement around I/O.
// Write 1..capacity bytes (capacity <= 32768), returning the number written,
// or -1 on any failure, including EOF coincident with otherwise valid bytes.
// Never retain the chunk pointer, reenter or access frame from the callback.
typedef int32_t (*mpx_receive_chunk)(void *context, uint8_t *chunk, uint32_t capacity);
// Supply a non-null context and exclusive, initialized frame storage for this
// call. With expected_audio=0, capacity must be 65536 (probe) or 1048576
// (catalog), including LF. Otherwise expected_audio is the exact payload
// length (1..131072) and capacity must be expected_audio + 520. Returns one
// framed length including LF, or -1. Discard partial output and retire the
// channel on error. Check schema, request binding and integrity separately.
int32_t mpx_stream_receive(void *context, mpx_receive_chunk receive,
                           uint32_t expected_audio, uint8_t *frame, uint32_t capacity);

// One negotiated observer on a preparation worker. Supply the same immutable
// server, library, track, full digest and byte length on every call. Strings
// are NUL-terminated UTF-8. The callback and all pointers are borrowed only
// until return. No registry, file fallback, transport or automatic retry.
//
// The callback must authenticate and correlate exactly one response to this
// range on this grant, check cancellation before and after I/O, then write
// the complete MPX1 frame within capacity and return its length. Return -1
// on failure or retirement. A trailer alone cannot authenticate the bytes.
// The caller must discard the selection on failure and check the generation
// again before scheduling PCM. Never retain or reenter with borrowed buffers.
typedef int32_t (*mpx_range_exchange)(void *context, uint64_t offset, uint32_t count,
                                      uint8_t *frame, uint32_t capacity);
typedef struct {
    uint64_t server, bytes;
    uint8_t library[64], track[64], sha256[64];
} mpx_wave_binding;
typedef struct {
    uint64_t data_start, frames;
    uint32_t rate;
    uint16_t channels, bits;
    mpx_wave_binding binding;
} mpx_wave_layout;

// Supply exclusive writable storage. Use only a successful, unmodified layout
// for subsequent reads on the same generation. Never persist this structure.
bool mpx_stream_probe(uint64_t server, const char *library, const char *track,
                      const char *sha256, uint64_t bytes, void *context,
                      mpx_range_exchange exchange, mpx_wave_layout *layout);
// Absolute frame position. Exclusive output buffer of 1..1048576 bytes.
// Returns whole frames, 0 at EOF, -1 on failure. Discard output on failure.
int64_t mpx_stream_read(uint64_t server, const char *library, const char *track,
                        const char *sha256, uint64_t bytes, void *context,
                        mpx_range_exchange exchange, const mpx_wave_layout *layout,
                        uint64_t frame, uint8_t *output, uint32_t capacity);

// Optional local decoder. Standard builds return false without invoking
// callbacks. The same observer and range integrity rules above apply.
// Use only on a worker, with aligned layout storage and a live context.
typedef struct {
    uint64_t reserved, frames;
    uint32_t rate;
    uint16_t channels, bits;
    mpx_wave_binding binding;
} mpx_flac_layout;
bool mpx_stream_flac_available(void);
// Probe metadata only. Require stereo 16/24-bit at 8000..192000 Hz and
// a known positive frame count. Compare against the prepared selection.
bool mpx_stream_flac_probe(uint64_t server, const char *library, const char *track,
                           const char *sha256, uint64_t bytes, void *context,
                           mpx_range_exchange exchange, mpx_flac_layout *layout);
// As above. Only during a successful probe, an optional callback can
// borrow one encoded embedded front (at most 2 MiB) for the duration of
// the callback. Copy it if needed. Never reenter the reader or decode in
// the callback. A missing or unsuitable picture does not affect playback.
// The host must validate the image and the active selection before display.
typedef void (*mpx_selected_front)(void *capture, const uint8_t *image, uint32_t length);
bool mpx_stream_flac_probe_front(uint64_t server, const char *library, const char *track,
                                  const char *sha256, uint64_t bytes, void *context,
                                  mpx_range_exchange exchange, mpx_flac_layout *layout,
                                  void *capture, mpx_selected_front front);

// Synchronously accept all frames or return false. frame is the absolute
// source position. pcm holds frames * 2 * (bits / 8) signed interleaved LE
// bytes (at most 16384), borrowed only until return. Never retain it.
// Called for each decoded block including discarded seek prefixes.
typedef bool (*mpx_flac_live)(void *context);
typedef bool (*mpx_flac_consume)(void *context, uint64_t frame,
                                 const uint8_t *pcm, uint32_t frames);
// Use the same unmodified FLAC layout and observer generation. Restart
// decoding at byte zero and discard frames before start_frame (< frames).
// All callbacks must check validity before and after blocking work, enforce
// grant expiry and wake on cancellation. Check again before scheduling and
// through the final drain. False invalidates all queued output. True means
// complete input and PCM acceptance only, never hardware drain or playback.
bool mpx_stream_flac_decode(uint64_t server, const char *library, const char *track,
                            const char *sha256, uint64_t bytes, void *context,
                            mpx_range_exchange exchange, const mpx_flac_layout *layout,
                            uint64_t start_frame, mpx_flac_live live, mpx_flac_consume consume);

// Explicit local preview on a worker. Both calls borrow the same immutable
// file (1..33554432 bytes) until return. The caller owns file identity.
// Probe metadata only into exclusive, aligned, disjoint storage. Local layouts
// have an all-zero binding. A failed probe zeros a valid output layout.
// Standard builds refuse both calls without callbacks.
bool mpx_preview_flac_probe(const uint8_t *bytes, uint32_t length, mpx_flac_layout *layout);
// Pass the unmodified layout and a non-null context. Decode from byte zero,
// emitting only frames from start_frame (< frames). The same synchronous
// PCM rules apply. Check selection and cancellation in both callbacks and
// through drain. On false discard queued output, even after an accepted prefix.
bool mpx_preview_flac_decode(const uint8_t *bytes, uint32_t length,
                             const mpx_flac_layout *layout, uint64_t start_frame,
                             void *context, mpx_flac_live live, mpx_flac_consume consume);

// Convert a complete interleaved block to disjoint writable planes,
// up to 19,200 frames. For mono, supply NULL for right. On false discard
// both outputs. All buffers must be non-overlapping and valid until return.
bool mpx_pcm_planar(const uint8_t *input, uint32_t byte_count, uint16_t bits,
                    uint32_t frames, float *left, float *right);
#endif
