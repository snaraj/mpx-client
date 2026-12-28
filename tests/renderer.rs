#![cfg(feature = "renderer")]

use mpx_client::renderer::{Format, Wave};
use std::io::{Cursor, ErrorKind};

fn chunk(tag: &[u8; 4], data: &[u8]) -> Vec<u8> {
    let mut out = tag.to_vec();
    out.extend((data.len() as u32).to_le_bytes());
    out.extend(data);
    if data.len() % 2 == 1 {
        out.push(0);
    }
    out
}

fn riff(chunks: &[u8]) -> Vec<u8> {
    let mut out = b"RIFF".to_vec();
    out.extend((chunks.len() as u32 + 4).to_le_bytes());
    out.extend(b"WAVE");
    out.extend(chunks);
    out
}

fn pcm(format: Format, data: &[u8]) -> Vec<u8> {
    let stride = format.frame_bytes() as u16;
    let mut header = 1u16.to_le_bytes().to_vec();
    header.extend(format.channels.to_le_bytes());
    header.extend(format.sample_rate.to_le_bytes());
    header.extend((format.sample_rate * u32::from(stride)).to_le_bytes());
    header.extend(stride.to_le_bytes());
    header.extend(format.bits.to_le_bytes());
    riff(&[chunk(b"fmt ", &header), chunk(b"data", data)].concat())
}

const CD: Format = Format {
    channels: 2,
    sample_rate: 44_100,
    bits: 16,
};

#[test]
fn odd_padding_and_trailing_chunks_are_never_audio() {
    let format = Format {
        channels: 1,
        sample_rate: 192_000,
        bits: 24,
    };
    let samples = [0, 0, 128, 255, 255, 127, 1, 0, 0];
    let base = pcm(format, &samples);
    let bytes = riff(
        &[
            chunk(b"JUNK", &[9]),
            base[12..].to_vec(),
            chunk(b"LIST", &[7; 11]),
        ]
        .concat(),
    );
    let mut wave = Wave::open(Cursor::new(bytes)).unwrap();
    assert_eq!(wave.format(), format);
    assert_eq!(wave.frames(), 3);
    let mut out = [5; 7];
    assert_eq!(
        wave.read_frames(&mut out[..2]).unwrap_err().kind(),
        ErrorKind::InvalidInput
    );
    assert_eq!(wave.read_frames(&mut out).unwrap(), 2);
    assert_eq!(&out[..6], &samples[..6]);
    assert_eq!(out[6], 5);
    assert_eq!(
        wave.seek_frame(4).unwrap_err().kind(),
        ErrorKind::InvalidInput
    );
    assert_eq!(wave.read_frames(&mut out).unwrap(), 1);
    assert_eq!(&out[..3], &samples[6..]);
    assert_eq!(wave.read_frames(&mut out).unwrap(), 0);
}

#[test]
fn repeated_seeks_match_source_frames() {
    let data: Vec<u8> = (0..99_996).map(|n| n as u8).collect();
    for channels in [1, 2] {
        for bits in [16, 24] {
            let format = Format {
                channels,
                bits,
                ..CD
            };
            let mut wave = Wave::open(Cursor::new(pcm(format, &data))).unwrap();
            let stride = format.frame_bytes();
            let mut out = [0; 503];
            for step in 0..1000 {
                let frame = (step * 9973) % (wave.frames() as usize + 1);
                wave.seek_frame(frame as u64).unwrap();
                let got = wave.read_frames(&mut out).unwrap();
                assert_eq!(got, (out.len() / stride).min(data.len() / stride - frame));
                assert_eq!(
                    &out[..got * stride],
                    &data[frame * stride..(frame + got) * stride]
                );
            }
            wave.seek_frame(wave.frames()).unwrap();
            assert_eq!(wave.read_frames(&mut out).unwrap(), 0);
            assert!(wave.seek_frame(u64::MAX).is_err());
        }
    }
}

