//! Producer-only observations. No user data, I/O or formatting during playback.
//! The caller opts in for one play and receives one completed snapshot.
use std::io;
use std::time::Instant;

pub(super) struct Trace {
    start: Instant,
    rows: [(&'static str, u32); 12],
    count: usize,
    lost: usize,
    step: &'static str,
}

impl Trace {
    pub(super) fn new() -> Self {
        Self {
            start: Instant::now(),
            rows: [("", 0); 12],
            count: 0,
            lost: 0,
            step: "input.open",
        }
    }

    fn ms(&self) -> u32 {
        self.start.elapsed().as_millis().min(i32::MAX as u128) as u32
    }

    pub(super) fn mark(&mut self, event: &'static str) {
        if self.count < self.rows.len() {
            self.rows[self.count] = (event, self.ms());
            self.count += 1;
        } else {
            self.lost += 1;
        }
    }

    pub(super) fn step(&mut self, stage: &'static str) {
        self.step = stage;
    }

    pub(super) fn finish(self, result: &io::Result<u64>) -> String {
        use std::fmt::Write;
        let ms = self.ms();
        let mut text = String::new();
        let prefix = r#"{"v":1,"src":"client","seq":"#;
        let _ = writeln!(text, r#"{prefix}0,"ms":0,"op":0,"event":"capture.begin"}}"#);
        let mut seq = 1;
        let mut event = |at, code, status| {
            let _ = writeln!(
                text,
                r#"{prefix}{seq},"ms":{at},"op":1,"event":"{code}","result":"{status}"}}"#
            );
            seq += 1;
        };
        event(0, "play.requested", "pending");
        for (stage, at) in &self.rows[..self.count] {
            event(*at, *stage, "ok");
        }
        match result {
            Ok(_) => event(ms, "play.end", "ok"),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => event(ms, "play.end", "cancelled"),
            Err(e) => {
                let reason = match e.kind() {
                    io::ErrorKind::TimedOut => "timeout",
                    io::ErrorKind::UnexpectedEof | io::ErrorKind::InvalidData => "invalid",
                    io::ErrorKind::NotFound | io::ErrorKind::PermissionDenied => "unavailable",
                    _ => "failed",
                };
                event(ms, self.step, reason);
                event(ms, "play.end", "failed");
            }
        }
        let lost = self.lost;
        let _ = writeln!(
            text,
            r#"{prefix}{seq},"ms":{ms},"op":0,"event":"capture.end","lost":{lost},"overwritten":{lost},"critical_lost":0,"writer_dropped":0,"contended":0,"suppressed":0,"complete":{}}}"#,
            lost == 0
        );
        text
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn capped_evidence_ignores_private_errors() {
        let mut trace = Trace::new();
        for _ in 0..10000 {
            trace.mark("input.open");
        }
        trace.step("input.read");
        let text = trace.finish(&Err(io::Error::other("DO-NOT-SHARE")));
        assert_eq!(text.lines().count(), 17);
        assert!(text.contains(r#""lost":9988"#) && text.contains(r#""complete":false"#));
        assert!(!text.contains("DO-NOT-SHARE") && text.lines().all(|row| row.len() < 512));
    }
}
