//! cargo run --release --locked --offline --example decoder_reads
//! Time first read and full drain through EOF on a fresh reader. Includes
//! synthetic MPX1 assembly and byte checks, excludes setup, network and decode.
//! Stop bytes are payload requested by first return on this synchronous channel.

#[cfg(not(feature = "renderer"))]
fn main() {
    eprintln!("decoder_reads requires the renderer feature");
}

#[cfg(feature = "renderer")]
fn main() {
    bench::run();
}

#[cfg(feature = "renderer")]
mod bench {
    use mpx_client::contract::AudioFormat;
    use mpx_client::playlist::{Prepared, Source};
    use mpx_client::renderer::Wave;
    use mpx_client::stream::{Channel, RangeReader, Request};
    use std::cell::Cell;
    use std::io::{self, Read, Write};
    use std::num::NonZeroU64;
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    const SIZE: usize = 256 * 1024;
    const DETAIL: Prepared<'static> = Prepared {
        source: Source {
            server: NonZeroU64::MIN,
            library: "demo",
        },
        track: "synthetic-wave",
        // Synthetic metadata. The fixture verifies bytes against the source.
        sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        bytes: SIZE as u64,
    };

    fn wave() -> Vec<u8> {
        let mut bytes = b"RIFF".to_vec();
        bytes.extend((SIZE as u32 - 8).to_le_bytes());
        bytes.extend(b"WAVEfmt \x10\0\0\0\x01\0\x02\0");
        bytes.extend(44_100_u32.to_le_bytes());
        bytes.extend(176_400_u32.to_le_bytes());
        bytes.extend(b"\x04\0\x10\0data");
        bytes.extend((SIZE as u32 - 44).to_le_bytes());
        let mut seed = 73_u32;
        bytes.resize_with(SIZE, || {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            ((seed >> 24) as u8).max(1)
        });
        bytes
    }

    struct Fixture<'a> {
        wav: &'a [u8],
        counts: &'a Cell<(usize, usize)>,
    }

    impl Channel<'static> for Fixture<'_> {
        fn source(&self) -> Source<'static> {
            DETAIL.source
        }

        fn exchange(
            &mut self,
            request: Arc<Request<'static>>,
            mut frame: &mut [u8],
        ) -> io::Result<(Arc<Request<'static>>, usize)> {
            let start = request.offset as usize;
            let count = request.count as usize;
            let (calls, bytes) = self.counts.get();
            self.counts.set((calls + 1, bytes + count));
            let capacity = frame.len();
            frame.write_all(b"\0MPX")?;
            frame.write_all(&request.count.to_be_bytes())?;
            frame.write_all(&self.wav[start..start + count])?;
            writeln!(
                frame,
                r#"{{"ok":true,"result":{{"mime":"audio/wav","offset":{},"sha256":"{}","size":{},"track":"{}"}}}}"#,
                start, DETAIL.sha256, SIZE, DETAIL.track
            )?;
            Ok((request, capacity - frame.len()))
        }

        fn verify(&self, request: &Request<'static>, payload: &[u8]) -> bool {
            let start = request.offset as usize;
            request.detail == DETAIL && payload == &self.wav[start..start + request.count as usize]
        }
    }

    fn input<'a>(channel: Fixture<'a>, sequential: bool) -> RangeReader<'static, Fixture<'a>> {
        let (reader, _) = if sequential {
            RangeReader::sequential(
                DETAIL,
                channel,
                AudioFormat::Wave,
                Instant::now() + Duration::from_secs(60),
            )
        } else {
            RangeReader::new(DETAIL, channel)
        }
        .unwrap();
        reader
    }

    fn header(wav: &[u8], sequential: bool) {
        let counts = Cell::new((0, 0));
        let channel = Fixture {
            wav,
            counts: &counts,
        };
        let mut reader = input(channel, sequential);
        let mut prefix = [0; 12];
        reader.read_exact(&mut prefix).unwrap();
        assert_eq!(prefix, &wav[..12]);
        let (ranges, bytes) = counts.get();
        assert_eq!((ranges, bytes), (1, if sequential { 32_768 } else { 12 }));
        eprintln!("RIFF header sequential={sequential} ranges={ranges} bytes={bytes}");
    }

    // Separately count what a real WAV open, seek to data and first
    // 100 ms of PCM require. Do not include this in raw Read timings.
    fn wave_start(wav: &[u8], sequential: bool) {
        let counts = Cell::new((0, 0));
        let channel = Fixture {
            wav,
            counts: &counts,
        };
        let mut wave = Wave::open(input(channel, sequential)).unwrap();
        let mut pcm = [0; 17_640];
        assert_eq!(wave.read_frames(&mut pcm).unwrap(), 4410);
        assert_eq!(pcm, &wav[44..44 + pcm.len()]);
        let (ranges, bytes) = counts.get();
        assert_eq!(
            (ranges, bytes),
            if sequential { (2, 65_536) } else { (5, 17_684) }
        );
        eprintln!("WAV open + 100 ms sequential={sequential} ranges={ranges} bytes={bytes}");
    }

    pub fn run() {
        let wav = wave();
        header(&wav, false);
        header(&wav, true);
        wave_start(&wav, false);
        wave_start(&wav, true);
        let mut output = vec![0; SIZE + 32_768];
        println!(
            "chunk,pair,order,path,first_bytes,stop_bytes,reads,ranges,total_bytes,first_ns,total_ns"
        );
        for chunk in [1, 17, 1024, 17_640, 32_768] {
            for pair in 0..=40 {
                for order in 0..2 {
                    let counts = Cell::new((0, 0));
                    let channel = Fixture {
                        wav: &wav,
                        counts: &counts,
                    };
                    let sequential = (pair + order) % 2 == 0;
                    let mut reader = input(channel, sequential);
                    output.fill(0);
                    let start = Instant::now();
                    let first = reader.read(&mut output[..chunk]).unwrap();
                    let first_ns = start.elapsed().as_nanos();
                    let stop = counts.get().1;
                    let mut used = first;
                    let mut reads = 1;
                    loop {
                        let n = reader.read(&mut output[used..used + chunk]).unwrap();
                        if n == 0 {
                            break;
                        }
                        used += n;
                        reads += 1;
                    }
                    let total_ns = start.elapsed().as_nanos();
                    let (ranges, bytes) = counts.get();
                    assert_eq!(&output[..used], wav.as_slice());
                    assert_eq!(first, chunk);
                    assert_eq!(stop, if sequential { 32_768 } else { chunk });
                    assert_eq!(bytes, SIZE);
                    assert_eq!(
                        ranges,
                        SIZE.div_ceil(if sequential { 32_768 } else { chunk })
                    );
                    if pair != 0 {
                        let path = if sequential { "sequential" } else { "exact" };
                        println!(
                            "{chunk},{pair},{order},{path},{first},{stop},{reads},{ranges},{bytes},{first_ns},{total_ns}"
                        );
                    }
                }
            }
        }
    }
}
