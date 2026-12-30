use super::*;
use crate::playlist::Prepared;
use crate::renderer::Format;
use crate::stream::resume::host::Codec;
use crate::stream::resume::session::{self, End, Endpoint, Receipt};
use crate::stream::resume::{Error, Selection};
use std::num::NonZeroU64;
use std::rc::Rc;
use std::time::Duration;

const HASH: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

fn selection(bytes: usize) -> Selection<'static> {
    Selection {
        device: NonZeroU64::MIN,
        session: 1,
        publication: HASH,
        version: HASH,
        detail: Prepared {
            source: Source {
                server: NonZeroU64::MIN,
                library: "demo",
            },
            track: "copy",
            sha256: HASH,
            bytes: bytes as u64,
        },
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Fault {
    None,
    OldData,
    OldLoss,
    Denied,
    Eof,
    Empty,
    Header,
    Source,
    Grant,
    Cancel,
    CancelFinal,
    CancelVerify,
    Interruption,
    ChangedTrailer,
    ChangedPayload,
}

#[derive(Default)]
struct Trace {
    pending: Cell<Option<Receipt>>,
    freezes: Cell<usize>,
    reads: Cell<usize>,
    checks: Cell<usize>,
    max: Cell<u32>,
}

struct Peer<'m> {
    media: &'m [u8],
    format: AudioFormat,
    grant: Grant<'static>,
    source: Source<'static>,
    fault: Fault,
    stop: Stop,
    trace: Rc<Trace>,
    request: Option<Arc<Request<'static>>>,
    old: Option<Arc<Request<'static>>>,
    header: [u8; 8],
    trailer: String,
    cursor: usize,
    step: usize,
    until: Option<Instant>,
}

impl<'m> Peer<'m> {
    fn new(media: &'m [u8], format: AudioFormat, fault: Fault, stop: &Stop) -> Self {
        let selection = selection(media.len());
        Self {
            media,
            format,
            grant: Grant {
                selection,
                serial: NonZeroU64::MIN,
                deadline: Instant::now() + Duration::from_secs(60),
            },
            source: selection.detail.source,
            fault,
            stop: stop.clone(),
            trace: Rc::default(),
            request: None,
            old: None,
            header: *b"\0MPX\0\0\0\0",
            trailer: String::new(),
            cursor: 0,
            step: 3,
            until: None,
        }
    }

    fn read(self) -> Reader<'static, Self> {
        let format = self.format;
        let stop = self.stop.clone();
        Reader::new(self, format, &stop)
    }
}

