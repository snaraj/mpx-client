use std::mem::MaybeUninit;

/// # Safety
/// input must be readable for byte_count bytes. Each output plane must
/// hold frames writable, aligned floats. All buffers must be disjoint
/// and remain valid for this call. For mono, pass null as the right plane.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_pcm_planar(
    input: *const u8,
    byte_count: u32,
    bits: u16,
    frames: u32,
    left: *mut MaybeUninit<f32>,
    right: *mut MaybeUninit<f32>,
) -> bool {
    if input.is_null()
        || left.is_null()
        || !(1..=19_200).contains(&frames)
        || byte_count > 115_200
        || left == right
    {
        return false;
    }
    #[cfg(all(target_arch = "aarch64", target_feature = "neon"))]
    if bits == 24 && !right.is_null() && byte_count == frames * 6 && frames >= 8 {
        // SAFETY: validate the complete frame shape before the first store.
        // Every 48-byte load produces exactly eight elements on each plane.
        let blocks = (frames / 8) as usize;
        unsafe { stereo24(input, left.cast(), right.cast(), blocks) };
        let tail = frames % 8;
        if tail == 0 {
            return true;
        }
        // SAFETY: skip just the complete groups. Fewer than eight frames
        // remain, so the tail always uses the portable implementation.
        return unsafe {
            mpx_pcm_planar(
                input.add(blocks * 48),
                tail * 6,
                bits,
                tail,
                left.add(blocks * 8),
                right.add(blocks * 8),
            )
        };
    }

    // SAFETY: planes can be uninitialized. No channel aliases any other
    // buffer, and all lengths are bounded and supplied by the caller.
    unsafe {
        crate::pcm::convert(
            std::slice::from_raw_parts(input, byte_count as usize),
            bits,
            std::slice::from_raw_parts_mut(left, frames as usize),
            (!right.is_null()).then(|| std::slice::from_raw_parts_mut(right, frames as usize)),
            MaybeUninit::new,
        )
    }
}

// Gather packed 24-bit little-endian stereo into two planar vectors per
// channel. Index 255 supplies zero for the low byte, moving each sign bit
// to bit 31. Scaling by 2^-31 is exact for every 24-bit source value.
#[cfg(all(target_arch = "aarch64", target_feature = "neon"))]
unsafe fn stereo24(input: *const u8, left: *mut f32, right: *mut f32, blocks: usize) {
    use std::arch::aarch64::*;
    const MAP: [[u8; 16]; 4] = [
        [255, 0, 1, 2, 255, 6, 7, 8, 255, 12, 13, 14, 255, 18, 19, 20],
        [
            255, 3, 4, 5, 255, 9, 10, 11, 255, 15, 16, 17, 255, 21, 22, 23,
        ],
        [
            255, 24, 25, 26, 255, 30, 31, 32, 255, 36, 37, 38, 255, 42, 43, 44,
        ],
        [
            255, 27, 28, 29, 255, 33, 34, 35, 255, 39, 40, 41, 255, 45, 46, 47,
        ],
    ];
    // SAFETY: the caller checked the 48 B input and 2 × 8 floats per
    // group. NEON supports unaligned byte input. Every table is 16 bytes.
    unsafe {
        let indices = MAP.map(|row| vld1q_u8(row.as_ptr()));
        for i in 0..blocks {
            let table = vld1q_u8_x3(input.add(i * 48));
            let row = |idx| vcvtq_n_f32_s32::<31>(vreinterpretq_s32_u8(vqtbl3q_u8(table, idx)));
            vst1q_f32(left.add(i * 8), row(indices[0]));
            vst1q_f32(right.add(i * 8), row(indices[1]));
            vst1q_f32(left.add(i * 8 + 4), row(indices[2]));
            vst1q_f32(right.add(i * 8 + 4), row(indices[3]));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_stereo24_matches_portable_including_unaligned_tails() {
        let mut seed = 1234_u32;
        let samples: Vec<u8> = (0..115201)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                (seed >> 24) as u8
            })
            .collect();
        for n in (1..=33).chain([800, 4410, 4800, 19199, 19200]) {
            let bytes = &samples[1..=6 * n];
            let mut l = vec![0.; n];
            let mut r = vec![0.; n];
            assert!(crate::pcm::planar(bytes, 24, &mut l, Some(&mut r)));
            let mut a = vec![2_f32; n + 2];
            let mut b = a.clone();
            // SAFETY: n separate writable floats on each plane, surrounded
            // by sentinels. Input has exactly n whole six-byte frames.
            assert!(unsafe {
                mpx_pcm_planar(
                    bytes.as_ptr(),
                    (n * 6) as u32,
                    24,
                    n as u32,
                    a[1..].as_mut_ptr().cast(),
                    b[1..].as_mut_ptr().cast(),
                )
            });
            assert_eq!((&a[1..=n], &b[1..=n]), (&l[..], &r[..]));
            assert_eq!([a[0], a[n + 1], b[0], b[n + 1]], [2.; 4]);
        }
    }
}
