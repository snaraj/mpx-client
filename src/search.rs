//! A bounded, visit-local filter for the three displayed fields. A match
//! is only a position in the supplied table. It never identifies a source
//! or authorizes a recording.
//!
//! Expressions compile to a position automaton. Each consuming atom owns
//! one bit, so even nested repetitions have a finite, nonrecursive scan.
//! The caller supplies normalized, case-folded text for both modes.

const ROWS: usize = 66 * 32;
const POSITIONS: usize = u128::BITS as usize;
const MAX_DEPTH: u8 = 16;
const LIMIT: usize = 32 * 1024 * 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Error {
    Syntax,
    Complex,
    Input,
}

type Result<T> = std::result::Result<T, Error>;

#[derive(Default, Clone, Copy)]
struct Part {
    first: u128,
    last: u128,
    empty: bool,
}

enum Atom {
    Start,
    End,
    Any,
    Char(char),
    Class(bool, Vec<(char, char)>),
    Digit,
    Space,
    Word,
}
impl Atom {
    fn accepts(&self, c: char) -> bool {
        match self {
            Self::Start | Self::End => false,
            Self::Any => true,
            Self::Char(v) => c == *v,
            Self::Digit => c.is_ascii_digit(),
            Self::Space => c.is_whitespace(),
            Self::Word => c.is_alphanumeric() || c == '_',
            Self::Class(negative, ranges) => {
                ranges.iter().any(|&(a, b)| a <= c && c <= b) != *negative
            }
        }
    }
}

struct Pattern {
    atoms: Vec<Atom>,
    next: [u128; POSITIONS],
    ascii: [u128; 128],
    start: u128,
    end: u128,
    root: Part,
}

fn bits(mut mask: u128, mut f: impl FnMut(usize)) {
    while mask != 0 {
        f(mask.trailing_zeros() as usize);
        mask &= mask - 1;
    }
}

struct Parser<'a> {
    input: std::iter::Peekable<std::str::Chars<'a>>,
    graph: Pattern,
}

impl Parser<'_> {
    fn take(&mut self, c: char) -> bool {
        self.input.next_if_eq(&c).is_some()
    }

    fn class_char(&mut self) -> Result<char> {
        match self.input.next().ok_or(Error::Syntax)? {
            '\\' => self
                .input
                .next()
                .filter(|c| !c.is_alphanumeric())
                .ok_or(Error::Syntax),
            ']' | '[' => Err(Error::Syntax),
            c => Ok(c),
        }
    }

    fn class(&mut self) -> Result<Atom> {
        let negative = self.take('^');
        let mut ranges = Vec::new();
        loop {
            let a = self.class_char()?;
            let b = if self.input.peek() == Some(&'-') && self.input.clone().nth(1) != Some(']') {
                self.input.next();
                self.class_char()?
            } else {
                a
            };
            if b < a {
                return Err(Error::Syntax);
            }
            ranges.push((a, b));
            if self.take(']') {
                return Ok(Atom::Class(negative, ranges));
            }
        }
    }

    fn position(&mut self, c: char) -> Result<Part> {
        let atom = match c {
            '.' => Atom::Any,
            '^' => Atom::Start,
            '$' => Atom::End,
            '[' => self.class()?,
            '\\' => match self.input.next().ok_or(Error::Syntax)? {
                'd' => Atom::Digit,
                'w' => Atom::Word,
                's' => Atom::Space,
                v if !v.is_alphanumeric() => Atom::Char(v),
                _ => return Err(Error::Syntax),
            },
            ']' | '*' | '+' | '?' | '{' | '}' => return Err(Error::Syntax),
            v => Atom::Char(v),
        };
        let pos = self.graph.atoms.len();
        if pos == POSITIONS {
            return Err(Error::Complex);
        }
        let bit = 1u128 << pos;
        match atom {
            Atom::Start => self.graph.start |= bit,
            Atom::End => self.graph.end |= bit,
            Atom::Char(x) if x.is_ascii() => self.graph.ascii[x as usize] |= bit,
            _ => {
                for (i, mask) in self.graph.ascii.iter_mut().enumerate() {
                    if atom.accepts(i as u8 as char) {
                        *mask |= bit;
                    }
                }
            }
        }
        self.graph.atoms.push(atom);
        Ok(Part {
            first: bit,
            last: bit,
            empty: false,
        })
    }

    fn expression(&mut self, depth: u8) -> Result<Part> {
        if depth > MAX_DEPTH {
            return Err(Error::Complex);
        }
        let mut choice = Part::default();
        loop {
            let mut seq = Part {
                empty: true,
                ..Part::default()
            };
            while let Some(c) = self.input.next_if(|c| !matches!(c, ')' | '|')) {
                let mut term = if c == '(' {
                    let inner = self.expression(depth + 1)?;
                    if !self.take(')') {
                        return Err(Error::Syntax);
                    }
                    inner
                } else {
                    self.position(c)?
                };
                if let Some(q) = self.input.next_if(|v| matches!(v, '*' | '+' | '?')) {
                    if matches!(c, '^' | '$') {
                        return Err(Error::Syntax);
                    }
                    if q != '?' {
                        bits(term.last, |i| self.graph.next[i] |= term.first);
                    }
                    term.empty |= q != '+';
                }
                bits(seq.last, |i| self.graph.next[i] |= term.first);
                if seq.empty {
                    seq.first |= term.first;
                }
                seq.last = term.last | if term.empty { seq.last } else { 0 };
                seq.empty &= term.empty;
            }
            if seq.first == 0 {
                return Err(Error::Syntax);
            }
            choice.first |= seq.first;
            choice.last |= seq.last;
            choice.empty |= seq.empty;
            if !self.take('|') {
                return Ok(choice);
            }
        }
    }
}