impl Transport<'static> for Peer<'_> {
    fn grant(&self) -> Grant<'static> {
        self.grant
    }

    fn source(&self) -> Source<'static> {
        self.source
    }

    fn begin(&mut self, r: Arc<Request<'static>>, until: Instant) -> Result<(), Failure> {
        assert!(until <= self.grant.deadline);
        self.until = Some(until);
        self.cursor = 0;
        self.trace.max.set(self.trace.max.get().max(r.count));
        self.header[4..].copy_from_slice(&r.count.to_be_bytes());
        if self.fault == Fault::Header {
            self.header[0] = 1;
        }
        let mime = match self.format {
            AudioFormat::Wave => "wav",
            AudioFormat::Flac => "flac",
        };
        let size = self.media.len() + usize::from(self.fault == Fault::ChangedTrailer);
        let offset = r.offset;
        self.trailer = format!(
            "{{\"ok\":true,\"result\":{{\"mime\":\"audio/{mime}\",\"offset\":{offset},\"sha256\":\"{HASH}\",\"size\":{size},\"track\":\"copy\"}}}}\n"
        );
        self.old = Some(Arc::new(Request {
            detail: r.detail,
            offset,
            count: r.count,
        }));
        self.request = Some(r);
        Ok(())
    }

    fn next(&mut self, limit: usize, until: Instant) -> Part<'_, 'static> {
        assert_eq!(Some(until), self.until);
        self.trace.reads.set(self.trace.reads.get() + 1);
        let r = self.request.as_ref().unwrap();
        let pos = self.cursor;
        let payload_end = 8 + r.count as usize;
        assert_eq!(limit, payload_end + 512 - pos);
        if pos > 0 {
            match self.fault {
                Fault::OldLoss => return Part::Lost(self.old.as_ref().unwrap()),
                Fault::Empty => return Part::Data(r, &[], false),
                Fault::Denied => return Part::Denied,
                Fault::Interruption if r.offset > 44 && pos > 8 => return Part::Lost(r),
                _ => {}
            }
        } else {
            match self.fault {
                Fault::Cancel => self.stop.revoke(),
                Fault::Source => self.source.library = "other",
                Fault::Grant => self.grant.selection.session = 2,
                _ => {}
            }
        }
        let start = r.offset as usize;
        let bytes = if pos < 8 {
            &self.header[pos..]
        } else if pos < payload_end {
            &self.media[start + pos - 8..start + r.count as usize]
        } else {
            &self.trailer.as_bytes()[pos - payload_end..]
        };
        let part = &bytes[..bytes.len().min(self.step)];
        self.cursor += part.len();
        let last = self.cursor == payload_end + self.trailer.len();
        if last && self.fault == Fault::CancelFinal {
            self.stop.revoke();
        }
        if last && self.fault == Fault::OldData {
            return Part::Data(self.old.as_ref().unwrap(), part, false);
        }
        if pos == 8 && self.fault == Fault::ChangedPayload {
            return Part::Data(r, &[0; 64], false);
        }
        Part::Data(r, part, last && self.fault == Fault::Eof)
    }

    fn verify(&self, r: &Request<'static>, data: &[u8]) -> bool {
        self.trace.checks.set(self.trace.checks.get() + 1);
        if self.fault == Fault::CancelVerify {
            self.stop.revoke();
        }
        let start = r.offset as usize;
        data == &self.media[start..start + r.count as usize]
    }

    fn freeze(&mut self, until: Instant) -> bool {
        assert_eq!(Some(until), self.until);
        self.trace.freezes.set(self.trace.freezes.get() + 1);
        let receipt = self.trace.pending.take().unwrap();
        receipt.report(1_400, 44_100).unwrap();
        self.trace.pending.set(Some(receipt));
        true
    }
}

