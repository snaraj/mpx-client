"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const {readFileSync} = require("node:fs");
const {join} = require("node:path");
const {LocalDeck, recording, matches, readBatch, sameShelf, libraryIndex} = require("./local.js");

test("each view control and inline icon resolves to one distinct element", () => {
    const html = readFileSync(join(__dirname, "index.html"), "utf8");
    const view = readFileSync(join(__dirname, "view.js"), "utf8");
    const ids = [...html.matchAll(/\bid="([^"]+)"/g)].map(match => match[1]);
    assert.equal(new Set(ids).size, ids.length);
    for (const [, name] of [...html.matchAll(/href="#([^"]+)"/g), ...view.matchAll(/\$\("([^"]+)"\)/g)]) {
        assert.ok(ids.includes(name), name);
    }
});

function chunk(name, bytes) {
    const header = Buffer.alloc(8);
    header.write(name);
    header.writeUInt32LE(bytes.length, 4);
    return Buffer.concat([header, bytes, Buffer.alloc(bytes.length % 2)]);
}

function silence(name, tags = {}) {
    const labels = Object.entries(tags).map(([tag, value]) => chunk(tag, Buffer.from(value + "\0")));
    const body = Buffer.concat([
        Buffer.from("WAVE"),
        chunk("fmt ", Buffer.from("0100020044ac000010b1020004001000", "hex")),
        chunk("LIST", Buffer.concat([Buffer.from("INFO"), ...labels])),
        chunk("data", Buffer.alloc(176400)),
    ]);
    return new File([chunk("RIFF", body)], name);
}

test("bounded INFO labels, filename fallback and title, artist, album filtering", async () => {
    const file = silence("One - Two - Three.WAV", {IART: "Trío", INAM: "Dawn", IPRD: "Sunrise"});
    const data = await recording(file);
    assert.equal(data.file, file);
    for (const query of [" amanecer ", "three"]) assert.equal(matches(data, query), false);
    for (const query of ["  TRÍO ", "dawn", "rise", ""]) assert.equal(matches(data, query), true);
    const bare = await recording(silence("One - Two - Three - Four.wav"));
    assert.deepEqual([bare.artist, bare.album, bare.title], ["One", "Two", "Three - Four"]);
    const tricky = await recording(silence("file.wav", {INAM: "<b>Title</b>\u202e", IART: "a".repeat(512)}));
    assert.equal(tricky.title, "<b>Title</b>");
    assert.equal(tricky.artist, "");
});

test("unsupported selections and unreadable headers stay out of the shelf", async () => {
    assert.equal(await recording(silence("other.mp3")), null);
    assert.equal(await recording(new File([new Uint8Array(44)], "bad.wav")), null);
    assert.equal(await recording(new File([silence("a.wav").slice(0, 50)], "bad.wav")), null);
    assert.equal(await recording({name: "large.wav", size: 512 * 1024 ** 2 + 1}), null);
});

test("clearing the live picker list during import preserves counts and order", async () => {
    const selected = Array.from({length: 8}, (_, i) => silence(i + ".wav"));
    const pending = readBatch(selected, []);
    selected.length = 0;
    const {accepted, skipped} = await pending;
    assert.equal(skipped, 0);
    assert.deepEqual(accepted.map(track => track.title), ["0", "1", "2", "3", "4", "5", "6", "7"]);
    const dropped = [silence("first.wav"), silence("other.txt"), silence("last.wav")];
    const mixed = readBatch(dropped, accepted);
    dropped.length = 0;
    const batch = await mixed;
    assert.equal(batch.skipped, 1);
    assert.deepEqual(batch.accepted.map(track => track.title), ["first", "last"]);
    assert.equal(await readBatch(Array(33), []), null);
    assert.equal(await readBatch([silence("last.wav")], Array(500)), null);
});

