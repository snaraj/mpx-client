//! Compare one schema 1 document with an independently approved display.
//! The sender uses compact UTF-8 JSON with lexically sorted keys. Walk the
//! typed witness only. No nesting, sizes or strings come from the input.
use super::{Cache, Display, Origin, Role, Visit};
use std::fmt::{self, Write};

struct Remaining<'a>(&'a [u8]);

impl Write for Remaining<'_> {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        self.0 = self.0.strip_prefix(text.as_bytes()).ok_or(fmt::Error)?;
        Ok(())
    }
}

fn role(value: Role) -> &'static str {
    match value {
        Role::Artist => "artist",
        Role::AlbumArtist => "albumArtist",
        Role::Performer => "performer",
        Role::Composer => "composer",
        Role::Arranger => "arranger",
    }
}

impl Remaining<'_> {
    // Display::valid already excludes controls from all labels. MPX escapes
    // the two Unicode separators even when embedded in otherwise valid text.
    fn quoted(&mut self, value: &str) -> fmt::Result {
        self.write_str("\"")?;
        let mut start = 0;
        for (i, c) in value.char_indices() {
            let escape = match c {
                '"' => "\\\"",
                '\\' => "\\\\",
                '\u{2028}' => "\\u2028",
                '\u{2029}' => "\\u2029",
                _ => continue,
            };
            self.write_str(&value[start..i])?;
            self.write_str(escape)?;
            start = i + c.len_utf8();
        }
        self.write_str(&value[start..])?;
        self.write_str("\"")
    }

    fn nullable(&mut self, value: Option<&str>) -> fmt::Result {
        match value {
            Some(text) => self.quoted(text),
            None => self.write_str("null"),
        }
    }

    // Called only inside present_display, after the complete witness passes
    // validation. Digests are lowercase hex. All numeric fields are integers.
    fn document(&mut self, d: &Display<'_>) -> fmt::Result {
        self.write_str("{\"album\":")?;
        self.nullable(d.album)?;
        self.write_str(",\"art\":")?;
        if let Some(p) = d.art {
            let origin = match p.origin {
                Origin::Embedded => "embedded",
                Origin::External => "external",
            };
            write!(
                self,
                "{{\"bytes\":{},\"format\":\"rgb8-srgb\",\"height\":{},\"origin\":\"{origin}\",\"revision\":\"{}\",\"source\":\"{}\",\"width\":{}}}",
                p.bytes(),
                p.height,
                p.pixels_sha256,
                p.source_sha256,
                p.width
            )?;
        } else {
            self.write_str("null")?;
        }
        self.write_str(",\"credits\":[")?;
        for (i, credit) in d.credits.iter().enumerate() {
            if i != 0 {
                self.write_str(",")?;
            }
            self.write_str("{\"label\":")?;
            self.quoted(credit.label)?;
            write!(
                self,
                ",\"position\":{},\"role\":\"{}\",\"source\":\"embedded\"}}",
                credit.position,
                role(credit.role)
            )?;
        }
        self.write_str("]")?;
        for (name, value) in [
            ("date", d.date),
            ("discNumber", d.disc_number),
            ("edition", d.edition),
            ("originalDate", d.original_date),
            ("releaseVersion", d.release_version),
        ] {
            write!(self, ",\"{name}\":")?;
            self.nullable(value)?;
        }
        self.write_str(",\"schema\":1,\"source\":\"embedded\",\"title\":")?;
        self.nullable(d.title)?;
        write!(self, ",\"track\":\"{}\",\"trackNumber\":", d.track)?;
        self.nullable(d.track_number)?;
        self.write_str(",\"unavailable\":[")?;
        for (i, missing) in d.unavailable.iter().enumerate() {
            if i != 0 {
                self.write_str(",")?;
            }
            self.quoted(role(*missing))?;
        }
        write!(self, "],\"version\":\"{}\",\"year\":", d.version)?;
        self.nullable(d.year)?;
        self.write_str("}")
    }
}

