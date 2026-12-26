#![cfg(feature = "renderer")]

use mpx_client::pcm::planar;

const CANARY: f32 = 7.5;

// Pack the source integers independently of the converter. The reference
// divides in Float64 and compares all Float32 bits, including the sign of zero.
fn check(samples: &[i32], bits: u16, stereo: bool) {
    let frames = samples.len();
    let width = usize::from(bits / 8);
    let stride = if stereo { width * 2 } else { width };
    let size = stride * frames;
    let mut bytes = vec![0x55; size + 3];
    let start = 1 + (bytes.as_ptr().addr() & 1);
    let input = &mut bytes[start..start + size];
    assert_eq!(input.as_ptr().addr() & 1, 1);
    for (&sample, frame) in samples.iter().zip(input.chunks_exact_mut(stride)) {
        frame[..width].copy_from_slice(&sample.to_le_bytes()[..width]);
        if stereo {
            // Opposite signs at every frame, both channels span the domain.
            frame[width..].copy_from_slice(&(!sample).to_le_bytes()[..width]);
        }
    }
    let mut left = vec![CANARY; frames + 2];
    let mut right = left.clone();
    assert!(planar(
        input,
        bits,
        &mut left[1..=frames],
        stereo.then_some(&mut right[1..=frames]),
    ));
    let scale = f64::from(1u32 << (bits - 1));
    let expected = |sample: i32| ((f64::from(sample) / scale) as f32).to_bits();
    for (index, &sample) in samples.iter().enumerate() {
        assert_eq!(left[index + 1].to_bits(), expected(sample));
        if stereo {
            assert_eq!(right[index + 1].to_bits(), expected(!sample));
        } else {
            assert_eq!(right[index + 1], CANARY);
        }
    }
    for plane in [left, right] {
        assert_eq!(plane[0], CANARY);
        assert_eq!(plane[frames + 1], CANARY);
    }
}

#[test]
fn every_signed_16_bit_sample_is_exact_on_each_plane() {
    let samples: Vec<_> = (i16::MIN..=i16::MAX).map(i32::from).collect();
    for stereo in [false, true] {
        check(&samples, 16, stereo);
    }
}

#[test]
fn signed_24_bit_edges_low_bytes_and_deterministic_samples_are_exact() {
    let mut samples = vec![
        -8_388_608, -8_388_607, -65_537, -65_536, -257, -256, -1, 0, 1, 255, 256, 65_535, 65_536,
        8_388_606, 8_388_607,
    ];
    // Exercise every low word near the sign boundary, then a fixed sequence
    // spread over the whole 24-bit domain.
    samples.extend((-8_388_608..-8_323_072).chain(8_323_072..8_388_608));
    samples.extend((0..65_536u32).map(|i| (i.wrapping_mul(0x9e37_79b9) >> 8) as i32 - 8_388_608));
    for stereo in [false, true] {
        check(&samples, 24, stereo);
    }
}

#[test]
fn single_frame_odd_tails_and_native_block_lengths() {
    let samples: Vec<_> = (-9_600..9_600).collect();
    for frames in [1, 3, 7, 15, 17, 31, 33, 4_410, 4_411, 19_199, 19_200] {
        for bits in [16, 24] {
            for stereo in [false, true] {
                check(&samples[..frames], bits, stereo);
            }
        }
    }
}

#[test]
fn malformed_block_never_changes_either_plane() {
    let input = [0x7f; 25];
    for bits in [0, 1, 8, 12, 15, 16, 17, 20, 23, 24, 25, 32, u16::MAX] {
        for frames in 0..=3 {
            for right_frames in [None, Some(0), Some(1), Some(2), Some(3)] {
                for size in 0..=input.len() {
                    let channels = if right_frames.is_some() { 2 } else { 1 };
                    if matches!(bits, 16 | 24)
                        && frames > 0
                        && right_frames.unwrap_or(frames) == frames
                        && size == frames * channels * usize::from(bits / 8)
                    {
                        continue;
                    }
                    let mut left = [CANARY; 3];
                    let mut right = [CANARY; 3];
                    let output = right_frames.map(|n| &mut right[..n]);
                    assert!(!planar(&input[..size], bits, &mut left[..frames], output));
                    assert_eq!(left, [CANARY; 3]);
                    assert_eq!(right, [CANARY; 3]);
                }
            }
        }
    }
}