test("keep the shelf only for the same view, group and ordered copies", async () => {
    const file = silence("Same - Same - Quiet.wav");
    const first = await recording(file);
    const second = await recording(file);
    const visible = [first, second];
    const previous = {section: "Tracks", group: null, visible};
    assert.equal(sameShelf(null, "Tracks", null, []), false);
    for (const query of ["q", "qu", "QUI", "quiet", ""]) {
        assert.equal(sameShelf(previous, "Tracks", null, visible.filter(t => matches(t, query))), true);
    }
    for (const next of [[], [first], [second, first], [first, first], [...visible, first]]) {
        assert.equal(sameShelf(previous, "Tracks", null, next), false);
    }
    const albums = {section: "Albums", group: null, visible};
    assert.equal(sameShelf(previous, "Albums", null, visible), false);
    assert.equal(sameShelf(albums, "Artists", null, visible), false);
    assert.equal(sameShelf(albums, "Albums", "Same", visible), false);
    const group = {...albums, group: "Same"};
    assert.equal(sameShelf(group, "Albums", "Same", visible.slice()), true);
    assert.equal(sameShelf(group, "Albums", null, visible), false);
});

function bench() {
    const live = new Set();
    const deck = new LocalDeck(() => {
        const audio = {
            currentTime: 0, duration: 10, paused: true, ended: false,
            play() {
                this.paused = false;
                return new Promise((resolve, reject) => { this.start = resolve; this.fail = reject; });
            },
            pause() { this.paused = true; this.onpause(); },
            end() { this.paused = this.ended = true; this.onpause(); this.onended(); },
        };
        live.add(audio);
        return {audio, release() { audio.pause(); live.delete(audio); }};
    }, () => {});
    return {deck, live};
}

test("same-title actions use library positions across imports, filters and queue edits", async () => {
    const file = silence("Inlet - Fog - Quiet.wav");
    const {accepted: tracks} = await readBatch([silence("Solo.wav"), file], []);
    assert.equal(libraryIndex(tracks).get(tracks[1]).title, "Quiet");
    tracks.push(...(await readBatch([file, silence("Ridge - Sun - Quiet.wav")], tracks)).accepted);
    const index = libraryIndex(tracks);
    const names = query => tracks.filter(track => matches(track, query)).map(track => index.get(track).title);
    assert.deepEqual(names(""), ["Solo", "Quiet, library item 2", "Quiet, library item 3", "Quiet, library item 4"]);
    assert.deepEqual(names("fog"), ["Quiet, library item 2", "Quiet, library item 3"]);
    assert.deepEqual(names("ridge"), ["Quiet, library item 4"]);
    const {deck} = bench();
    const a = deck.append(tracks[2]);
    const b = deck.append(tracks[1]);
    const c = deck.append(tracks[2]);
    deck.select(c, false);
    deck.move(c, -1);
    assert.equal(deck.current, c);
    [a, c, b].forEach((entry, i) => assert.equal(deck.entries[i], entry));
    assert.deepEqual(deck.entries.map(entry => index.get(entry.track).position), [2, 2, 1]);
    assert.deepEqual(tracks.map(track => track.title), ["Solo", "Quiet", "Quiet", "Quiet"]);
    deck.stop();
});

test("literal titles take precedence over generated action labels across imports and filters", async () => {
    const base = "Quiet, library item 2";
    const {accepted: tracks} = await readBatch([
        silence("Inlet - Fog - Quiet.wav"), silence("Ridge - Sun - Quiet.wav"), silence(base + ".wav"),
    ], []);
    assert.equal(libraryIndex(tracks).get(tracks[1]).title, base + ", label 2");
    tracks.push(await recording(silence("copy.wav", {INAM: base + ", label 2"})));
    const index = libraryIndex(tracks);
    const names = query => tracks.filter(track => matches(track, query)).map(track => index.get(track).title);
    assert.deepEqual(names(""), ["Quiet, library item 1", base + ", label 3", base, base + ", label 2"]);
    assert.deepEqual(names("ridge"), [base + ", label 3"]);
    assert.deepEqual(names("label"), [base + ", label 2"]);
    assert.deepEqual(tracks.map(track => track.title), ["Quiet", "Quiet", base, base + ", label 2"]);

    for (let n = 3; tracks.length < 500; n++) tracks.push({title: base + ", label " + n});
    const full = libraryIndex(tracks);
    assert.deepEqual(full.get(tracks[1]), {position: 1, title: base + ", label 499"});
    assert.equal(new Set(tracks.map(track => full.get(track).title)).size, 500);
    for (const track of tracks.slice(2)) assert.equal(full.get(track).title, track.title);
});