fn request(detail: Prepared<'static>, count: u32) -> Arc<Request<'static>> {
    Arc::new(Request {
        detail,
        count,
        offset: 0,
    })
}

#[test]
fn one_byte_reads_and_full_ranges_round_trip() {
    let media: Vec<u8> = (0..MAX_BYTES).map(|n| n as u8).collect();
    for (format, count, step) in [
        (AudioFormat::Wave, MAX_BYTES, 8192),
        (AudioFormat::Flac, LIMIT, 4096),
        (AudioFormat::Wave, 255, 1),
        (AudioFormat::Flac, 255, 1),
    ] {
        let stop = Stop(Arc::default());
        let mut peer = Peer::new(&media, format, Fault::None, &stop);
        peer.step = step;
        let mut reader = peer.read();
        let grant = reader.grant();
        let mut frame = vec![0; count + 520];
        for _ in 0..2 {
            let r = request(grant.selection.detail, count as u32);
            let (origin, n) = reader
                .exchange(r.clone(), &mut frame, grant.deadline)
                .unwrap();
            assert!(Arc::ptr_eq(&origin, &r));
            assert_eq!(frame[n - 1], b'\n');
            assert_eq!(&frame[8..8 + count], &media[..count]);
            assert!(reader.verify(&r, &frame[8..8 + count]));
        }
        assert_eq!(reader.transport.trace.checks.get(), 2);
    }
}

#[test]
fn invalid_ranges_never_send() {
    let media = vec![0; MAX_BYTES + 1];
    for (format, count) in [
        (AudioFormat::Flac, LIMIT + 1),
        (AudioFormat::Wave, MAX_BYTES + 1),
        (AudioFormat::Wave, 0),
    ] {
        let stop = Stop(Arc::default());
        let mut reader = Peer::new(&media, format, Fault::None, &stop).read();
        let g = reader.grant();
        let r = request(g.selection.detail, count as u32);
        let mut dst = vec![0; count + 520];
        assert!(matches!(
            reader.exchange(r, &mut dst, g.deadline),
            Err(Failure::Denied)
        ));
        assert!(reader.transport.request.is_none());
    }
    let stop = Stop(Arc::default());
    for case in 0..4 {
        let mut reader = Peer::new(&media, AudioFormat::Wave, Fault::None, &stop).read();
        let g = reader.grant();
        let mut r = request(g.selection.detail, 32);
        let mut dst = [0; 552];
        let mut until = g.deadline;
        let mut capacity = dst.len();
        match case {
            0 => Arc::get_mut(&mut r).unwrap().detail.track = "another",
            1 => Arc::get_mut(&mut r).unwrap().offset = g.selection.detail.bytes - 1,
            2 => until = Instant::now(),
            _ => capacity -= 1,
        }
        assert!(matches!(
            reader.exchange(r, &mut dst[..capacity], until),
            Err(Failure::Denied)
        ));
        assert!(reader.transport.request.is_none());
    }
}

#[test]
fn failed_callback_retires_without_recovery() {
    for fault in [
        Fault::OldData,
        Fault::OldLoss,
        Fault::Denied,
        Fault::Empty,
        Fault::Eof,
        Fault::Header,
        Fault::Cancel,
        Fault::CancelFinal,
        Fault::Source,
        Fault::Grant,
    ] {
        let stop = Stop(Arc::default());
        let mut reader = Peer::new(&[42; 300], AudioFormat::Wave, fault, &stop).read();
        let g = reader.grant();
        let r = request(g.selection.detail, 300);
        let mut dst = [0; 820];
        assert!(
            matches!(
                reader.exchange(r.clone(), &mut dst, g.deadline),
                Err(Failure::Denied)
            ),
            "{fault:?}"
        );
        let calls = reader.transport.trace.reads.get();
        if matches!(fault, Fault::Cancel | Fault::Source | Fault::Grant) {
            assert_eq!(calls, 1);
        }
        reader.transport.fault = Fault::None;
        assert!(matches!(
            reader.exchange(r, &mut dst, g.deadline),
            Err(Failure::Denied)
        ));
        assert_eq!(reader.transport.trace.reads.get(), calls);
        assert!(!reader.freeze(g.deadline));
    }
}

#[test]
fn verification_is_single_use_and_retains_the_exact_request() {
    for case in 0..5 {
        let stop = Stop(Arc::default());
        let mut reader = Peer::new(&[17; 32], AudioFormat::Flac, Fault::None, &stop).read();
        let g = reader.grant();
        let r = request(g.selection.detail, 32);
        let mut dst = [0; 552];
        reader.exchange(r.clone(), &mut dst, g.deadline).unwrap();
        let data = &dst[8..40];
        match case {
            0 => assert!(!reader.verify(&request(g.selection.detail, 32), data)),
            1 => assert!(!reader.verify(&r, &data[..31])),
            2 => {
                reader.transport.fault = Fault::CancelVerify;
                assert!(!reader.verify(&r, data));
            }
            3 => {
                assert!(matches!(
                    reader.exchange(r.clone(), &mut [0; 552], g.deadline),
                    Err(Failure::Denied)
                ));
            }
            _ => assert!(reader.verify(&r, data)),
        }
        assert!(!reader.verify(&r, data));
    }
}

struct Output<'m> {
    media: &'m [u8],
    reference: &'m [u8],
    format: Format,
    wire: AudioFormat,
    fault: Fault,
    setup: Duration,
    trace: Rc<Trace>,
    visits: Vec<End>,
    played: u64,
    queued: Vec<u8>,
}

