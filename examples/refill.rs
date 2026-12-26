//! Deterministic model only. Run `cargo run --offline --locked --example refill`
//! for CSV. Start after prepare on a 4 s stereo WAV with a 56-byte header.
//! Each serialized range takes one fixed delay plus its payload at 100 Mbit/s.
//! Ignore framing, jitter, decoding, dispatch and hardware time. All ranges
//! for a block must arrive before its samples are usable. Ties favor delivery.
//!
//! A gap counts as starvation. To compare whole tracks even after the first
//! missed deadline, the model resumes immediately on delivery. The player
//! currently stops on starvation. The pause column is a separate counterfactual
//! at 550 ms after play, with any pending range charged in full as an upper
//! bound. Discards count unplayed requested PCM only, excluding probe reads.

const MS: u64 = 1_000_000; // nanoseconds
const BLOCK: u64 = 100 * MS;
const QUEUE: usize = 4;
const BLOCKS: usize = 40;
const LINK_MBPS: u64 = 100;
const NS_PER_BYTE: u64 = 8_000 / LINK_MBPS;

#[derive(Default)]
struct Link {
    delay: u64,
    now: u64,
    requests: u64,
    pause: u64,
    committed: u64,
    in_flight: u64,
}

impl Link {
    fn fetch(&mut self, mut bytes: u64, limit: u64) {
        while bytes > 0 {
            let count = bytes.min(limit);
            let start = self.now;
            self.now += self.delay + count * NS_PER_BYTE;
            self.requests += 1;
            // Startup PCM is charged once, after the first four blocks.
            if start < self.pause {
                self.committed += count;
                if self.now > self.pause {
                    self.in_flight = count;
                }
            }
            bytes -= count;
        }
    }
}

struct Policy {
    name: &'static str,
    probe: &'static [u64],
    limit: u64,
    pairs: bool,
}

const BEFORE: Policy = Policy {
    name: "before",
    probe: &[12, 8, 16, 8, 8], // RIFF, fmt chunk and body, JUNK and data headers
    limit: 65_536,
    pairs: false,
};
const CURRENT: Policy = Policy {
    name: "current",
    probe: &[64],
    limit: 131_072,
    pairs: false,
};
const ADAPTIVE: Policy = Policy {
    name: "prospective",
    probe: &[64],
    limit: 262_144,
    pairs: true,
};

struct ResultRow {
    first_play: u64,
    requests: u64,
    gaps: u64,
    gap_time: u64,
    end: u64,
    discard: u64,
    in_flight: u64,
}

fn model(policy: &Policy, hz: u64, bits: u64, delay_ms: u64) -> ResultRow {
    let stride = 2 * bits / 8;
    let bytes = hz / 10 * stride;
    let mut link = Link {
        delay: delay_ms * MS,
        ..Link::default()
    };
    for &size in policy.probe {
        link.fetch(size, policy.limit);
    }
    let batch = if policy.pairs { 2 } else { 1 };
    for _ in 0..QUEUE / batch {
        link.fetch(batch as u64 * bytes, policy.limit);
    }
    let first_play = link.now;
    link.pause = first_play + 550 * MS;
    link.committed = QUEUE as u64 * bytes;
    let mut done = [0; BLOCKS];
    for (i, end) in done[..QUEUE].iter_mut().enumerate() {
        *end = first_play + (i as u64 + 1) * BLOCK;
    }

    // With constant link conditions, estimate whether one block would
    // use the whole refill period. Pair only in that case after startup.
    let pair = policy.pairs && link.delay + bytes * NS_PER_BYTE >= BLOCK;
    let mut gaps = 0;
    let mut gap_time = 0;
    let mut next = QUEUE;
    while next < BLOCKS {
        // Wait for a free scheduled slot before issuing a range. At most
        // one additional block can be held until the following slot opens.
        link.now = link.now.max(done[next - QUEUE]);
        let count = if pair && next + 1 < BLOCKS { 2 } else { 1 };
        link.fetch(bytes * count as u64, policy.limit);
        let gap = link.now.saturating_sub(done[next - 1]);
        if gap > 0 {
            gaps += 1;
            gap_time += gap;
        }
        for _ in 0..count {
            let scheduled = link.now.max(done[next - QUEUE]);
            done[next] = scheduled.max(done[next - 1]) + BLOCK;
            next += 1;
        }
    }

    let played_ns: u64 = done
        .iter()
        .map(|end| link.pause.saturating_sub(end - BLOCK).min(BLOCK))
        .sum();
    let consumed = played_ns * hz / 1_000_000_000 * stride;
    let end = done[BLOCKS - 1];
    assert_eq!(end, first_play + BLOCKS as u64 * BLOCK + gap_time);
    assert!(link.committed >= consumed + link.in_flight);
    ResultRow {
        first_play,
        requests: link.requests,
        gaps,
        gap_time,
        end,
        discard: link.committed - consumed,
        in_flight: link.in_flight,
    }
}

fn main() {
    println!(
        "policy,hz,bits,channels,link_mbps,delay_ms,first_play_ns,requests,gaps,gap_ns,\
         resumed_end_ns,pause_550ms_discard_pcm_bytes,of_which_in_flight_bytes"
    );
    for (hz, bits) in [(44_100, 16), (192_000, 24)] {
        for delay in [0, 20, 50, 80, 120] {
            for policy in [&BEFORE, &CURRENT, &ADAPTIVE] {
                let row = model(policy, hz, bits, delay);
                println!(
                    "{},{hz},{bits},2,{LINK_MBPS},{delay},{},{},{},{},{},{},{}",
                    policy.name,
                    row.first_play,
                    row.requests,
                    row.gaps,
                    row.gap_time,
                    row.end,
                    row.discard,
                    row.in_flight,
                );
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn single_range_refills_hold_at_eighty_ms() {
        let old = model(&BEFORE, 192_000, 24, 80);
        let now = model(&CURRENT, 192_000, 24, 80);
        let pair = model(&ADAPTIVE, 192_000, 24, 80);
        assert_eq!((old.requests, now.requests, pair.requests), (85, 41, 39));
        assert!(old.gaps > 0);
        assert_eq!((now.gaps, pair.gaps), (0, 0));
        assert_eq!(now.first_play - pair.first_play, 160 * MS);
        assert_eq!(now.discard, pair.discard);
    }

    #[test]
    fn costly_round_trips_trade_more_pending_bytes_for_continuity() {
        for (hz, bits, size) in [(44_100, 16, 17_640), (192_000, 24, 115_200)] {
            let now = model(&CURRENT, hz, bits, 120);
            let pair = model(&ADAPTIVE, hz, bits, 120);
            assert!(now.gaps > 0);
            assert_eq!((pair.requests, pair.gaps), (21, 0));
            assert_eq!(pair.in_flight, 2 * size);
            assert_eq!(pair.discard, 4 * size + size / 2);
        }
    }
}
