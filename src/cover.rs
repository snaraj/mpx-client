//! Locate one local front cover in a complete, untransformed ID3 tag.
//! No PCM search, tag allocation, URL handling or image decoding here.
use std::ops::Range;

pub(crate) const MAX_TAG: usize = 4 * 1024 * 1024;

fn syncsafe(bytes: &[u8]) -> Option<usize> {
    bytes
        .iter()
        .try_fold(0, |n, &b| (b < 128).then_some((n << 7) | usize::from(b)))
}

// PNG's CRC covers the type and data, not the length. Computing one table
// at compile time keeps validation bounded to a single pass over the tag.
const CRC: [u32; 256] = {
    let mut table = [0; 256];
    let mut n = 0;
    while n < table.len() {
        let mut word = n as u32;
        let mut bit = 0;
        while bit < 8 {
            word = (word >> 1) ^ if word & 1 == 0 { 0 } else { 0xedb8_8320 };
            bit += 1;
        }
        table[n] = word;
        n += 1;
    }
    table
};

fn crc(bytes: &[u8]) -> u32 {
    !bytes.iter().fold(u32::MAX, |state, b| {
        CRC[usize::from(state as u8 ^ b)] ^ (state >> 8)
    })
}

// ImageIO can display the decoded prefix of a damaged PNG. Verify the
// container first. Limit the fallback to ordinary single RGB(A) images.
fn png(bytes: &[u8]) -> Option<()> {
    let mut tail = bytes.strip_prefix(b"\x89PNG\r\n\x1a\n")?;
    let mut started = false;
    let mut data_bytes = 0;
    let mut closed = false;
    for index in 0..1024 {
        let size = u32::from_be_bytes(tail.get(..4)?.try_into().ok()?) as usize;
        if size > MAX_TAG {
            return None;
        }
        let part = tail.get(4..8 + size)?;
        let name = &part[..4];
        let data = &part[4..];
        if crc(part).to_be_bytes() != tail.get(8 + size..12 + size)? {
            return None;
        }
        tail = &tail[12 + size..];
        if index == 0 {
            if name != b"IHDR" || size != 13 || !matches!(data[8..], [8, 2 | 6, 0, 0, 0]) {
                return None;
            }
            for field in data[..8].chunks_exact(4) {
                if !(1..=4096).contains(&u32::from_be_bytes(field.try_into().ok()?)) {
                    return None;
                }
            }
            continue;
        }
        match name {
            b"IDAT" if !closed => {
                started = true;
                data_bytes += size;
            }
            b"IEND" => return (size == 0 && data_bytes > 0 && tail.is_empty()).then_some(()),
            // Only allow selected ancillary color, density and metadata records.
            b"sRGB" | b"iCCP" | b"cHRM" | b"gAMA" | b"pHYs" | b"tIME" | b"eXIf" => {
                closed = started;
            }
            _ => return None,
        }
    }
    None
}

fn picture(body: &[u8], version: u8) -> Option<usize> {
    let (&encoding, rest) = body.split_first()?;
    if encoding != 0 && !(version == 4 && encoding == 3) {
        return None;
    }
    let text = rest.strip_prefix(b"image/png\0\x03")?;
    let end = text.iter().position(|&b| b == 0)?;
    let image = &text[end + 1..];
    png(image)?;
    Some(image.len())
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

    // Original single RGB pixel with independently computed chunk checksums.
    const PNG: &[u8] = &[
        137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 2,
        0, 0, 0, 144, 119, 83, 222, 0, 0, 0, 12, 73, 68, 65, 84, 120, 156, 99, 8, 117, 237, 4, 0,
        2, 22, 1, 36, 176, 19, 183, 17, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130,
    ];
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
            let image = PNG.to_vec();
            let art = frame(b"APIC", version, &[TYPE, &image].concat());
            let bytes = tag(version, &[&text[..], &art, &text, &[0; 9]].concat());
            assert_eq!(bytes[front(&bytes).unwrap()], image);
            for n in 0..bytes.len() {
                assert_eq!(front(&bytes[..n]), None);
            }
            let jpeg = b"\xff\xd8\xff\xe0";
            let body = [b"\0image/jpeg\0\x03\0".as_slice(), jpeg].concat();
            let bytes = tag(version, &frame(b"APIC", version, &body));
            assert_eq!(front(&bytes), None);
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
    fn reject_partial_or_corrupt_image_inside_complete_frame() {
        assert_eq!(crc(b"123456789"), 0xcbf4_3926);
        for n in 0..PNG.len() {
            assert_eq!(png(&PNG[..n]), None);
            let mut broken = PNG.to_vec();
            broken[n] ^= 1;
            assert_eq!(png(&broken), None);
        }
        assert_eq!(png(&[PNG, b"x"].concat()), None);
        let mut altered = PNG.to_vec();
        altered[16] = 1;
        let sum = crc(&altered[12..29]);
        altered[29..33].copy_from_slice(&sum.to_be_bytes());
        assert_eq!(png(&altered), None);
        let mut animated = PNG.to_vec();
        animated[37..41].copy_from_slice(b"acTL");
        let sum = crc(&animated[37..53]);
        animated[53..57].copy_from_slice(&sum.to_be_bytes());
        assert_eq!(png(&animated), None);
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
