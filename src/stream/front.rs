//! Locate a single front cover in an already validated selected FLAC prefix.
//! The caller owns the selection and must recheck it before publishing.
//! No reads, allocations, URLs or image decoding on this path.
use std::ops::Range;

pub const MAX_FLAC_PREFIX: usize = 2 * 1024 * 1024;
const MAX_BLOCKS: usize = 4096;
const MAX_PICTURES: usize = 128;

fn word(input: &mut &[u8]) -> Option<u32> {
    let (word, rest) = input.split_at_checked(4)?;
    *input = rest;
    Some(u32::from_be_bytes(word.try_into().ok()?))
}

fn field<'a>(input: &mut &'a [u8]) -> Option<&'a [u8]> {
    let size = usize::try_from(word(input)?).ok()?;
    let (value, rest) = input.split_at_checked(size)?;
    *input = rest;
    Some(value)
}

// Return zero for a different picture role. Each field is bounded by
// this block alone, so an overrun cannot consume the next block or audio.
fn picture_size(mut block: &[u8]) -> Option<usize> {
    let role = word(&mut block)?;
    let mime = field(&mut block)?;
    let _description = std::str::from_utf8(field(&mut block)?).ok()?;
    // Declared dimensions, depth and palette are advisory. Never size a
    // buffer from them. The decoder must check the actual image dimensions.
    block = block.get(16..)?;
    let image = field(&mut block)?;
    if !block.is_empty() || image.is_empty() || role > 20 {
        return None;
    }
    let matches = if mime.eq_ignore_ascii_case(b"image/png") {
        image.starts_with(b"\x89PNG\r\n\x1a\n")
    } else if mime.eq_ignore_ascii_case(b"image/jpeg") || mime.eq_ignore_ascii_case(b"image/jpg") {
        image.starts_with(b"\xff\xd8\xff")
    } else {
        false
    };
    if !matches {
        return None;
    }
    Some(if role == 3 { image.len() } else { 0 })
}

