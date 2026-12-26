#![cfg(feature = "renderer")]

use mpx_client::frame_sink::{Cancel, FrameSink};
use std::io::{ErrorKind, Write};
use std::sync::mpsc;
use std::time::Duration;

const LIMIT: usize = 16_384;
const WAIT: Duration = Duration::from_secs(3);

#[test]
fn format_and_known_length_must_be_representable() {
    let accepts = |channels, bits, total| {
        FrameSink::new(channels, bits, total, Cancel::default(), |_| Ok(())).is_ok()
    };
    for (channels, bits) in [(0, 16), (9, 16), (1, 8), (2, 12), (2, 25), (8, 33)] {
        assert!(!accepts(channels, bits, None));
    }
    for total in [0, 1 << 36, u64::MAX] {
        assert!(!accepts(1, 16, Some(total)));
    }
    assert!(accepts(8, 32, Some((1 << 36) - 1)));
}

#[test]
fn every_channel_count_preserves_bytes_across_arbitrary_fragments() {
    for bits in [16_u8, 20, 24, 32] {
        for channels in 1..=8 {
            let width = usize::from(bits.div_ceil(8));
            let stride = width * usize::from(channels);
            let frames = 2 * LIMIT / stride + 17;
            let mut bytes = Vec::with_capacity(frames * stride);
            let mut seed = 42_u32;
            for _ in 0..frames * usize::from(channels) {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                // Arithmetic right shift produces signed words, including 20 in 24.
                let sample = (seed as i32) >> (32 - bits);
                bytes.extend_from_slice(&sample.to_le_bytes()[..width]);
            }
            for expected in [None, Some(frames as u64)] {
                let mut output = Vec::<u8>::new();
                let mut sink =
                    FrameSink::new(channels, bits, expected, Cancel::default(), |block| {
                        assert!((stride..=LIMIT).contains(&block.len()));
                        assert_eq!(block.len() % stride, 0);
                        output.extend_from_slice(block);
                        Ok(())
                    })
                    .unwrap();
                let mut remaining = bytes.as_slice();
                for n in [1, stride - 1, stride + 1, 13, LIMIT - 1, LIMIT + 1]
                    .into_iter()
                    .cycle()
                {
                    let (head, tail) = remaining.split_at(n.min(remaining.len()));
                    sink.write_all(head).unwrap();
                    if tail.is_empty() {
                        break;
                    }
                    remaining = tail;
                }
                sink.flush().unwrap();
                assert_eq!(sink.finish(Ok(())).unwrap(), frames as u64);
                assert_eq!(output, bytes);
            }
        }
    }
}

#[test]
fn aligned_blocks_borrow_input_and_return_short_writes_at_the_limit() {
    let input = vec![0x5a; LIMIT * 2];
    let mut seen = 0;
    let mut sink = FrameSink::new(2, 16, None, Cancel::default(), |block| {
        assert_eq!(block.as_ptr(), input[seen..].as_ptr());
        assert_eq!(block.len(), LIMIT);
        seen += block.len();
        Ok(())
    })
    .unwrap();
    assert_eq!(sink.write(&[]).unwrap(), 0);
    let n = sink.write(&input).unwrap();
    assert_eq!(n, LIMIT);
    sink.write_all(&input[n..]).unwrap();
    assert_eq!(sink.finish(Ok(())).unwrap(), (input.len() / 4) as u64);
    assert_eq!(seen, input.len());
}

#[test]
fn all_20_bit_high_bytes_are_checked_even_across_writes() {
    for high in 0..=255_u8 {
        for split in [0, 2, 5] {
            // The first channel is valid, so a malformed second channel
            // must prevent publication of the entire frame.
            let frame = [0xff, 0xff, 0x07, 0, 0, high];
            let mut calls = 0;
            let mut sink = FrameSink::new(2, 20, Some(1), Cancel::default(), |block| {
                assert_eq!(block, frame);
                calls += 1;
                Ok(())
            })
            .unwrap();
            sink.write_all(&frame[..split]).unwrap();
            let valid = !(8..248).contains(&high);
            assert_eq!(sink.write_all(&frame[split..]).is_ok(), valid);
            assert_eq!(sink.finish(Ok(())).is_ok(), valid);
            assert_eq!(calls, usize::from(valid));
        }
    }
}

#[test]
fn one_invalid_word_anywhere_rejects_the_whole_block() {
    let mut block = [0_u8; LIMIT / 6 * 6];
    let cancel = Cancel::default();
    for i in (2..block.len()).step_by(3) {
        let mut sink = FrameSink::new(2, 20, None, cancel.clone(), |_| {
            panic!("part of the malformed block escaped")
        })
        .unwrap();
        block[i] = 8;
        assert_eq!(
            sink.write(&block).unwrap_err().kind(),
            ErrorKind::InvalidData
        );
        assert!(sink.finish(Ok(())).is_err());
        block[i] = 0;
    }
}

#[test]
fn retrying_interrupted_does_not_repeat_or_drop_a_sample() {
    let input = [1, 2, 3, 4, 5, 6, 7, 8];
    for split in 0..4 {
        let mut attempts = 0;
        let mut output = Vec::new();
        let mut sink = FrameSink::new(2, 16, Some(2), Cancel::default(), |block| {
            attempts += 1;
            if attempts == 1 {
                return Err(ErrorKind::Interrupted.into());
            }
            output.extend_from_slice(block);
            Ok(())
        })
        .unwrap();
        sink.write_all(&input[..split]).unwrap();
        sink.write_all(&input[split..]).unwrap();
        assert_eq!(sink.finish(Ok(())).unwrap(), 2);
        assert!(attempts >= 2);
        assert_eq!(output, input);
    }
}