impl<'m> Endpoint<'static> for Output<'m> {
    type Reader = Reader<'static, Peer<'m>>;

    fn open(
        &mut self,
        selected: Selection<'static>,
        stop: &Stop,
        _: Instant,
    ) -> Result<(Self::Reader, Duration), Failure> {
        assert!(selected == selection(self.media.len()));
        let fault = if self.visits.is_empty() {
            self.fault
        } else {
            assert_eq!(self.visits, [End::Discard]);
            assert!(self.queued.is_empty());
            assert_eq!(self.played, 1_400);
            Fault::None
        };
        let mut peer = Peer::new(self.media, self.wire, fault, stop);
        peer.grant.serial = NonZeroU64::new(1 + self.visits.len() as u64).unwrap();
        peer.trace = self.trace.clone();
        peer.step = 1_629;
        Ok((peer.read(), self.setup))
    }

    fn schedule(&mut self, receipt: Receipt, pcm: &[u8], _: Instant) -> bool {
        let range = receipt.frames();
        let stride = self.format.frame_bytes();
        assert_eq!(receipt.format(), self.format);
        assert_eq!(
            pcm,
            &self.reference[range.start as usize * stride..range.end as usize * stride]
        );
        if self.fault == Fault::Interruption && self.visits.is_empty() {
            assert_eq!(self.queued.len(), range.start as usize * stride);
            self.queued.extend_from_slice(pcm);
            if range.start == 0 {
                receipt.report(1_337, self.format.sample_rate).unwrap();
                self.trace.pending.set(Some(receipt));
                self.played = 1_337;
            }
        } else {
            assert_eq!(range.start, self.played);
            receipt
                .report(range.end - receipt.origin(), self.format.sample_rate)
                .unwrap();
            self.played = range.end;
        }
        true
    }

    fn retire(&mut self, serial: NonZeroU64, end: End) -> bool {
        assert_eq!(serial.get(), 1 + self.visits.len() as u64);
        if let Some(receipt) = self.trace.pending.take() {
            assert_eq!(end, End::Discard);
            assert_eq!(self.trace.freezes.get(), 1);
            assert!(receipt.report(1_401, 44_100).is_err());
            self.played = 1_400;
        }
        self.queued.clear();
        self.visits.push(end);
        true
    }
}

fn exercise(
    media: &[u8],
    reference: &[u8],
    format: Format,
    codec: Codec,
    setup: Duration,
    fault: Fault,
) -> u32 {
    let frames = (reference.len() / format.frame_bytes()) as u64;
    let wire = match codec {
        Codec::Wave => AudioFormat::Wave,
        #[cfg(mpx_local_flac)]
        Codec::Flac { .. } => AudioFormat::Flac,
    };
    let mut output = Output {
        media,
        reference,
        format,
        wire,
        fault,
        setup,
        trace: Rc::default(),
        visits: Vec::new(),
        played: 0,
        queued: Vec::new(),
    };
    let result = session::play(selection(media.len()), format, frames, codec, &mut output);
    match fault {
        Fault::Interruption => {
            assert_eq!(result, Ok(()));
            assert_eq!(output.played, frames);
            assert_eq!(output.visits, [End::Discard, End::Drained]);
        }
        Fault::None => {
            assert_eq!(result, Ok(()));
            assert_eq!(output.played, frames);
            assert_eq!(output.visits, [End::Drained]);
        }
        _ => {
            assert_eq!(result, Err(Error::Rejected));
            assert_eq!(output.played, 0);
            assert_eq!(output.visits, [End::Discard]);
            assert_eq!(
                output.trace.checks.get(),
                usize::from(fault == Fault::ChangedPayload)
            );
        }
    }
    assert_eq!(
        output.trace.freezes.get(),
        usize::from(fault == Fault::Interruption)
    );
    output.trace.max.get()
}

fn wave(rate: u32, bits: u16, setup: u64, fault: Fault) -> u32 {
    let format = Format {
        channels: 2,
        sample_rate: rate,
        bits,
    };
    let stride = bits / 4;
    let size = 44_100 * u32::from(stride);
    let mut media = b"RIFF".to_vec();
    media.extend((36 + size).to_le_bytes());
    media.extend(b"WAVEfmt \x10\0\0\0\x01\0\x02\0");
    media.extend(rate.to_le_bytes());
    media.extend((rate * u32::from(stride)).to_le_bytes());
    media.extend(stride.to_le_bytes());
    media.extend(bits.to_le_bytes());
    media.extend(b"data");
    media.extend(size.to_le_bytes());
    media.extend((0..size).map(|i| i.wrapping_mul(29) as u8));
    exercise(
        &media,
        &media[44..],
        format,
        Codec::Wave,
        Duration::from_millis(setup),
        fault,
    )
}

#[test]
fn partial_response_freezes_before_reopening_at_the_final_render() {
    assert_eq!(wave(44_100, 16, 0, Fault::Interruption), 70_560);
    assert_eq!(wave(44_100, 16, 100, Fault::Interruption), 105_840);
    assert_eq!(wave(192_000, 24, 0, Fault::None), 115_200);
}

#[test]
fn canonical_trailer_and_independent_integrity_are_both_required() {
    for fault in [Fault::ChangedTrailer, Fault::ChangedPayload] {
        wave(44_100, 16, 0, fault);
    }
}