/// Return the exact encoded range only after the complete metadata chain.
/// Extra selected audio bytes after the final block are ignored. This is a
/// locator, not an image validator. Require a separate bounded decode.
pub fn flac_front_cover(prefix: &[u8]) -> Option<Range<usize>> {
    if prefix.len() > MAX_FLAC_PREFIX {
        return None;
    }
    // Native FLAC, first block STREAMINFO, 34 bytes, more metadata follows.
    let mut tail = prefix.strip_prefix(b"fLaC\0\0\0\x22")?;
    let (stream, rest) = tail.split_at_checked(34)?;
    let packed = u64::from_be_bytes(stream[10..18].try_into().ok()?);
    if packed >> 44 == 0 || ((packed >> 36) & 31) < 3 {
        return None;
    }
    tail = rest;
    let mut result = None;
    let mut pictures = 0;
    let mut singletons = 0u8;
    for _ in 1..MAX_BLOCKS {
        let header = word(&mut tail)?;
        let kind = ((header >> 24) & 127) as u8;
        let (block, rest) = tail.split_at_checked((header & 0xff_ffff) as usize)?;
        tail = rest;
        match kind {
            1 | 2 => {} // Padding and application payloads stay opaque.
            3..=5 => {
                // Seek table, Vorbis comment and cue sheet occur at most once.
                let flag = 1 << kind;
                if singletons & flag != 0 {
                    return None;
                }
                singletons |= flag;
            }
            6 => {
                pictures += 1;
                if pictures > MAX_PICTURES {
                    return None;
                }
                let len = picture_size(block)?;
                if len != 0 {
                    if result.is_some() {
                        return None;
                    }
                    let end = prefix.len() - tail.len();
                    result = Some(end - len..end);
                }
            }
            _ => return None,
        }
        if header >> 31 != 0 {
            return result;
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    // Signature fixtures exercise location only. They are not decoder inputs.
    const PNG: &[u8] = b"\x89PNG\r\n\x1a\nsynthetic";
    const JPEG: &[u8] = b"\xff\xd8\xffsynthetic\xff\xd9";

    fn stream() -> Vec<u8> {
        let mut data = b"fLaC\0\0\0\x22".to_vec();
        data.extend([0x10, 0, 0x10, 0, 0, 0, 0, 0, 0, 0]);
        data.extend(((44100u64 << 44) | (1 << 41) | (15 << 36) | 44100).to_be_bytes());
        data.extend([0; 16]);
        data
    }

    fn block(data: &mut Vec<u8>, marker: u8, bytes: &[u8]) {
        let head = (u32::from(marker) << 24) | bytes.len() as u32;
        data.extend(head.to_be_bytes());
        data.extend(bytes);
    }

    fn picture(role: u32, mime: &[u8], image: &[u8]) -> Vec<u8> {
        let mut payload = role.to_be_bytes().to_vec();
        for text in [mime, "Crédit".as_bytes()] {
            payload.extend((text.len() as u32).to_be_bytes());
            payload.extend(text);
        }
        payload.extend([0; 16]);
        payload.extend((image.len() as u32).to_be_bytes());
        payload.extend(image);
        payload
    }

    #[test]
    fn exact_front_range_requires_complete_metadata_and_ignores_audio() {
        for (mime, image) in [
            (b"image/png".as_slice(), PNG),
            (b"image/JPEG".as_slice(), JPEG),
            (b"image/jpg".as_slice(), JPEG),
        ] {
            let mut data = stream();
            block(&mut data, 6, &picture(4, b"image/png", PNG));
            block(&mut data, 6, &picture(3, mime, image));
            let end = data.len();
            block(&mut data, 0x81, &[0; 9]);
            for i in 0..data.len() {
                assert_eq!(flac_front_cover(&data[..i]), None);
            }
            let range = end - image.len()..end;
            assert_eq!(flac_front_cover(&data), Some(range.clone()));
            block(&mut data, 0x86, &picture(3, mime, image));
            assert_eq!(flac_front_cover(&data), Some(range.clone()));
            assert_eq!(&data[range], image);
        }
    }

    #[test]
    fn ambiguous_or_unavailable_front_is_absent() {
        let good = picture(3, b"image/png", PNG);
        for bad in [
            picture(4, b"image/png", PNG),
            picture(3, b"image/png", JPEG),
            picture(3, b"image/jpeg", PNG),
            picture(3, b"image/png", b""),
            picture(3, b"image/png", b"short"),
            picture(3, b"-->", PNG),
            picture(3, b"", PNG),
            picture(3, b"image/gif", PNG),
        ] {
            let mut data = stream();
            block(&mut data, 0x86, &bad);
            assert_eq!(flac_front_cover(&data), None);
        }
        for marker in [0x80, 0x86, 0xff] {
            let mut data = stream();
            block(&mut data, 6, &good);
            block(&mut data, marker, &good);
            assert_eq!(flac_front_cover(&data), None);
        }
    }

    #[test]
    fn all_picture_lengths_stay_inside_their_block() {
        let good = picture(3, b"image/png", PNG);
        for index in [4, 17, good.len() - PNG.len() - 4] {
            let mut bad = good.clone();
            bad[index..index + 4].copy_from_slice(&u32::MAX.to_be_bytes());
            let mut data = stream();
            block(&mut data, 0x86, &bad);
            data.extend([0; 256]);
            assert_eq!(flac_front_cover(&data), None);
        }
        let mut extra = good;
        extra.push(1);
        let mut data = stream();
        block(&mut data, 0x86, &extra);
        assert_eq!(flac_front_cover(&data), None);
    }

    #[test]
    fn limits_header_and_chain() {
        let good = picture(3, b"image/png", PNG);
        let mut data = stream();
        block(&mut data, 0x86, &good);
        for i in [0, 4, 7] {
            data[i] ^= 1;
            assert_eq!(flac_front_cover(&data), None);
            data[i] ^= 1;
        }
        data.resize(MAX_FLAC_PREFIX, 0);
        assert!(flac_front_cover(&data).is_some());
        data.push(0);
        assert_eq!(flac_front_cover(&data), None);
        let mut data = stream();
        for _ in 0..MAX_BLOCKS - 1 {
            block(&mut data, 1, &[]);
        }
        block(&mut data, 0x86, &good);
        assert_eq!(flac_front_cover(&data), None);
        let mut data = stream();
        for _ in 0..MAX_PICTURES {
            block(&mut data, 6, &picture(4, b"image/png", PNG));
        }
        block(&mut data, 0x86, &good);
        assert_eq!(flac_front_cover(&data), None);
    }
}
