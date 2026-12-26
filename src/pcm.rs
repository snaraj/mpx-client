//! Interleaved signed little-endian PCM to planar Float32. Dispatch once
//! per block. All supported samples and power-of-two gains are exact in f32.
//! No scratch allocation, alignment assumption or read past the final frame.

#[inline]
fn sample16(a: u8, b: u8) -> f32 {
    f32::from(i16::from_le_bytes([a, b])) * (1.0 / 32768.0)
}

#[inline]
fn sample24(a: u8, b: u8, c: u8) -> f32 {
    i32::from_le_bytes([0, a, b, c]) as f32 * (1.0 / 2147483648.0)
}

/// One plane per channel. Both the lengths and the complete input must
/// agree before writing the first frame. The native adapter can provide
/// uninitialized output elements to avoid clearing buffers twice.
pub fn planar(input: &[u8], bits: u16, left: &mut [f32], right: Option<&mut [f32]>) -> bool {
    convert(input, bits, left, right, std::convert::identity)
}

pub(crate) fn convert<T>(
    input: &[u8],
    bits: u16,
    left: &mut [T],
    right: Option<&mut [T]>,
    store: impl Fn(f32) -> T,
) -> bool {
    let frames = left.len();
    if frames == 0 || right.as_ref().is_some_and(|plane| plane.len() != frames) {
        return false;
    }
    match (bits, right) {
        (16, None) if frames.checked_mul(2) == Some(input.len()) => {
            for (&[a, b], l) in input.as_chunks::<2>().0.iter().zip(left) {
                *l = store(sample16(a, b));
            }
        }
        (16, Some(right)) if frames.checked_mul(4) == Some(input.len()) => {
            for ((&[a, b, c, d], l), r) in input.as_chunks::<4>().0.iter().zip(left).zip(right) {
                *l = store(sample16(a, b));
                *r = store(sample16(c, d));
            }
        }
        (24, None) if frames.checked_mul(3) == Some(input.len()) => {
            for (&[a, b, c], l) in input.as_chunks::<3>().0.iter().zip(left) {
                *l = store(sample24(a, b, c));
            }
        }
        (24, Some(right)) if frames.checked_mul(6) == Some(input.len()) => {
            for ((&[a, b, c, d, e, f], l), r) in
                input.as_chunks::<6>().0.iter().zip(left).zip(right)
            {
                *l = store(sample24(a, b, c));
                *r = store(sample24(d, e, f));
            }
        }
        _ => return false,
    }
    true
}
