//! cargo run --release --locked --offline --example framing
//! Hot synthetic MPX1 replies. Compare Framer::new plus all pushes with
//! copying the same chunks. Excludes allocation, network and payload checks.

use mpx_client::contract::{Attempt, AudioFormat, AudioRange};
use mpx_client::framing::{Framer, Reply};
use std::{hint::black_box, time::Instant};

fn reply(range: AudioRange<'_>) -> Vec<u8> {
    let mut wire = b"\0MPX".to_vec();
    wire.extend(range.count.to_be_bytes());
    wire.extend((0..range.count).map(|i| i as u8)); // Includes LF, CR and NUL.
    wire.extend_from_slice(
        format!(
            "{{\"ok\":true,\"result\":{{\"mime\":\"audio/wav\",\"offset\":{},\"sha256\":\"{}\",\"size\":{},\"track\":\"{}\"}}}}\n",
            range.offset, range.sha256, range.size, range.track
        )
        .as_bytes(),
    );
    let payload = range
        .read(b"{\"ok\":true,\"result\":\"MPX1\"}\n", |_, id| {
            Attempt::Frame(id, &wire)
        })
        .unwrap();
    assert_eq!(payload, &wire[8..8 + range.count as usize]);
    wire
}

fn receive(range: AudioRange<'_>, wire: &[u8], dst: &mut [u8], chunk: usize, frame: bool) -> usize {
    let mut used = 0;
    if frame {
        let mut framer = Framer::new(Reply::Audio(range), dst).unwrap();
        for part in wire.chunks(chunk) {
            if let Some(result) = framer.push(black_box(part), false).unwrap() {
                used = result.len();
            }
        }
    } else {
        for part in wire.chunks(chunk) {
            let bytes = black_box(part);
            dst[used..used + bytes.len()].copy_from_slice(bytes);
            used += bytes.len();
        }
    }
    used
}

fn main() {
    println!("payload_bytes,wire_bytes,chunk_bytes,pair,order,path,iterations,batch_ns");
    for count in [17_640_u32, 115_200] {
        let range = AudioRange {
            format: AudioFormat::Wave,
            track: "synthetic-track",
            sha256: &"a".repeat(64), // Synthetic metadata only.
            size: 44 + 40 * u64::from(count),
            offset: 44,
            count,
        };
        let wire = reply(range);
        let mut dst = vec![0; 8 + count as usize + 512];
        for chunk in [16_384, 1024, 1] {
            let bytes: usize = if chunk == 1 { 256 << 10 } else { 8 << 20 };
            let iterations = bytes.div_ceil(wire.len());
            for pair in 0..=40 {
                for order in 0..2 {
                    let frame = (pair + order) % 2 == 0;
                    let path = if frame { "framer" } else { "copy" };
                    dst.fill(0xff);
                    let mut used = 0;
                    let start = Instant::now();
                    for _ in 0..iterations {
                        used = receive(black_box(range), &wire, &mut dst, chunk, frame);
                        black_box(&dst[..used]);
                    }
                    let ns = start.elapsed().as_nanos();
                    assert_eq!(&dst[..used], wire);
                    if pair != 0 {
                        // Discard one warm-up pair.
                        println!(
                            "{count},{},{chunk},{pair},{order},{path},{iterations},{ns}",
                            wire.len()
                        );
                    }
                }
            }
        }
    }
}
