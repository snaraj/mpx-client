//! cargo run --release --locked --offline --example frame_sink [-- --raw]
//! Hot, repeated stereo block. First = mean time to return from one synchronous
//! write per fresh sink. Steady = repeated writes to one primed sink. Both
//! exclude construction, finish, decoding and device output. Throughput counts
//! logical PCM delivered to a minimal consumer. Both paths have the sink's
//! 32-byte split-frame storage. Only the second adds a reusable 16 KiB buffer.

#[cfg(not(feature = "renderer"))]
fn main() {
    eprintln!("frame_sink requires the renderer feature");
}

#[cfg(feature = "renderer")]
fn main() {
    bench::run(std::env::args().nth(1).as_deref() == Some("--raw"));
}

#[cfg(feature = "renderer")]
mod bench {
    use mpx_client::frame_sink::{Cancel, FrameSink};
    use std::{hint::black_box, io::Write, time::Instant};

    const LIMIT: usize = 16_384;
    const FIRST: usize = 128;
    const STEADY: usize = 1024;
    const PAIRS: usize = 60;

    fn block(bits: u8) -> Vec<u8> {
        let width = usize::from(bits.div_ceil(8));
        let frames = LIMIT / (2 * width);
        let mut bytes = Vec::with_capacity(frames * 2 * width);
        let mut seed = 73_u32;
        for _ in 0..2 * frames {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            let word = (seed as i32) >> (32 - bits);
            bytes.extend_from_slice(&word.to_le_bytes()[..width]);
        }
        bytes
    }

    fn send(sink: &mut impl Write, input: &[u8], scratch: &mut [u8]) {
        let bytes = if scratch.is_empty() {
            input
        } else {
            let dst = &mut scratch[..input.len()];
            dst.copy_from_slice(input);
            &*dst
        };
        sink.write_all(black_box(bytes)).unwrap();
    }

    fn trial(bits: u8, input: &[u8], scratch: &mut [u8]) -> (u128, u128) {
        let frames = (input.len() / (2 * usize::from(bits.div_ceil(8)))) as u64;
        let make = |count| {
            FrameSink::new(2, bits, Some(count), Cancel::default(), |block| {
                black_box(block);
                Ok(())
            })
            .unwrap()
        };
        let mut fresh: Vec<_> = (0..FIRST).map(|_| make(frames)).collect();
        let start = Instant::now();
        for sink in &mut fresh {
            send(sink, black_box(input), scratch);
        }
        let first = start.elapsed().as_nanos();
        for sink in fresh {
            assert_eq!(sink.finish(Ok(())).unwrap(), frames);
        }

        let total = (STEADY as u64 + 1) * frames;
        let mut sink = make(total);
        send(&mut sink, input, scratch);
        let start = Instant::now();
        for _ in 0..STEADY {
            send(&mut sink, black_box(input), scratch);
        }
        let steady = start.elapsed().as_nanos();
        assert!(
            first > 0 && steady > 0,
            "increase batch sizes for this clock"
        );
        assert_eq!(sink.finish(Ok(())).unwrap(), total);
        (first, steady)
    }

    pub fn run(raw: bool) {
        if raw {
            println!("bits,block_bytes,stage_bytes,pair,order,first_{FIRST}_ns,steady_{STEADY}_ns");
        } else {
            println!(
                "bits,block_bytes,stage_bytes,pairs,first_ns_p50,first_ns_p95,steady_ns_p50,steady_ns_p95,steady_MiB_s_p50"
            );
        }
        for bits in [16, 20, 24, 32] {
            let input = block(bits);
            let mut paths = [Vec::new(), vec![0; LIMIT]];
            for scratch in &mut paths {
                let mut output = Vec::new();
                let mut sink = FrameSink::new(2, bits, None, Cancel::default(), |block| {
                    output.extend_from_slice(block);
                    Ok(())
                })
                .unwrap();
                send(&mut sink, &input, scratch);
                sink.finish(Ok(())).unwrap();
                assert_eq!(output, input);
                trial(bits, &input, scratch); // Warm both paths.
            }
            let mut rows = [Vec::with_capacity(PAIRS), Vec::with_capacity(PAIRS)];
            for pair in 0..PAIRS {
                for order in 0..2 {
                    let path = (pair + order) % 2;
                    rows[path].push(trial(bits, &input, &mut paths[path]));
                }
            }
            for (path, samples) in rows.into_iter().enumerate() {
                let label = format!("{bits},{},{}", input.len(), paths[path].len());
                if raw {
                    for (i, (first, steady)) in samples.into_iter().enumerate() {
                        println!("{label},{i},{},{first},{steady}", (i + path) % 2);
                    }
                } else {
                    let (mut first, mut steady): (Vec<_>, Vec<_>) = samples.into_iter().unzip();
                    first.sort_unstable();
                    steady.sort_unstable();
                    // Even sample count, arithmetic median and nearest-rank p95.
                    let median = |s: &[u128]| (s[PAIRS / 2 - 1] + s[PAIRS / 2]) as f64 / 2.0;
                    let p95 = (PAIRS * 95).div_ceil(100) - 1;
                    let ns = median(&steady) / STEADY as f64;
                    let mib_s = |i: usize| {
                        (input.len() * STEADY) as f64 * 1e9 / steady[i] as f64 / 1_048_576.0
                    };
                    println!(
                        "{label},{PAIRS},{:.2},{:.2},{ns:.2},{:.2},{:.2}",
                        median(&first) / FIRST as f64,
                        first[p95] as f64 / FIRST as f64,
                        steady[p95] as f64 / STEADY as f64,
                        (mib_s(PAIRS / 2 - 1) + mib_s(PAIRS / 2)) / 2.0
                    );
                }
            }
        }
    }
}