impl Pattern {
    fn compile(expr: &str) -> Result<Self> {
        let mut parser = Parser {
            input: expr.chars().peekable(),
            graph: Self {
                atoms: vec![],
                next: [0; POSITIONS],
                ascii: [0; 128],
                start: 0,
                end: 0,
                root: Part::default(),
            },
        };
        parser.graph.root = parser.expression(0)?;
        if parser.input.next().is_some() {
            return Err(Error::Syntax);
        }
        Ok(parser.graph)
    }

    // Anchors consume no character. Close the set of reachable assertions
    // once per boundary, even for repeated anchors and nullable loops.
    fn boundary(&self, active: &mut u128, assertions: u128) -> bool {
        let mut remaining = assertions;
        loop {
            let hit = *active & remaining;
            if hit == 0 {
                return false;
            }
            if hit & self.root.last != 0 {
                return true;
            }
            remaining &= !hit;
            bits(hit, |i| *active |= self.next[i]);
        }
    }

    fn matches(&self, field: &str) -> bool {
        if self.root.empty {
            return true;
        }
        let mut active = self.root.first;
        if field.is_empty() {
            return self.boundary(&mut active, self.start | self.end);
        }
        if self.boundary(&mut active, self.start) {
            return true;
        }
        // A prefix anchored at the start cannot restart halfway through
        // a label. Stop as soon as its last candidate has failed.
        let restart = self.root.first & !self.start;
        for c in field.chars() {
            let mask = if c.is_ascii() {
                self.ascii[c as usize]
            } else {
                let mut mask = 0;
                for (i, atom) in self.atoms.iter().enumerate() {
                    if atom.accepts(c) {
                        mask |= 1u128 << i;
                    }
                }
                mask
            };
            let hit = active & mask;
            if hit & self.root.last != 0 {
                return true;
            }
            active = restart;
            bits(hit, |i| active |= self.next[i]);
            if active == 0 {
                return false;
            }
        }
        self.boundary(&mut active, self.end)
    }
}

