use crate::search::{self, Error};

/// # Safety
/// The caller lends disjoint, live, initialized byte buffers of the supplied
/// lengths. Only the result is writable and it must be exclusive for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mpx_search_matches(
    query: *const u8,
    size: u32,
    regex: bool,
    table: *const u8,
    len: u32,
    matches: *mut u8,
    rows: u32,
) -> u8 {
    if query.is_null()
        || table.is_null()
        || matches.is_null()
        || size > 2048
        || len > 32 * 1024 * 1024
        || !(1..=2112).contains(&rows)
    {
        return 3;
    }
    // SAFETY: lengths checked above. Inputs are immutable, output exclusive
    // and all three byte spans remain valid until return.
    let (query, table, output) = unsafe {
        (
            std::slice::from_raw_parts(query, size as usize),
            std::slice::from_raw_parts(table, len as usize),
            std::slice::from_raw_parts_mut(matches, rows as usize),
        )
    };
    let Ok(needle) = std::str::from_utf8(query) else {
        return 3;
    };
    match search::filter(needle, regex, table, output) {
        Ok(()) => 0,
        Err(Error::Syntax) => 1,
        Err(Error::Complex) => 2,
        Err(Error::Input) => 3,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn search_masks_and_boundary_failures() {
        let fields = b"letter\0echo\0demo\0";
        let mut out = 32;
        let mut call = |q: &[u8], bytes: u32, n: u32| {
            // SAFETY: all slices live through the call. Test lengths fit the
            // fixtures and the output byte is writable exclusively here.
            unsafe {
                mpx_search_matches(
                    q.as_ptr(),
                    q.len() as u32,
                    true,
                    fields.as_ptr(),
                    bytes,
                    &mut out,
                    n,
                )
            }
        };
        let len = fields.len() as u32;
        assert_eq!(call(b"^e", len, 1), 0);
        assert_eq!(call(b"[", len, 1), 1);
        assert_eq!(call(&[b'x'; 129], len, 1), 2);
        assert_eq!(call(b"\xff", len, 1), 3);
        assert_eq!(call(b"x", len - 1, 1), 3);
        assert_eq!(call(b"x", len, 0), 3);
        assert_eq!(out, 2);
    }
}
