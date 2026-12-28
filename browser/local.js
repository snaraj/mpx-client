"use strict";

// Only inspect the RIFF envelope and optional display labels. The browser
// handles decoding, sample formats, duration and audio output.
const trackLimit = 500;
const byteLimit = 2 * 1024 ** 3;

function cleanLabel(s) {
    return s.replace(/[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/gu, "").trim().slice(0, 160);
}

async function recording(file) {
    if (!/\.wave?$/i.test(file.name) || file.size < 44 || file.size > byteLimit / 4) return null;
    const view = new DataView(await file.slice(0, 65536).arrayBuffer());
    const text = new TextDecoder();
    const read = (offset, count) => text.decode(new Uint8Array(view.buffer, offset, count));
    if (read(0, 4) !== "RIFF" || read(8, 4) !== "WAVE" || view.getUint32(4, true) + 8 !== file.size) return null;

    const stem = cleanLabel(file.name.replace(/\.wave?$/i, ""));
    const parts = stem.split(" - ");
    const labels = {title: stem || "Untitled", artist: "", album: ""};
    if (parts.length >= 3) {
        labels.artist = parts[0];
        labels.album = parts[1];
        labels.title = parts.slice(2).join(" - ") || labels.title;
    }

    // Never scan samples for tag text. Stop at an incomplete chunk.
    function* chunks(start, end) {
        for (let i = start; i + 8 <= end;) {
            const size = view.getUint32(i + 4, true);
            if (i + 8 + size > end) break;
            yield [read(i, 4), i + 8, size];
            i += 8 + size + (size % 2);
        }
    }
    const names = new Map([["IART", "artist"], ["INAM", "title"], ["IPRD", "album"]]);
    for (const [kind, start, length] of chunks(12, view.byteLength)) {
        if (kind !== "LIST" || length < 4 || read(start, 4) !== "INFO") continue;
        for (const [tag, offset, size] of chunks(start + 4, start + length)) {
            if (!names.has(tag) || size > 512) continue;
            const value = cleanLabel(read(offset, size).split("\0", 1)[0]);
            if (value && !value.includes("\ufffd")) labels[names.get(tag)] = value;
        }
        break;
    }
    return {file, ...labels};
}

function matches(track, query) {
    const needle = query.trim().toLocaleLowerCase();
    return [track.title, track.album, track.artist].some(label => label.toLocaleLowerCase().includes(needle));
}

// Read the whole library on import. Filtering or grouping must never
// renumber a copy or hide the fact that another track shares its title.
function libraryIndex(tracks) {
    const counts = new Map();
    for (const {title} of tracks) counts.set(title, (counts.get(title) || 0) + 1);
    const index = new Map();
    tracks.forEach((track, position) => {
        let title = track.title;
        if (counts.get(title) > 1) {
            // The item number distinguishes generated labels. Reserve all literal titles.
            const base = title + ", library item " + (position + 1);
            title = base;
            for (let suffix = 2; counts.has(title); suffix++) {
                title = base + ", label " + suffix;
            }
        }
        index.set(track, {position, title});
    });
    return index;
}

// Imported labels never change in a tab. Equal labels can belong to
// different files, so compare the actual rows in display order.
function sameShelf(previous, section, group, visible) {
    return previous !== null && previous.section === section && previous.group === group
        && previous.visible.length === visible.length
        && visible.every((track, index) => previous.visible[index] === track);
}

async function readBatch(selection, tracks) {
    if (selection.length > 32 || selection.length + tracks.length > trackLimit) return null;
    // A picker clears its live list on reset and a drop loses it on return.
    // Freeze both the files and their count before the first asynchronous read.
    const files = Array.from(selection);
    const accepted = [];
    let bytes = tracks.reduce((sum, track) => sum + track.file.size, 0);
    for (const file of files) {
        if (bytes + file.size > byteLimit) continue;
        try {
            const track = await recording(file);
            if (!track) continue;
            accepted.push(track);
            bytes += file.size;
        } catch {
            // A selected file may disappear during a batch.
        }
    }
    return {accepted, skipped: files.length - accepted.length};
}

// A five-minute, tab-only capture. The deck can publish only a code from
// this list. A late callback must still own the original operation.
class LocalEvidence {
    static #events = {
        request: ["play.requested", "pending"], open: ["input.open", "ok"],
        opened: ["output.start", "ok"], pause: ["play.paused", "cancelled"],
        refused: ["output.start", "rejected"], unavailable: ["input.open", "failed"],
        error: ["media.error", "failed"], ended: ["play.end", "ok"],
        seek: ["play.seek", "ok"], cancel: ["play.end", "cancelled"]
    };
    #started;
    #rows = [];
    #lost = 0;
    #current = null;
    #number = 0;
    #now;
    constructor(now = () => performance.now()) {
        this.#now = now;
        this.#started = now();
    }
    get expired() { return this.#now() - this.#started >= 300000; }
    clear() {
        this.#current = null;
        this.#rows = [];
        this.#lost = this.#number = 0;
    }
    begin() {
        if (this.expired) return null;
        this.#current = {};
        this.#number++;
        this.add(this.#current, "request");
        return this.#current;
    }
    add(handle, code) {
        if (!handle || handle !== this.#current || this.expired ||
            !Object.hasOwn(LocalEvidence.#events, code)) return;
        const [event, result] = LocalEvidence.#events[code];
        if (this.#rows.length === 128) { this.#rows.shift(); this.#lost++; }
        this.#rows.push({ms: Math.floor(this.#now() - this.#started), op: this.#number, event, result});
    }
    report(all = false) {
        if (this.expired) this.clear();
        const rows = this.#rows.filter(row => all || row.op === this.#number);
        if (!rows.length) return "";
        const first = rows[0];
        const body = rows.map(({ms, op, event, result}) =>
            ({ms: ms - first.ms, op: op - first.op + 1, event, result}));
        const lost = this.#lost;
        return [{ms: 0, op: 0, event: "capture.begin"}, ...body,
            {ms: body.at(-1).ms, op: 0, event: "capture.end", lost, overwritten: lost,
                writer_dropped: 0, contended: 0, suppressed: 0, complete: !lost}]
            .map((row, seq) => JSON.stringify({v: 1, src: "client", seq, ...row})).join("\n") + "\n";
    }
}

// References distinguish repeated entries, even when both use the same File.
// A different media element per selection isolates late browser events.
class LocalDeck {
    entries = [];
    current = null;
    phase = "idle";
    media = null;
    #intent = null;
    evidence = null;
    #attempt = null;

    constructor(open, update) {
        this.open = open;
        this.update = update;
    }

    get active() { return this.phase === "starting" || this.phase === "playing"; }

    append(track) {
        if (this.entries.length >= trackLimit) return null;
        const entry = {track};
        this.entries.push(entry);
        return entry;
    }

    move(entry, delta) {
        const i = this.entries.indexOf(entry);
        const j = i + delta;
        if (i < 0 || j < 0 || j >= this.entries.length || Math.abs(delta) !== 1) return;
        [this.entries[i], this.entries[j]] = [this.entries[j], entry];
    }

    remove(entry) {
        const i = this.entries.indexOf(entry);
        if (i >= 0 && entry !== this.current) this.entries.splice(i, 1);
    }

    #retire() {
        this.evidence?.add(this.#attempt, "cancel");
        this.#attempt = null;
        this.#intent = null;
        const previous = this.media;
        this.media = null;
        if (previous) previous.release();
    }

    stop() {
        this.#retire();
        this.current = null;
        this.phase = "idle";
        this.update();
    }

    #failed(stage = "error") {
        this.evidence?.add(this.#attempt, stage);
        this.#attempt = null;
        this.#retire();
        this.phase = "failed";
        this.update();
    }

    select(entry, start = true) {
        if (!this.entries.includes(entry)) return;
        this.#retire();
        this.current = entry;
        this.#attempt = start ? this.evidence?.begin() : null;
        this.phase = "paused";
        try {
            this.media = this.open(entry.track.file);
            this.evidence?.add(this.#attempt, "open");
        } catch {
            this.#failed("unavailable");
            return;
        }
        const media = this.media;
        const audio = media.audio;
        audio.onended = () => {
            if (this.media === media && audio.ended && this.active) {
                this.evidence?.add(this.#attempt, "ended");
                this.#attempt = null;
                this.next();
            }
        };
        audio.onerror = () => {
            if (this.media === media) this.#failed();
        };
        audio.onpause = () => {
            if (this.media !== media || audio.ended || !audio.paused || !this.active) return;
            this.#intent = null;
            this.phase = "paused";
            this.evidence?.add(this.#attempt, "pause");
            this.#attempt = null;
            this.update();
        };
        if (start) this.toggle();
        else this.update();
    }

    next() {
        if (!this.current) return;
        const following = this.entries[this.entries.indexOf(this.current) + 1];
        if (following) this.select(following, this.active);
        else this.stop();
    }

    toggle() {
        if (!this.media) {
            this.select(this.current || this.entries[0]);
            return;
        }
        const audio = this.media.audio;
        if (this.active) {
            this.#intent = null;
            this.phase = "paused";
            this.evidence?.add(this.#attempt, "pause");
            this.#attempt = null;
            audio.pause();
            this.update();
            return;
        }
        this.#attempt ??= this.evidence?.begin();
        const intent = this.#intent = {};
        this.phase = "starting";
        this.update();
        audio.play().then(() => {
            if (this.#intent !== intent) return;
            this.phase = audio.paused ? "paused" : "playing";
            this.evidence?.add(this.#attempt, audio.paused ? "pause" : "opened");
            if (audio.paused) this.#attempt = null;
            this.update();
        }).catch(() => {
            if (this.#intent === intent) this.#failed("refused");
        });
    }

    seek(entry, seconds) {
        if (!this.media || entry !== this.current || !Number.isFinite(seconds)) return;
        const audio = this.media.audio;
        if (!Number.isFinite(audio.duration) || audio.duration <= 0) return;
        this.evidence?.add(this.#attempt, "seek");
        audio.currentTime = Math.max(0, Math.min(audio.duration, seconds));
    }
}

// Load as a classic script for local files. Node uses the same logic in tests.
if (typeof module !== "undefined") module.exports = {LocalEvidence, LocalDeck, matches, recording, readBatch, sameShelf, libraryIndex};