#[test]
fn consumer_failure_is_terminal_and_decoder_failure_cannot_publish_success() {
    for reason in [
        ErrorKind::WriteZero,
        ErrorKind::WouldBlock,
        ErrorKind::BrokenPipe,
    ] {
        let mut calls = 0;
        let mut sink = FrameSink::new(1, 16, None, Cancel::default(), |_| {
            calls += 1;
            if calls == 1 {
                Ok(())
            } else {
                Err(reason.into())
            }
        })
        .unwrap();
        sink.write_all(&[1, 2]).unwrap();
        assert_eq!(sink.write_all(&[0, 0]).unwrap_err().kind(), reason);
        assert!(sink.write(&[0, 0]).is_err());
        assert!(sink.finish(Ok(())).is_err());
        assert_eq!(calls, 2);
    }
    let mut sink = FrameSink::new(1, 16, Some(1), Cancel::default(), |_| Ok(())).unwrap();
    sink.write_all(&[0, 0]).unwrap();
    assert!(sink.finish(Err(ErrorKind::InvalidData.into())).is_err());
}

#[test]
fn empty_short_excess_and_partial_streams_cannot_finish() {
    for (expected, len) in [(None, 0), (None, 7), (Some(2), 4), (Some(2), 7)] {
        let mut sink = FrameSink::new(2, 16, expected, Cancel::default(), |_| Ok(())).unwrap();
        sink.write_all(&[0; 8][..len]).unwrap();
        assert!(sink.finish(Ok(())).is_err());
    }
    let mut sink =
        FrameSink::new(2, 16, None, Cancel::default(), |_| panic!("partial frame")).unwrap();
    sink.write_all(&[1, 2, 3]).unwrap();
    assert!(sink.flush().is_err());
    assert!(sink.write(&[4]).is_err());
    assert!(sink.finish(Ok(())).is_err());

    let mut count = 0;
    let mut sink = FrameSink::new(2, 16, Some(1), Cancel::default(), |block| {
        count += block.len();
        Ok(())
    })
    .unwrap();
    sink.write_all(&[0; 4]).unwrap();
    assert!(sink.write_all(&[0; 4]).is_err());
    assert!(sink.finish(Ok(())).is_err());
    assert_eq!(count, 4);
}

#[test]
fn cancel_during_interrupted_split_write_prevents_retry() {
    let cancel = Cancel::default();
    let mut calls = 0;
    let mut sink = FrameSink::new(2, 16, Some(1), cancel.clone(), |frame| {
        assert_eq!(frame, [1, 2, 3, 4]);
        calls += 1;
        cancel.cancel();
        Err(ErrorKind::Interrupted.into())
    })
    .unwrap();
    sink.write_all(&[1, 2, 3]).unwrap();
    assert_ne!(sink.write(&[4]).unwrap_err().kind(), ErrorKind::Interrupted);
    assert!(sink.write(&[4]).is_err());
    assert!(sink.finish(Ok(())).is_err());
    assert_eq!(calls, 1);
}

#[test]
fn excess_after_split_prefix_is_rejected_before_delivery() {
    let mut sink = FrameSink::new(2, 16, Some(1), Cancel::default(), |_| {
        panic!("delivered part of an excessive write")
    })
    .unwrap();
    sink.write_all(&[1, 2, 3]).unwrap();
    assert_eq!(
        sink.write(&[4, 5]).unwrap_err().kind(),
        ErrorKind::InvalidData
    );
    assert!(sink.write(&[4]).is_err());
    assert!(sink.finish(Ok(())).is_err());
}

#[test]
fn cancellation_after_the_last_frame_prevents_completion() {
    let cancel = Cancel::default();
    let mut sink = FrameSink::new(1, 16, Some(1), cancel.clone(), |_| Ok(())).unwrap();
    sink.write_all(&[1, 2]).unwrap();
    cancel.cancel();
    assert!(sink.finish(Ok(())).is_err());
}

#[test]
fn cancellation_while_consumer_is_slow_blocks_subsequent_delivery() {
    let cancel = Cancel::default();
    let worker_cancel = cancel.clone();
    let (entered, started) = mpsc::channel();
    let (release, gate) = mpsc::channel();
    let (done, result) = mpsc::channel();
    let worker = std::thread::spawn(move || {
        let mut calls = 0;
        let mut sink = FrameSink::new(2, 24, Some(2), worker_cancel, |_| {
            calls += 1;
            entered.send(()).unwrap();
            gate.recv_timeout(WAIT).unwrap();
            Ok(())
        })
        .unwrap();
        // The in-flight call may have handed off its frame before cancellation.
        if let Ok(n) = sink.write(&[1; 6]) {
            assert_eq!(n, 6);
        }
        // write_all retries Interrupted indefinitely. Cancellation must stop it.
        assert_ne!(
            sink.write(&[2; 6]).unwrap_err().kind(),
            ErrorKind::Interrupted
        );
        assert!(sink.finish(Ok(())).is_err());
        done.send(calls).unwrap();
    });
    started.recv_timeout(WAIT).unwrap();
    assert_eq!(result.try_recv(), Err(mpsc::TryRecvError::Empty));
    cancel.cancel();
    release.send(()).unwrap();
    assert_eq!(result.recv_timeout(WAIT).unwrap(), 1);
    worker.join().unwrap();
}