/// Input is UTF-8 with exactly three NUL-terminated fields per row, in
/// title, artist, album order. Output bits 1, 2 and 4 identify matches.
/// Reject malformed input before modifying any caller-owned result.
pub fn filter(query: &str, regex: bool, table: &[u8], output: &mut [u8]) -> Result<()> {
    if output.len() > ROWS
        || table.len() > LIMIT
        || query.len() > 2048
        || query.chars().any(char::is_control)
    {
        return Err(Error::Input);
    }
    let text = std::str::from_utf8(table).map_err(|_| Error::Input)?;
    if !text.ends_with('\0') || text.bytes().filter(|&b| b == 0).count() != 3 * output.len() {
        return Err(Error::Input);
    }
    let pattern = if regex && !query.is_empty() {
        Some(Pattern::compile(query)?)
    } else {
        None
    };
    for (index, value) in text.split_terminator('\0').enumerate() {
        let yes = match &pattern {
            Some(re) => re.matches(value),
            None => value.contains(query),
        };
        if index.is_multiple_of(3) {
            output[index / 3] = 0;
        }
        if yes {
            output[index / 3] |= 1 << (index % 3);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn masks(query: &str, regex: bool) -> [u8; 3] {
        let mut out = [255; 3];
        filter(
            query,
            regex,
            b"a+b\0echo\0first\0alpha 2\0echo\0a+b\0a+b\0\0\0",
            &mut out,
        )
        .unwrap();
        out
    }

    #[test]
    fn literal_and_expression_preserve_field_and_duplicate_identity() {
        assert_eq!(masks("a+b", false), [1, 4, 1]);
        assert_eq!(masks(r"^a\+b$", true), [1, 4, 1]);
        assert_eq!(masks("a+b", true), [0, 0, 0]);
        assert_eq!(masks(r"^(echo|[a-f]+irst|a.+\s\d)$", true), [6, 3, 0]);
        assert_eq!(masks(r"^\w+$", true), [6, 2, 0]);
        assert_eq!(masks("^$", true), [0, 0, 6]);
        assert_eq!(masks("^a[^0-9]*$", true), [1, 4, 1]);
        assert_eq!(masks("a?b", true), [1, 4, 1]);
        assert_eq!(masks("a.*echo", true), [0; 3]);
        assert_eq!(masks("", true), [7; 3]);
        assert_eq!(masks(".*", true), [7; 3]);
    }

    #[test]
    fn unicode_and_nested_alternatives() {
        for (pattern, text, hit) in [
            ("^((ab|c)?d)+$", "abcdd", false),
            ("^((ab|c)?d)+$", "abdcdd", true),
            ("^a(bc)?d$", "ad", true),
            ("^(b?a*)+z$", "z", true),
            ("^(b?a*)+z$", "acbz", false),
            ("^(中|[α-γ])+$", "γ中α", true),
            ("^.$", "🎹", true),
            ("^.$", "🎹α", false),
            ("^^a$$", "a", true),
            ("(^)+a($)+", "a", true),
            ("($^)+", "", true),
            ("^a", "aa", true),
            ("^a", "ba", false),
            ("a$|^b", "za", true),
            ("a$|^b", "zb", false),
            ("^(a|b$)*$", "aba", false),
            (r"^(x\.|x\+)$", "x+", true),
        ] {
            assert_eq!(
                Pattern::compile(pattern).unwrap().matches(text),
                hit,
                "{pattern}"
            );
        }
        let re = Pattern::compile("(a+)+$").unwrap();
        assert!(!re.matches(&("a".repeat(64000) + "!")));
        assert!(
            Pattern::compile(&"a".repeat(128))
                .unwrap()
                .matches(&"a".repeat(128))
        );
    }

    #[test]
    fn reject_incomplete_or_oversized_patterns_without_writing() {
        let mut out = [33];
        for p in [
            "(", "[a", "x)", "x|", "[z-a]", "*a", "\\", "^?", "a**", "{5}", "()", "\\1",
        ] {
            assert_eq!(
                filter(p, true, b"a\0b\0c\0", &mut out),
                Err(Error::Syntax),
                "{p}"
            );
        }
        for p in ["a".repeat(129), "(".repeat(17)] {
            assert_eq!(
                filter(&p, true, b"a\0b\0c\0", &mut out),
                Err(Error::Complex)
            );
        }
        for table in [
            &b"a\0b\0"[..],
            b"a\0b\0c\0trailing",
            b"\xff\0\0\0",
            b"\0\0\0\0",
        ] {
            assert_eq!(filter("a", false, table, &mut out), Err(Error::Input));
        }
        assert_eq!(
            filter("a\n", false, b"a\0b\0c\0", &mut out),
            Err(Error::Input)
        );
        assert_eq!(out, [33]);
    }

    #[test]
    fn full_visit_repeat_refine_and_backspace() {
        let mut table = String::new();
        for i in 0..2029 {
            table.push_str(&format!("cut {i}\0echo\0set {}\0", i / 8));
        }
        let mut out = vec![0; 2029];
        for (q, regex, count) in [
            ("cut 2", false, 140),
            ("cut 20", false, 40),
            ("cut 202", false, 10),
            ("cut 2028", false, 1),
            ("cut 2", false, 140),
            ("^cut 202[0-8]$", true, 9),
            ("^echo$", true, 2029),
        ] {
            filter(q, regex, table.as_bytes(), &mut out).unwrap();
            assert_eq!(out.iter().filter(|&&m| m != 0).count(), count, "{q}");
        }
    }
}
