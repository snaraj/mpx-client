//! Host-driven, opt-in artwork worker. No audio access, file paths, image
//! decoding or grant issuance. The host serializes admissions, presentation
//! and retirement, and performs cancellable fetches outside that sequence.
use crate::contract::{digest, identifier};
use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Instant;

pub const EDGE: u16 = 128;
pub const MAX_BYTES: usize = EDGE as usize * EDGE as usize * 3;
pub const SLOTS: usize = 16;
pub const OUTSTANDING: usize = 2;

/// One separately approved preview visit with a pinned publication.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Visit<'a> {
    pub device: &'a str,
    pub library: &'a str,
    pub publication: &'a str,
    pub visit: &'a str,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Origin {
    Embedded,
    External,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Picture<'a> {
    pub origin: Origin,
    pub source_sha256: &'a str,
    pub pixels_sha256: &'a str,
    pub width: u16,
    pub height: u16,
}

impl Picture<'_> {
    fn valid(self) -> bool {
        (1..=EDGE).contains(&self.width)
            && (1..=EDGE).contains(&self.height)
            && digest(self.source_sha256)
            && digest(self.pixels_sha256)
    }

    // Only used on admitted pictures, including when validating a reply.
    fn bytes(self) -> usize {
        usize::from(self.width) * usize::from(self.height) * 3
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Row<'a> {
    pub visit: Visit<'a>,
    pub track: &'a str,
    pub version: &'a str,
    pub picture: Picture<'a>,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Priority {
    Visible,
    Nearby,
}

/// Opaque identity for one admission, even when another tile looks identical.
pub struct Tile<'a>(Arc<Row<'a>>);

/// Each dispatch transfers ownership of exactly one completion to the host.
pub struct Fetch<'a>(Arc<Row<'a>>);

pub struct Completion<'a> {
    request: Arc<Row<'a>>,
    pixels: Option<Box<[u8]>>,
}

impl<'a> Fetch<'a> {
    pub fn row(&self) -> Row<'a> {
        *self.0
    }

    /// Use the trusted host SHA-256 function on the received RGB bytes.
    /// The independently parsed response must describe this exact request.
    pub fn check(
        self,
        reply: Row<'_>,
        rgb: &[u8],
        sha256: impl FnOnce(&[u8]) -> String,
    ) -> Completion<'a> {
        let picture = self.0.picture;
        let valid = reply == *self.0
            && rgb.len() == picture.bytes()
            && sha256(rgb) == picture.pixels_sha256;
        Completion {
            request: self.0,
            pixels: valid.then(|| rgb.into()),
        }
    }

    /// Acknowledge a stopped, cancelled or failed transfer.
    pub fn failed(self) -> Completion<'a> {
        Completion {
            request: self.0,
            pixels: None,
        }
    }
}

