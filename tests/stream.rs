#![cfg(feature = "renderer")]

use mpx_client::contract::{AudioFormat, AudioRange};
use mpx_client::framing::{Framer, Reply};
use mpx_client::playlist::{Prepared, Source};
use mpx_client::renderer::Wave;
use mpx_client::stream::{Channel, RangeReader, Request};
use std::io::{self, Read, Seek, SeekFrom};
use std::num::NonZeroU64;
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

const PCM: u64 = 56;
const BLOCK: usize = 17_640; // 100 ms of 44.1 kHz stereo PCM16
const WAIT: Duration = Duration::from_secs(3);
const FIRST: Prepared<'static> = Prepared {
    source: Source {
        server: NonZeroU64::MIN,
        library: "demo",
    },
    track: "00000000000000000000000000000042",
    sha256: "ea383af3aa474f963c15bdeef2774f079623d1e241e3516f3bb7e7dbd9e1c0d7",
    bytes: PCM + 705_600,
};
const SECOND: Prepared<'static> = Prepared {
    source: Source {
        server: NonZeroU64::new(2).unwrap(),
        ..FIRST.source
    },
    sha256: "ea1d4d476534dd8297121953e12bf37d69380407e2cf54a142678da2bf2d494f",
    ..FIRST
};

#[derive(Default)]
struct Trace {
    requests: Vec<(u64, u32)>,
    verified: usize,
}

struct Fixture {
    detail: Prepared<'static>,
    wav: Vec<u8>,
    trace: Arc<Mutex<Trace>>,
    hold: Option<(mpsc::Sender<()>, mpsc::Receiver<()>)>,
    change: Option<Change>,
}

enum Change {
    Payload,
    Trailer,
}

impl Fixture {
    fn new(detail: Prepared<'static>) -> Self {
        // Only the synthetic server owns the full WAV. The markers distinguish
        // copies with identical track IDs, lengths, formats and silent samples.
        let marker = if detail == FIRST { b"mint" } else { b"plum" };
        let mut wav = b"RIFF".to_vec();
        wav.extend((detail.bytes as u32 - 8).to_le_bytes());
        wav.extend(b"WAVEfmt \x10\0\0\0\x01\0\x02\0");
        wav.extend(44_100u32.to_le_bytes());
        wav.extend(176_400u32.to_le_bytes());
        wav.extend(b"\x04\0\x10\0JUNK\x04\0\0\0");
        wav.extend(marker);
        wav.extend(b"data");
        wav.extend(705_600u32.to_le_bytes());
        assert_eq!(wav.len() as u64, PCM);
        wav.resize(detail.bytes as usize, 0);
        Self {
            detail,
            wav,
            trace: Arc::default(),
            hold: None,
            change: None,
        }
    }
}

impl Channel<'static> for Fixture {
    fn source(&self) -> Source<'static> {
        self.detail.source
    }

    fn exchange(
        &mut self,
        request: Arc<Request<'static>>,
        frame: &mut [u8],
    ) -> io::Result<(Arc<Request<'static>>, usize)> {
        let d = self.detail;
        assert_eq!(request.detail, d);
        let (offset, count) = (request.offset, request.count);
        assert!((1..=65_536).contains(&count));
        self.trace.lock().unwrap().requests.push((offset, count));
        let start = offset as usize;
        let end = 8 + count as usize;
        let mut wire = b"\0MPX".to_vec();
        wire.extend(count.to_be_bytes());
        wire.extend_from_slice(&self.wav[start..start + count as usize]);
        let trailer = format!(
            "{{\"ok\":true,\"result\":{{\"mime\":\"audio/wav\",\"offset\":{offset},\"sha256\":\"{}\",\"size\":{},\"track\":\"{}\"}}}}\n",
            d.sha256, d.bytes, d.track
        );
        wire.extend_from_slice(trailer.as_bytes());
        match self.change {
            Some(Change::Payload) => wire[8] ^= 1,
            Some(Change::Trailer) => wire[end + 2] = b'x',
            None => {}
        }
        let range = AudioRange {
            format: AudioFormat::Wave,
            track: d.track,
            sha256: d.sha256,
            size: d.bytes,
            offset,
            count,
        };
        let mut framer = Framer::new(Reply::Audio(range), frame).unwrap();
        let mut written = 0;
        for chunk in wire.chunks(31) {
            if let Some(reply) = framer.push(chunk, false).unwrap() {
                written = reply.len();
            }
        }
        assert_eq!(written, wire.len());
        if offset == PCM + BLOCK as u64
            && let Some((ready, release)) = self.hold.take()
        {
            ready.send(()).unwrap();
            release.recv_timeout(WAIT * 2).unwrap();
        }
        Ok((request, written))
    }

    fn verify(&self, request: &Request<'static>, payload: &[u8]) -> bool {
        self.trace.lock().unwrap().verified += 1;
        let start = request.offset as usize;
        request.detail == self.detail && payload == &self.wav[start..start + request.count as usize]
    }
}