#[test]
fn partial_read_requires_explicit_recovery() {
    use std::io::{self, Read, Seek, SeekFrom};
    // The file shrinks during the first read. After the injected failure the
    // underlying cursor is now in the middle of a frame.
    struct Interrupted {
        source: Cursor<Vec<u8>>,
        failed: bool,
    }
    impl Seek for Interrupted {
        fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
            self.source.seek(pos)
        }
    }
    impl Read for Interrupted {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if !self.failed && self.source.position() == 44 {
                return self.source.read(&mut buf[..1]);
            }
            if !self.failed && self.source.position() == 45 {
                self.failed = true;
                return Ok(0);
            }
            self.source.read(buf)
        }
    }
    let mut wave = Wave::open(Interrupted {
        source: Cursor::new(pcm(CD, &[1, 2, 3, 4, 5, 6, 7, 8])),
        failed: false,
    })
    .unwrap();
    let mut out = [0; 4];
    assert_eq!(
        wave.read_frames(&mut out).unwrap_err().kind(),
        ErrorKind::UnexpectedEof
    );
    assert!(wave.read_frames(&mut out).is_err());
    wave.seek_frame(1).unwrap();
    assert_eq!(wave.read_frames(&mut out).unwrap(), 1);
    assert_eq!(out, [5, 6, 7, 8]);
}

#[test]
fn malformed_container_and_format_fail_closed() {
    let base = pcm(CD, &[1; 12]);
    let rejects = |bytes: &[u8]| assert!(Wave::open(Cursor::new(bytes)).is_err());
    for end in 0..base.len() {
        rejects(&base[..end]);
    }
    for index in [0, 4, 8, 12, 16, 20, 22, 24, 28, 32, 34, 36, 40] {
        let mut bytes = base.clone();
        bytes[index] ^= 0xff;
        rejects(&bytes);
    }
    for bad in [
        pcm(CD, &[]),
        pcm(CD, &[1; 3]),
        pcm(
            Format {
                sample_rate: 7_999,
                ..CD
            },
            &[1; 4],
        ),
        pcm(
            Format {
                sample_rate: 192_001,
                ..CD
            },
            &[1; 4],
        ),
        riff(&base[12..36]),
        riff(&base[36..]),
        riff(&[&base[12..], &base[12..36]].concat()),
        riff(&[&base[12..], &base[36..]].concat()),
        riff(&[&base[12..], &[0; 7]].concat()),
        riff(&[&base[12..], &chunk(b"JUNK", &[]).repeat(255)].concat()),
        riff(&[&base[12..], b"JUNK\xff\xff\xff\xff"].concat()),
    ] {
        rejects(&bad);
    }
}

#[cfg(any(target_os = "macos", windows))]
#[test]
#[ignore = "explicitly sends quiet synthetic noise to the default audio output"]
fn host_drain() {
    use mpx_client::renderer::play;
    use std::io::Write;
    #[cfg(unix)]
    use std::os::unix::fs::OpenOptionsExt;
    let path = std::env::temp_dir().join(format!("mpx-drain-{}.wav", std::process::id()));
    for frames in [2048, 22050] {
        // Deterministic nonmusical test noise, peak below -60 dBFS.
        let mut state = 1u32;
        let data: Vec<u8> = (0..frames * 2)
            .flat_map(|_| {
                state = state.wrapping_mul(1664525).wrapping_add(1013904223);
                ((state >> 26) as i16 - 32).to_le_bytes()
            })
            .collect();
        let mut options = std::fs::File::options();
        #[cfg(unix)]
        options.mode(0o600);
        let mut file = options.write(true).create_new(true).open(&path).unwrap();
        file.write_all(&pcm(CD, &data)).unwrap();
        drop(file);
        let result = play(&path);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(result.unwrap(), frames);
    }
}

#[cfg(windows)]
#[test]
fn unicode_local_input_is_read_without_copying_or_autoplay() {
    use mpx_client::renderer::play_while;
    use std::io::Write;
    let path = std::env::temp_dir().join(format!("mpx-選曲-{}.wav", std::process::id()));
    let mut file = std::fs::File::create_new(&path).unwrap();
    file.write_all(b"invalid").unwrap();
    drop(file);
    let result = play_while(&path, || false);
    let bytes = std::fs::read(&path).unwrap();
    std::fs::remove_file(path).unwrap();
    assert_eq!(bytes, b"invalid");
    assert_eq!(result.unwrap_err().kind(), ErrorKind::UnexpectedEof);
}