test("a repeated track keeps its own cursor and order, including across a paused Next", async () => {
    const {deck, live} = bench();
    const track = await recording(silence("repeat.wav"));
    const a = deck.append(track);
    const b = deck.append(track);
    const c = deck.append(track);
    assert.equal(deck.current, null);
    deck.toggle();
    const first = deck.media.audio;
    first.start();
    await Promise.resolve();
    assert.equal(deck.phase, "playing");
    deck.seek(a, 4);
    deck.move(a, 1);
    deck.remove(a);
    assert.equal(deck.entries.length, 3);
    [b, a, c].forEach((expected, i) => assert.equal(deck.entries[i], expected));
    assert.equal(deck.current, a);
    assert.equal(first.currentTime, 4);
    deck.toggle();
    deck.next();
    deck.seek(a, 6);
    assert.equal(deck.current, c);
    assert.equal(deck.phase, "paused");
    assert.equal(deck.media.audio.currentTime, 0);
    deck.toggle();
    deck.media.audio.end();
    assert.equal(deck.current, null);
    assert.equal(live.size, 0);
});

test("obsolete errors and starts cannot change a newer selection or undo pause", async () => {
    const {deck, live} = bench();
    const first = deck.append({});
    const second = deck.append({});
    deck.select(first);
    const old = deck.media.audio;
    deck.select(second);
    old.onerror();
    old.end();
    old.fail();
    deck.toggle();
    deck.media.audio.start();
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(deck.phase, "paused");
    assert.equal(deck.current, second);
    assert.equal(live.size, 1);
    deck.toggle();
    deck.media.audio.fail();
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(deck.phase, "failed");
    assert.equal(live.size, 0);
    deck.toggle();
    deck.media.audio.end();
    assert.equal(deck.current, null);
    assert.equal(live.size, 0);
});

test("bounded queue and 10,000 deterministic edits with delayed events", () => {
    const {deck, live} = bench();
    let seed = 71;
    function pick(count) {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        return Math.floor(seed / 4294967296 * count);
    }
    const track = {};
    for (let i = 0; i < 500; i++) assert.ok(deck.append(track));
    assert.equal(deck.append(track), null);
    for (let i = 0; i < 10000; i++) {
        const entry = deck.entries[pick(deck.entries.length)];
        const old = deck.media?.audio;
        switch (pick(8)) {
        case 0: deck.append(track); break;
        case 1: deck.remove(entry); break;
        case 2: deck.move(entry, pick(2) ? -1 : 1); break;
        case 3: deck.select(entry); break;
        case 4: deck.toggle(); break;
        case 5: deck.next(); break;
        case 6: deck.seek(entry, pick(20)); break;
        case 7: old?.end(); break;
        }
        const current = deck.current;
        if (old && old !== deck.media?.audio) old.onerror();
        assert.equal(deck.current, current);
        assert.ok(!current || deck.entries.includes(current));
        assert.ok(deck.entries.length <= 500);
        assert.equal(live.size, current ? 1 : 0);
    }
    deck.stop();
    assert.equal(live.size, 0);
});

test("explicit diagnostics stay bounded, expire, and reject old callbacks and labels", async () => {
    const {LocalEvidence} = require("./local.js");
    let now = 0;
    const evidence = new LocalEvidence(() => now);
    const stale = evidence.begin();
    const secret = "DO-NOT-SHARE";
    evidence.clear();
    evidence.add(stale, "opened");
    assert.equal(evidence.report(), "");
    const deck = new LocalDeck(() => { throw new Error(secret); }, () => {});
    deck.evidence = evidence;
    const entry = deck.append({file: {name: secret}});
    for (let i = 0; i < 500; i++) deck.select(entry);
    evidence.add(stale, secret);
    const lines = evidence.report(true).trim().split("\n").map(JSON.parse);
    assert.equal(lines.length, 130);
    assert.equal(lines.at(-1).lost, 872);
    assert.ok(!evidence.report(true).includes(secret));
    const current = evidence.report().trim().split("\n").map(JSON.parse);
    assert.equal(current[2].event, "input.open");
    assert.equal(current[2].op, 1);
    now = 300000;
    assert.equal(evidence.report(), "");
});