#[test]
fn complete_framing_still_requires_metadata_and_independent_byte_checks() {
    for (change, checks) in [(Change::Trailer, 0), (Change::Payload, 1)] {
        let mut channel = Fixture::new(FIRST);
        channel.change = Some(change);
        let trace = channel.trace.clone();
        let (mut reader, _) = RangeReader::new(FIRST, channel).unwrap();
        let mut output = [0xaa; 64];
        assert!(reader.read_exact(&mut output).is_err());
        assert!(reader.read_exact(&mut output).is_err());
        assert_eq!(output, [0xaa; 64]);
        let trace = trace.lock().unwrap();
        assert_eq!(trace.requests.len(), 1);
        assert_eq!(trace.verified, checks);
    }
}

#[test]
fn seek_fetches_only_the_requested_audio_through_eof() {
    let channel = Fixture::new(FIRST);
    let trace = channel.trace.clone();
    let (reader, _stop) = RangeReader::new(FIRST, channel).unwrap();
    let mut wave = Wave::open(reader).unwrap();
    assert_eq!(wave.frames(), 176_400);
    let mut block = [0xff; BLOCK];
    assert_eq!(wave.read_frames(&mut block).unwrap(), 4410);
    assert_eq!(block, [0; BLOCK]);
    wave.seek_frame(110_250).unwrap(); // 2.5 s
    for _ in 0..15 {
        block.fill(0xff);
        assert_eq!(wave.read_frames(&mut block).unwrap(), 4410);
        assert_eq!(block, [0; BLOCK]);
    }
    block.fill(0xff);
    assert_eq!(wave.read_frames(&mut block).unwrap(), 0);
    assert_eq!(block, [0xff; BLOCK]);
    let log = trace.lock().unwrap();
    let mut expected = vec![(0, 12), (12, 8), (20, 16), (36, 8), (48, 8)];
    expected.push((PCM, BLOCK as u32));
    expected.extend((0..15).map(|i| (PCM + 441_000 + i * BLOCK as u64, BLOCK as u32)));
    assert_eq!(log.requests, expected);
    assert_eq!(log.verified, expected.len());
}

// The decoder skips JUNK, so read the source marker explicitly.
fn check_marker(reader: &mut (impl Read + Seek), expected: &[u8; 4]) {
    reader.seek(SeekFrom::Start(44)).unwrap();
    let mut marker = [0; 4];
    reader.read_exact(&mut marker).unwrap();
    assert_eq!(&marker, expected);
}

#[test]
fn retirement_discards_a_held_reply_while_another_source_reads_the_same_id() {
    let (ready, held) = mpsc::channel();
    let (release, resume) = mpsc::channel();
    let (done, result) = mpsc::channel();
    let mut first = Fixture::new(FIRST);
    first.hold = Some((ready, resume));
    let (mut reader, stop) = RangeReader::new(FIRST, first).unwrap();
    std::thread::scope(|scope| {
        scope.spawn(move || {
            check_marker(&mut reader, b"mint");
            let mut wave = Wave::open(reader).unwrap();
            let mut block = [0xff; BLOCK];
            assert_eq!(wave.read_frames(&mut block).unwrap(), 4410);
            assert_eq!(block, [0; BLOCK]);
            block.fill(0xff);
            assert!(wave.read_frames(&mut block).is_err());
            assert_eq!(block, [0xff; BLOCK]);
        });
        held.recv_timeout(WAIT).unwrap();
        stop.retire();
        scope.spawn(move || {
            let (mut reader, _stop) = RangeReader::new(SECOND, Fixture::new(SECOND)).unwrap();
            check_marker(&mut reader, b"plum");
            let mut wave = Wave::open(reader).unwrap();
            let mut block = [0xff; BLOCK];
            assert_eq!(wave.read_frames(&mut block).unwrap(), 4410);
            assert_eq!(block, [0; BLOCK]);
            done.send(()).ok();
        });
        let advanced = result.recv_timeout(WAIT);
        release.send(()).ok();
        advanced.expect("second reader waited for the retired reader");
    });
}