impl Cache<'_> {
    /// Compare one full MPX display document. The authenticated visit and
    /// slot belong to this response. Supply the independently approved row
    /// for the current selection twice, before comparison and at commit.
    /// Serialize the final check and assignment with all selection changes.
    pub fn present_document<'a>(
        &mut self,
        document: &[u8],
        visit: Visit<'_>,
        slot: usize,
        mut current: impl FnMut() -> Option<Display<'a>>,
        show: impl FnOnce(Display<'_>),
    ) -> bool {
        if !self.live()
            || visit != self.visit
            || slot >= 32
            || !(1..=32768).contains(&document.len())
        {
            return false;
        }
        let Some(expected) = current() else {
            return false;
        };
        if slot != usize::from(expected.slot) {
            return false;
        }
        self.present_display(
            document.len(),
            expected,
            || {
                let mut input = Remaining(document);
                input.document(&expected).ok()?;
                if !input.0.is_empty() {
                    return None;
                }
                current()
            },
            show,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Credit, Picture};
    use super::*;
    use std::time::{Duration, Instant};

    const VISIT: Visit<'static> = Visit {
        device: "fixture",
        library: "collection",
        publication: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        visit: "visit-1",
    };
    const ARTIST: Credit<'static> = Credit {
        role: Role::Artist,
        position: 1,
        source: Origin::Embedded,
        label: "A & B, Jr.",
    };
    const ROW: Display<'static> = Display {
        visit: VISIT,
        slot: 7,
        schema: 1,
        track: "0123456789abcdef0123456789abcdef",
        version: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        source: Origin::Embedded,
        title: Some("Délta \"夜\"\\x\u{2028}a\u{2029}b"),
        album: Some("I"),
        edition: None,
        release_version: Some("Studio"),
        date: Some("2025-09"),
        original_date: None,
        year: Some("2025"),
        disc_number: None,
        track_number: Some("2/9"),
        credits: &[
            ARTIST,
            Credit {
                position: 2,
                ..ARTIST
            },
        ],
        unavailable: &[
            Role::AlbumArtist,
            Role::Performer,
            Role::Composer,
            Role::Arranger,
        ],
        art: Some(Picture {
            origin: Origin::External,
            source_sha256: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
            pixels_sha256: "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
            width: 128,
            height: 96,
        }),
    };

    // Fixed bytes, independent of the comparison implementation.
    const DOC: &str = concat!(
        r#"{"album":"I","art":{"bytes":36864,"format":"rgb8-srgb","height":96,"origin":"external","#,
        r#""revision":"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd","#,
        r#""source":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","width":128},"credits":["#,
        r#"{"label":"A & B, Jr.","position":1,"role":"artist","source":"embedded"},"#,
        r#"{"label":"A & B, Jr.","position":2,"role":"artist","source":"embedded"}],"#,
        r#""date":"2025-09","discNumber":null,"edition":null,"originalDate":null,"releaseVersion":"Studio","#,
        r#""schema":1,"source":"embedded","title":"Délta \"夜\"\\x\u2028a\u2029b","#,
        r#""track":"0123456789abcdef0123456789abcdef","trackNumber":"2/9","#,
        r#""unavailable":["albumArtist","performer","composer","arranger"],"#,
        r#""version":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","year":"2025"}"#,
    );

    fn cache() -> Cache<'static> {
        Cache::new(VISIT, Instant::now() + Duration::from_secs(60)).unwrap()
    }

    fn deny(_: Display<'_>) {
        panic!("unexpected display");
    }

    #[test]
    fn exact_wire_text_and_art() {
        let mut worker = cache();
        let mut shown = 0;
        let mut checks = 0;
        assert!(worker.present_document(
            DOC.as_bytes(),
            VISIT,
            7,
            || {
                checks += 1;
                Some(ROW)
            },
            |d| {
                assert!(d == ROW);
                shown += 1;
            }
        ));
        assert_eq!((checks, shown), (2, 1));
        let text = Display { art: None, ..ROW };
        let mut bytes = DOC.to_owned();
        let start = DOC.find("{\"bytes\"").unwrap();
        let end = DOC.find(",\"credits\"").unwrap();
        bytes.replace_range(start..end, "null");
        assert!(worker.present_document(
            bytes.as_bytes(),
            VISIT,
            7,
            || Some(text),
            |d| assert!(d == text)
        ));
        assert!(!worker.present_document(bytes.as_bytes(), VISIT, 7, || Some(ROW), deny));
    }

    #[test]
    fn reject_changed_or_noncanonical_bytes() {
        let mut worker = cache();
        let mut refuse = |bytes: &[u8]| {
            assert!(!worker.present_document(bytes, VISIT, 7, || Some(ROW), deny));
        };
        for (from, to) in [
            (r#""album":"I""#, r#""album":"I","album":"I""#),
            ("{\"album\"", "{\"extra\":null,\"album\""),
            ("{\"album\"", "{ \"album\""),
            (
                r#""discNumber":null,"edition":null"#,
                r#""edition":null,"discNumber":null"#,
            ),
            (r#""originalDate":null,"#, ""),
            ("Délta", r#"D\u00e9lta"#),
            ("2/9", r#"2\/9"#),
            (r#"\u2028"#, "\u{2028}"),
            ("\"schema\":1", "\"schema\":1.0"),
            ("\"position\":2", "\"position\":1"),
            ("36864", "36865"),
            ("external", "embedded"),
            ("rgb8-srgb", "rgba"),
        ] {
            let changed = DOC.replacen(from, to, 1);
            assert_ne!(changed, DOC);
            refuse(changed.as_bytes());
        }
        let mut bytes = DOC.as_bytes().to_vec();
        for i in 0..bytes.len() {
            refuse(&bytes[..i]);
            bytes[i] ^= 1;
            refuse(&bytes);
            bytes[i] ^= 1;
        }
        bytes.push(b'\n');
        refuse(&bytes);
        bytes[0] = 255;
        refuse(&bytes);
        refuse(&[0; 32769]);
    }

    #[test]
    fn require_current_visit_slot_and_commit_approval() {
        let mut worker = cache();
        let doc = DOC.as_bytes();
        let foreign = Visit {
            visit: "visit-2",
            ..VISIT
        };
        assert!(!worker.present_document(doc, foreign, 7, || Some(ROW), deny));
        assert!(!worker.present_document(doc, VISIT, 6, || Some(ROW), deny));
        assert!(!worker.present_document(doc, VISIT, 7, || None, deny));
        assert!(!worker.present_document(&[], VISIT, 7, || panic!(), deny));
        assert!(!worker.present_document(&[0; 32769], VISIT, 7, || panic!(), deny));
        assert!(!worker.present_document(doc, VISIT, 32, || panic!(), deny));
        for second in [
            None,
            Some(Display { slot: 3, ..ROW }),
            Some(Display {
                visit: foreign,
                ..ROW
            }),
        ] {
            let mut evidence = [Some(ROW), second].into_iter();
            assert!(!worker.present_document(doc, VISIT, 7, || evidence.next().unwrap(), deny));
            assert_eq!(evidence.len(), 0);
        }
        let invalid = Display {
            source: Origin::External,
            ..ROW
        };
        assert!(!worker.present_document(doc, VISIT, 7, || Some(invalid), deny));
        worker.retire();
        assert!(!worker.present_document(doc, VISIT, 7, || panic!(), deny));
    }
}