pub struct Cache<'a> {
    visit: Visit<'a>,
    deadline: Option<Instant>,
    wanted: VecDeque<(Arc<Row<'a>>, Priority)>,
    running: Vec<Arc<Row<'a>>>,
    images: VecDeque<(Picture<'a>, Box<[u8]>)>,
}

impl<'a> Cache<'a> {
    /// The host authenticates the visit and supplies a local monotonic cutoff.
    /// Always construct a fresh worker on replacement, even on the same source.
    pub fn new(visit: Visit<'a>, deadline: Instant) -> Option<Self> {
        let now = Instant::now();
        if !identifier(visit.device)
            || !identifier(visit.library)
            || !identifier(visit.visit)
            || !digest(visit.publication)
            || deadline <= now
            || deadline.duration_since(now) > std::time::Duration::from_secs(300)
        {
            return None;
        }
        Some(Self {
            visit,
            deadline: Some(deadline),
            wanted: VecDeque::with_capacity(SLOTS),
            running: Vec::with_capacity(OUTSTANDING),
            images: VecDeque::with_capacity(SLOTS),
        })
    }

    /// Irreversible. The host also interrupts outstanding transport work
    /// and clears its own visible pixels on expiry, withdrawal or replacement.
    pub fn retire(&mut self) {
        self.deadline = None;
        self.wanted.clear();
        self.running.clear();
        self.images.clear();
    }

    fn live(&mut self) -> bool {
        if self.deadline.is_some_and(|end| Instant::now() < end) {
            return true;
        }
        self.retire();
        false
    }

    /// Trusted host input only. Require a separate current approval for
    /// every association, even if another track has identical artwork.
    /// A visible tile can displace the oldest nearby tile at capacity.
    pub fn admit(&mut self, row: Row<'a>, priority: Priority) -> Option<Tile<'a>> {
        if !self.live()
            || row.visit != self.visit
            || row.track.len() != 32
            || !row
                .track
                .bytes()
                .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
            || !digest(row.version)
            || !row.picture.valid()
        {
            return None;
        }
        // Conflicting live associations for one copy require a new visit.
        if self
            .wanted
            .iter()
            .any(|(r, _)| r.track == row.track && **r != row)
        {
            self.retire();
            return None;
        }
        if self.wanted.len() == SLOTS {
            if priority == Priority::Nearby {
                return None;
            }
            let i = self
                .wanted
                .iter()
                .position(|(_, p)| *p == Priority::Nearby)?;
            self.wanted.remove(i);
        }
        let ticket = Arc::new(row);
        self.wanted.push_back((Arc::clone(&ticket), priority));
        Some(Tile(ticket))
    }

    /// Stop presenting this admission. A transfer still owns its slot
    /// until the host acknowledges completion or cancellation.
    pub fn cancel(&mut self, tile: &Tile<'_>) {
        if self.live() {
            self.wanted.retain(|(r, _)| !Arc::ptr_eq(r, &tile.0));
        }
    }

    fn current(&self, ticket: &Arc<Row<'_>>) -> bool {
        self.wanted.iter().any(|(r, _)| Arc::ptr_eq(r, ticket))
    }

    /// Coalesce identical pictures only inside this visit. Preserve arrival
    /// order among equally urgent misses. A cache hit needs no transport.
    pub fn dispatch(&mut self) -> Option<Fetch<'a>> {
        if !self.live() || self.running.len() == OUTSTANDING {
            return None;
        }
        let (next, _) = self
            .wanted
            .iter()
            .filter(|(r, _)| {
                !self.images.iter().any(|(p, _)| *p == r.picture)
                    && !self.running.iter().any(|other| other.picture == r.picture)
            })
            .min_by_key(|(_, p)| *p)?;
        self.running.push(Arc::clone(next));
        Some(Fetch(Arc::clone(next)))
    }

    /// Check before starting work and interrupt the host transport when
    /// this becomes false. The completion is checked again on return.
    pub fn active(&mut self, fetch: &Fetch<'_>) -> bool {
        self.live() && self.current(&fetch.0)
    }

    /// Return exactly one completion per dispatch. A malformed reply drops
    /// that demand and its aliases. A fresh admission is required to retry.
    pub fn finish(&mut self, completion: Completion<'a>) -> bool {
        let ticket = completion.request;
        if !self.live() {
            return false;
        }
        let Some(slot) = self.running.iter().position(|r| Arc::ptr_eq(r, &ticket)) else {
            return false;
        };
        self.running.swap_remove(slot);
        if !self.current(&ticket) {
            return false;
        }
        let Some(pixels) = completion.pixels else {
            self.wanted.retain(|(r, _)| r.picture != ticket.picture);
            return false;
        };
        // At most SLOTS live demands, one of which is this miss. Never
        // displace a wanted picture and create a cycle of speculative reads.
        if self.images.len() == SLOTS {
            let Some(i) = self
                .images
                .iter()
                .position(|(picture, _)| !self.wanted.iter().any(|(r, _)| r.picture == *picture))
            else {
                return false;
            };
            self.images.remove(i);
        }
        self.images.push_back((ticket.picture, pixels));
        true
    }

    /// Synchronous final presentation only. Never queue a later assignment
    /// from this callback. Keep a neutral placeholder on a miss.
    pub fn present(&mut self, tile: &Tile<'_>, show: impl FnOnce(Row<'_>, &[u8])) -> bool {
        if !self.live() || !self.current(&tile.0) {
            return false;
        }
        let Some(i) = self.images.iter().position(|(p, _)| *p == tile.0.picture) else {
            return false;
        };
        let image = self.images.remove(i).unwrap();
        show(*tile.0, &image.1);
        self.images.push_back(image);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    const VISIT: Visit<'static> = Visit {
        device: "demo-1",
        library: "demo",
        publication: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        visit: "trial",
    };
    const RGB: [u8; 3] = [1, 2, 3];
    static FULL: [u8; MAX_BYTES] = [0; MAX_BYTES];
    const SMALL_HASH: &str = "039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81";
    const FULL_HASH: &str = "2aae7dc846aaf25f1cadf55f1666862046c6db9d65d84bdc07fa039dac405606";
    const BASE: Row<'static> = Row {
        visit: VISIT,
        track: "123456789abcdef0123456789abcdef0",
        version: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        picture: Picture {
            origin: Origin::Embedded,
            source_sha256: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
            pixels_sha256: SMALL_HASH,
            width: 1,
            height: 1,
        },
    };

    // Independently computed SHA-256 for the two exact synthetic payloads.
    fn hashes(bytes: &[u8]) -> String {
        match bytes {
            b"\x01\x02\x03" => SMALL_HASH.to_owned(),
            pixels if pixels == FULL => FULL_HASH.to_owned(),
            _ => String::new(),
        }
    }

    fn deadline() -> Instant {
        Instant::now() + Duration::from_secs(300)
    }

    fn worker<'a>() -> Cache<'a> {
        Cache::new(VISIT, deadline()).unwrap()
    }

    fn other() -> Row<'static> {
        Row {
            track: "123456789abcdef0123456789abcdef1",
            ..BASE
        }
    }

    #[test]
    fn distinct_admissions_share_pixels_only_in_the_same_visit() {
        let mut cache = worker();
        let first = cache.admit(BASE, Priority::Nearby).unwrap();
        let second = cache.admit(other(), Priority::Visible).unwrap();
        let fetch = cache.dispatch().unwrap();
        assert!(fetch.row() == other());
        assert!(cache.active(&fetch));
        assert!(cache.dispatch().is_none());
        assert!(cache.finish(fetch.check(other(), &RGB, hashes)));
        assert!(cache.present(&first, |r, pixels| {
            assert!(r == BASE);
            assert_eq!(pixels, RGB);
        }));
        cache.cancel(&first);
        assert!(!cache.present(&first, |_, _| panic!()));
        assert!(cache.present(&second, |r, _| assert!(r == other())));
        let mut replacement = worker();
        let renewed = replacement.admit(other(), Priority::Visible).unwrap();
        let fetch = replacement.dispatch().unwrap();
        assert!(replacement.finish(fetch.check(other(), &RGB, hashes)));
        assert!(!replacement.present(&second, |_, _| panic!()));
        assert!(!cache.present(&renewed, |_, _| panic!()));
        let conflicting = Row {
            version: VISIT.publication,
            ..other()
        };
        assert!(cache.admit(conflicting, Priority::Visible).is_none());
        assert!(!cache.present(&second, |_, _| panic!()));
    }

    #[test]
    fn authorization_and_geometry_precede_fetch() {
        assert!(Cache::new(VISIT, deadline() + Duration::from_secs(2)).is_none());
        for bad in [
            Visit {
                device: "",
                ..VISIT
            },
            Visit {
                visit: "bad id",
                ..VISIT
            },
            Visit {
                library: &"z".repeat(65),
                ..VISIT
            },
            Visit {
                publication: &"A".repeat(64),
                ..VISIT
            },
        ] {
            assert!(Cache::new(bad, deadline()).is_none());
        }
        assert!(Cache::new(VISIT, Instant::now()).is_none());
        let mut cache = worker();
        for bad in [
            Row {
                visit: Visit {
                    device: "other",
                    ..VISIT
                },
                ..BASE
            },
            Row {
                visit: Visit {
                    library: "other",
                    ..VISIT
                },
                ..BASE
            },
            Row {
                visit: Visit {
                    publication: FULL_HASH,
                    ..VISIT
                },
                ..BASE
            },
            Row {
                visit: Visit {
                    visit: "other",
                    ..VISIT
                },
                ..BASE
            },
            Row { track: "1", ..BASE },
            Row {
                track: "123456789abcdef0123456789abcdefA",
                ..BASE
            },
            Row {
                version: "short",
                ..BASE
            },
            Row {
                picture: Picture {
                    source_sha256: "",
                    ..BASE.picture
                },
                ..BASE
            },
            Row {
                picture: Picture {
                    pixels_sha256: "",
                    ..BASE.picture
                },
                ..BASE
            },
            Row {
                picture: Picture {
                    width: 0,
                    ..BASE.picture
                },
                ..BASE
            },
            Row {
                picture: Picture {
                    height: 129,
                    ..BASE.picture
                },
                ..BASE
            },
        ] {
            assert!(cache.admit(bad, Priority::Visible).is_none());
        }
        assert!(cache.dispatch().is_none());
    }

    #[test]
    fn refuse_relabelled_corrupt_and_unbounded_replies() {
        for (row, bytes) in [
            (other(), RGB.as_slice()),
            (
                Row {
                    visit: Visit {
                        device: "other",
                        ..VISIT
                    },
                    ..BASE
                },
                &RGB,
            ),
            (
                Row {
                    version: FULL_HASH,
                    ..BASE
                },
                &RGB,
            ),
            (
                Row {
                    picture: Picture {
                        origin: Origin::External,
                        ..BASE.picture
                    },
                    ..BASE
                },
                &RGB,
            ),
            (
                Row {
                    picture: Picture {
                        source_sha256: FULL_HASH,
                        ..BASE.picture
                    },
                    ..BASE
                },
                &RGB,
            ),
            (
                Row {
                    picture: Picture {
                        pixels_sha256: FULL_HASH,
                        ..BASE.picture
                    },
                    ..BASE
                },
                &RGB,
            ),
            (
                Row {
                    picture: Picture {
                        width: 2,
                        ..BASE.picture
                    },
                    ..BASE
                },
                &RGB,
            ),
            (BASE, &RGB[..2]),
            (BASE, &[1, 2, 3, 4]),
            (BASE, &[0; MAX_BYTES + 1]),
        ] {
            let mut cache = worker();
            let tile = cache.admit(BASE, Priority::Visible).unwrap();
            let fetch = cache.dispatch().unwrap();
            let reply = fetch.check(row, bytes, |_| panic!("unexpected hashing"));
            assert!(!cache.finish(reply));
            assert!(!cache.present(&tile, |_, _| panic!()));
            assert!(cache.dispatch().is_none());
        }
        let mut cache = worker();
        let tile = cache.admit(BASE, Priority::Visible).unwrap();
        let fetch = cache.dispatch().unwrap();
        assert!(!cache.finish(fetch.check(BASE, &[1, 2, 4], hashes)));
        assert!(!cache.present(&tile, |_, _| panic!()));
    }

    #[test]
    fn retire_discards_warm_pending_and_already_verified_pixels() {
        for expire in [false, true] {
            let mut cache = worker();
            let tile = cache.admit(BASE, Priority::Visible).unwrap();
            let fetch = cache.dispatch().unwrap();
            assert!(cache.finish(fetch.check(BASE, &RGB, hashes)));
            let other = Row {
                picture: Picture {
                    origin: Origin::External,
                    ..BASE.picture
                },
                ..other()
            };
            let second = cache.admit(other, Priority::Visible).unwrap();
            let reply = cache.dispatch().unwrap().check(other, &RGB, hashes);
            if expire {
                cache.deadline = Some(Instant::now());
            } else {
                cache.retire();
            }
            assert!(!cache.present(&tile, |_, _| panic!()));
            assert!(!cache.finish(reply));
            assert!(!cache.present(&second, |_, _| panic!()));
            assert!(cache.admit(BASE, Priority::Visible).is_none());
            assert!(cache.images.is_empty() && cache.running.is_empty() && cache.wanted.is_empty());
        }
    }

    #[test]
    fn foreign_completion_cannot_consume_an_identical_fresh_request() {
        let mut old = worker();
        old.admit(BASE, Priority::Visible).unwrap();
        let delayed = old.dispatch().unwrap();
        let mut cache = worker();
        let current = cache.admit(BASE, Priority::Visible).unwrap();
        let request = cache.dispatch().unwrap();
        assert!(!cache.active(&delayed));
        assert!(!cache.finish(delayed.check(BASE, &RGB, hashes)));
        assert!(!cache.present(&current, |_, _| panic!()));
        assert!(cache.finish(request.check(BASE, &RGB, hashes)));
        assert!(cache.present(&current, |_, pixels| assert_eq!(pixels, RGB)));
    }

    #[test]
    fn expiry_at_commit_discards_a_verified_result() {
        let mut cache = worker();
        cache.admit(BASE, Priority::Visible).unwrap();
        let completion = cache.dispatch().unwrap().check(BASE, &RGB, hashes);
        cache.deadline = Some(Instant::now());
        assert!(!cache.finish(completion));
        assert!(cache.images.is_empty() && cache.running.is_empty());
    }

    #[test]
    fn slow_cancellations_hold_slots_and_never_restore_an_old_tile() {
        let mut cache = worker();
        let extra = Row {
            picture: Picture {
                source_sha256: FULL_HASH,
                ..BASE.picture
            },
            ..other()
        };
        let nearby = cache.admit(extra, Priority::Nearby).unwrap();
        let pending = cache.dispatch().unwrap();
        cache.cancel(&nearby);
        for _ in 0..2_000 {
            let tile = cache.admit(BASE, Priority::Visible).unwrap();
            let fetch = cache.dispatch().unwrap();
            cache.cancel(&tile);
            assert!(!cache.active(&fetch));
            let retry = cache.admit(BASE, Priority::Visible).unwrap();
            assert!(cache.dispatch().is_none());
            assert!(!cache.finish(fetch.check(BASE, &RGB, hashes)));
            assert!(!cache.present(&retry, |_, _| panic!()));
            cache.cancel(&retry);
        }
        assert!(!cache.finish(pending.failed()));
        assert!(cache.running.is_empty() && cache.images.is_empty());
    }

    #[test]
    fn rapid_scroll_stays_bounded_and_reuses_the_recent_window() {
        let keys: Vec<_> = (0..2048)
            .map(|i| (format!("{i:032x}"), format!("{i:064x}")))
            .collect();
        let row = |i: usize| Row {
            track: &keys[i].0,
            picture: Picture {
                width: EDGE,
                height: EDGE,
                pixels_sha256: FULL_HASH,
                source_sha256: &keys[i].1,
                ..BASE.picture
            },
            ..BASE
        };
        let mut cache = worker();
        let mut near = Vec::new();
        for i in 0..SLOTS {
            near.push(cache.admit(row(i), Priority::Nearby).unwrap());
        }
        assert!(cache.admit(row(SLOTS), Priority::Nearby).is_none());
        let visible = cache.admit(row(SLOTS), Priority::Visible).unwrap();
        let first = cache.dispatch().unwrap();
        assert!(first.row() == row(SLOTS));
        assert!(!cache.current(&near[0].0));
        let second = cache.dispatch().unwrap();
        assert!(second.row() == row(1));
        assert!(cache.dispatch().is_none());
        cache.cancel(&visible);
        assert!(!cache.finish(first.failed()));
        assert!(!cache.finish(second.failed()));
        for tile in near {
            cache.cancel(&tile);
        }
        for i in 0..keys.len() {
            let tile = cache.admit(row(i), Priority::Visible).unwrap();
            let request = cache.dispatch().unwrap();
            assert!(cache.finish(request.check(row(i), &FULL, hashes)));
            assert!(cache.images.len() <= SLOTS);
            cache.cancel(&tile);
        }
        assert_eq!(
            cache.images.iter().map(|(_, b)| b.len()).sum::<usize>(),
            786_432
        );
        for i in (keys.len() - SLOTS..keys.len()).cycle().take(2048) {
            let tile = cache.admit(row(i), Priority::Visible).unwrap();
            assert!(cache.dispatch().is_none());
            assert!(cache.present(&tile, |r, bytes| {
                assert!(r == row(i));
                assert_eq!(bytes.len(), MAX_BYTES);
            }));
            cache.cancel(&tile);
        }
    }
}
