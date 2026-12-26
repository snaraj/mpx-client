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
