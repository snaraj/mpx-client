//! Locate one local front cover in a complete, untransformed ID3 tag.
//! No PCM search, tag allocation, URL handling or image decoding here.
use std::ops::Range;

pub(crate) const MAX_TAG: usize = 4 * 1024 * 1024;

fn syncsafe(bytes: &[u8]) -> Option<usize> {
    bytes
        .iter()
        .try_fold(0, |n, &b| (b < 128).then_some((n << 7) | usize::from(b)))
}

// Only accept inline front pictures with single-byte description terminators.
// The native host also verifies the type and dimensions before downsampling.
fn picture(body: &[u8], version: u8) -> Option<usize> {
    let (&encoding, rest) = body.split_first()?;
    if encoding != 0 && !(version == 4 && encoding == 3) {
        return None;
    }
    let (text, magic): (&[u8], &[u8]) = if let Some(data) = rest.strip_prefix(b"image/png\0\x03") {
        (data, b"\x89PNG\r\n\x1a\n")
    } else {
        (rest.strip_prefix(b"image/jpeg\0\x03")?, b"\xff\xd8\xff")
    };
    let end = text.iter().position(|&b| b == 0)?;
    let image = &text[end + 1..];
    image.starts_with(magic).then_some(image.len())
}

pub(crate) fn front(tag: &[u8]) -> Option<Range<usize>> {
    if !(10..=MAX_TAG).contains(&tag.len())
        || !matches!(&tag[..6], [b'I', b'D', b'3', 3 | 4, 0, 0])
        || syncsafe(&tag[6..10])? != tag.len() - 10
    {
        return None;
    }

    let version = tag[3];
    let mut pos = 10;
    let mut found = None;
    // Check the entire frame directory including any zero padding. A second
    // picture, an unsupported flag or a damaged tail makes the result uncertain.
    for _ in 0..256 {
        if pos == tag.len() || tag[pos] == 0 {
            break;
        }
        let head = tag.get(pos..pos + 10)?;
        if !head[..4]
            .iter()
            .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
            || head[8..] != [0, 0]
        {
            return None;
        }
        let size = if version == 4 {
            syncsafe(&head[4..8])?
        } else {
            u32::from_be_bytes(head[4..8].try_into().ok()?) as usize
        };
        pos += 10;
        if size == 0 || size > tag.len() - pos {
            return None;
        }
        let end = pos + size;
        if &head[..4] == b"APIC" {
            if found.is_some() {
                return None;
            }
            let len = picture(&tag[pos..end], version)?;
            found = Some(end - len..end);
        }
        pos = end;
    }
    let cover = found?;
    tag[pos..].iter().all(|&b| b == 0).then_some(cover)
}

#[cfg(test)]
mod tests {
    use super::*;

    const PNG: &[u8] = b"\x89PNG\r\n\x1a\n";
    const TYPE: &[u8] = b"\0image/png\0\x03front\0";

    fn size(n: usize) -> [u8; 4] {
        [21, 14, 7, 0].map(|s| ((n >> s) & 127) as u8)
    }

    fn frame(id: &[u8], v: u8, body: &[u8]) -> Vec<u8> {
        let count = if v == 4 {
            size(body.len())
        } else {
            (body.len() as u32).to_be_bytes()
        };
        [id, &count, &[0, 0], body].concat()
    }

    fn tag(v: u8, fields: &[u8]) -> Vec<u8> {
        [b"ID3".as_slice(), &[v, 0, 0], &size(fields.len()), fields].concat()
    }

    #[test]
    fn one_inline_front_is_a_borrowed_range() {
        for version in [3, 4] {
            let text = frame(b"TIT2", version, &[42; 160]);
            let image = [PNG, &[1; 255]].concat();
            let art = frame(b"APIC", version, &[TYPE, &image].concat());
            let bytes = tag(version, &[&text[..], &art, &text, &[0; 9]].concat());
            assert_eq!(bytes[front(&bytes).unwrap()], image);
            for n in 0..bytes.len() {
                assert_eq!(front(&bytes[..n]), None);
            }
            let jpeg = b"\xff\xd8\xff\xe0";
            let body = [b"\0image/jpeg\0\x03\0".as_slice(), jpeg].concat();
            let bytes = tag(version, &frame(b"APIC", version, &body));
            assert_eq!(&bytes[front(&bytes).unwrap()], jpeg);
        }
    }

    #[test]
    fn malformed_or_external_picture_does_not_identify_art() {
        for prefix in [
            b"\0-->\0\x03x\0".as_slice(),
            b"\0image/jpeg\0\x03\0",
            b"\0image/png\0\x04\0",
            b"\x01image/png\0\x03\0",
            b"\0image/png\0\x03unterminated",
        ] {
            let frame = frame(b"APIC", 3, &[prefix, PNG].concat());
            assert_eq!(front(&tag(3, &frame)), None);
        }
        for v in [3, 4] {
            let art = frame(b"APIC", v, &[TYPE, PNG].concat());
            for tail in [&art[..], &[0, 1], b"UNFIN", b"TIT2\0\0\0\0\0\0"] {
                assert_eq!(front(&tag(v, &[&art[..], tail].concat())), None);
            }
            let sealed = tag(v, &art);
            for index in [0, 3, 4, 5, 6, 9, 10, 14, 17, 18, 19] {
                let mut broken = sealed.clone();
                broken[index] ^= 128;
                assert_eq!(front(&broken), None);
            }
        }
    }

    #[test]
    fn exact_limits_include_all_headers_and_padding() {
        let art = frame(b"APIC", 3, &[TYPE, PNG].concat());
        let text = frame(b"TIT2", 3, b"x");
        let mut fields = [art.clone(), text.repeat(255)].concat();
        assert!(front(&tag(3, &fields)).is_some());
        fields.extend(text);
        assert_eq!(front(&tag(3, &fields)), None);
        let mut padded = art;
        padded.resize(MAX_TAG - 10, 0);
        assert!(front(&tag(3, &padded)).is_some());
        padded.push(0);
        assert_eq!(front(&tag(3, &padded)), None);
    }
}
