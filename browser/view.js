"use strict";

const $ = id => document.getElementById(id);
const tracks = [];
let library = libraryIndex(tracks);
const views = [...$("views").children];
const dialog = $("panel");
let showingQueue = false;
let section = "Tracks";
let group = null;
let renderedShelf = null;
let seekTarget = null;
let preview = false;

function element(name, text = "") {
    const node = document.createElement(name);
    node.textContent = text;
    return node;
}

function icon(name) {
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
    const use = document.createElementNS(svg.namespaceURI, "use");
    svg.setAttribute("aria-hidden", "true");
    use.setAttribute("href", "#" + name);
    svg.append(use);
    return svg;
}

function control(name, label, action) {
    const button = element("button");
    button.className = "round";
    button.setAttribute("aria-label", label);
    button.title = label;
    button.append(icon(name));
    button.onclick = action;
    return button;
}

function cover(track) {
    const print = element("span");
    print.className = ["cover", "cover mint", "cover coral"][library.get(track).position % 3];
    print.setAttribute("aria-hidden", "true");
    return print;
}

function label(track, subtitle) {
    const lines = element("span");
    lines.dir = "auto";
    lines.append(element("strong", track.title), element("small", subtitle));
    return lines;
}

function info(track) {
    return [track.artist, track.album].filter(Boolean).join(" · ") || "Local WAV";
}

function openMedia(file) {
    const audio = new Audio();
    const url = URL.createObjectURL(file.slice(0, file.size, "audio/wav"));
    audio.preload = "metadata";
    audio.ontimeupdate = audio.ondurationchange = () => {
        if (deck.media?.audio === audio) timeline();
    };
    audio.src = url;
    return {audio, release() {
        audio.pause();
        audio.removeAttribute("src");
        audio.load();
        URL.revokeObjectURL(url);
    }};
}

const deck = new LocalDeck(openMedia, transport);
const clock = seconds => Math.floor(seconds / 60) + ":" + String(Math.floor(seconds % 60)).padStart(2, "0");

function timeline() {
    const audio = deck.media?.audio;
    const duration = Number.isFinite(audio?.duration) ? audio.duration : 0;
    const range = $("seek");
    range.disabled = duration <= 0;
    range.max = duration || 1;
    if (!preview) range.value = audio?.currentTime || 0;
    $("elapsed").textContent = clock(range.valueAsNumber);
    $("duration").textContent = clock(duration);
    range.setAttribute("aria-valuetext", clock(range.valueAsNumber) + " of " + clock(duration));
}

// Retire the old slider with its media element. Releasing an old drag
// after a skip must never seek the next occurrence, even on a repeat.
function syncSeek() {
    if (deck.media === seekTarget) return;
    seekTarget = deck.media;
    preview = false;
    const target = seekTarget;
    const entry = deck.current;
    const old = $("seek");
    const range = old.cloneNode();
    old.replaceWith(range);
    range.oninput = () => {
        if (target !== deck.media) return;
        preview = true;
        timeline();
    };
    range.onchange = () => {
        if (target !== deck.media) return;
        preview = false;
        deck.seek(entry, range.valueAsNumber);
        timeline();
    };
    range.onpointercancel = range.onblur = () => {
        if (target !== deck.media) return;
        preview = false;
        timeline();
    };
}

function transport(first = 0, end = $("entries").children.length) {
    syncSeek();
    const item = deck.current || deck.entries[0];
    document.querySelector("footer").hidden = !item;
    $("count").textContent = deck.entries.length;
    if (!item) return;
    const index = deck.entries.indexOf(item);
    const state = {idle: "Queued", starting: "Starting", playing: "Playing", paused: "Paused",
                   failed: "Unable to play this WAV. Retry or choose another."};
    $("title").textContent = item.track.title;
    $("state").textContent = state[deck.phase] + " · " + (index + 1) + " of " + deck.entries.length;
    $("art").replaceChildren(cover(item.track));
    const toggle = $("toggle");
    toggle.replaceChildren(icon(deck.active ? "pause" : "play"));
    toggle.title = deck.active ? "Pause" : "Play";
    toggle.setAttribute("aria-label", toggle.title);
    $("skip").disabled = !deck.current;
    const rows = $("entries").children;
    for (let i = first; i < end; i++) {
        const row = rows[i];
        const selected = deck.entries[i] === deck.current;
        row.setAttribute("aria-current", String(selected));
        row.querySelector(".remove").disabled = selected;
    }
    timeline();
}

function enqueue(track, play) {
    const entry = deck.append(track);
    if (!entry) {
        $("notice").textContent = "Queue full. Remove an entry before adding another.";
        return;
    }
    $("notice").textContent = "";
    if (play) deck.select(entry);
    updateQueue();
}

function updateQueue() {
    const entries = $("entries");
    entries.replaceChildren();
    $("noQueue").hidden = deck.entries.length > 0;
    if (showingQueue) entries.append(...deck.entries.map(queueRow));
    transport();
}

function queueRow(entry, i) {
    const row = element("li");
    row.className = "row";
    const {track} = entry;
    const button = element("button");
    button.className = "description";
    button.append(cover(track), label(track, info(track)));
    const what = "entry " + (i + 1) + ", " + track.title;
    button.setAttribute("aria-label", "Play " + what + " from the beginning");
    button.onclick = () => deck.select(entry);
    const tools = element("div");
    tools.className = "buttons";
    function edit(action) {
        const rows = $("entries").children;
        if (rows[i] !== row) return;
        let target;
        if (action === "remove") {
            deck.remove(entry);
            updateQueue();
            target = Math.min(i, deck.entries.length - 1);
        } else {
            // Only these positions change. Rebuild both so labels, handlers
            // and disabled controls follow the new occurrence at each index.
            const delta = action === "up" ? -1 : 1;
            target = i + delta;
            deck.move(entry, delta);
            const first = Math.min(i, target);
            for (let j = first; j < first + 2; j++) {
                rows[j].replaceWith(queueRow(deck.entries[j], j));
            }
            transport(first, first + 2);
        }
        const after = rows[target];
        if (!after) $("queueTab").focus();
        else (after.querySelector("." + action + ":enabled") || after.querySelector("button")).focus();
    }
    for (const action of ["up", "down", "remove"]) {
        const title = action === "remove" ? "Remove " + what : "Move " + what + " " + action;
        const tool = control(action, title, () => edit(action));
        tool.classList.add(action);
        tool.disabled = action === "up" ? i === 0 : action === "down" && i === deck.entries.length - 1;
        tools.append(tool);
    }
    row.append(button, tools);
    return row;
}

function browse(view, name = null) {
    section = view;
    group = name;
    $("query").value = "";
    shelf();
    $("heading").focus();
}

function details(track) {
    $("panelTitle").textContent = track.title;
    const content = $("content");
    content.replaceChildren(cover(track), element("p", "WAV · " + (track.file.size / 1048576).toFixed(2) + " MiB"));
    for (const [field, name] of [["Album", track.album], ["Artist", track.artist]]) {
        content.append(element("h3", field));
        if (name) {
            const link = element("button", name);
            link.className = "link";
            link.onclick = () => {
                dialog.close();
                browse(field + "s", name);
            };
            content.append(link);
        } else content.append(element("p", "Unavailable in this file"));
    }
    dialog.showModal();
}

function trackRow(track) {
    const row = element("div");
    row.className = "row";
    const {title} = library.get(track);
    const subtitle = info(track);
    const button = element("button");
    button.className = "description";
    button.title = "Track details";
    if (title !== track.title) button.setAttribute("aria-label", "Details for " + title + ", " + subtitle);
    button.append(cover(track), label(track, subtitle));
    button.onclick = () => details(track);
    const add = control("add", "Queue " + title, () => enqueue(track, false));
    const play = control("play", "Play " + title, () => enqueue(track, true));
    play.classList.add("primary");
    row.append(button, add, play);
    return row;
}

function shelf() {
    const list = $("shelf");
    const field = section === "Artists" ? "artist" : "album";
    const labelFor = track => track[field] || "Unknown " + field;
    const query = $("query").value;
    const visible = tracks.filter(track => (group === null || labelFor(track) === group)
        && matches(track, query));
    if (sameShelf(renderedShelf, section, group, visible)) return;
    for (const view of views) view.setAttribute("aria-pressed", String(view.textContent === section));
    $("heading").textContent = group ?? section;
    $("back").hidden = group === null;
    $("back").textContent = "← All " + section.toLowerCase();
    list.className = "";
    list.replaceChildren();
    if (!visible.length) {
        list.append(element("p", "No matches. Try another title, album or artist."));
    } else if (section === "Tracks" || group !== null) {
        list.append(...visible.map(trackRow));
    } else {
        list.className = "cards";
        const groups = new Map();
        for (const track of visible) {
            const name = labelFor(track);
            if (!groups.has(name)) groups.set(name, []);
            groups.get(name).push(track);
        }
        for (const [name, items] of groups) {
            const button = element("button");
            button.className = "card";
            button.append(cover(items[0]), element("strong", name), element("small",
                items.length + (items.length === 1 ? " track" : " tracks")));
            button.onclick = () => browse(section, name);
            list.append(button);
        }
    }
    renderedShelf = {section, group, visible};
}

function showQueue(queue) {
    showingQueue = queue;
    $("libraryTab").setAttribute("aria-pressed", String(!queue));
    $("queueTab").setAttribute("aria-pressed", String(queue));
    $("queue").hidden = !queue;
    $("welcome").hidden = queue || tracks.length > 0;
    $("library").hidden = queue || !tracks.length;
    $("addFiles").hidden = !$("welcome").hidden;
    if (!queue && tracks.length) shelf();
    updateQueue();
}

async function addFiles(selection) {
    const note = $("notice");
    if ($("choose").disabled || !selection.length) return;
    $("choose").disabled = $("addFiles").disabled = true;
    note.textContent = "Reading WAV labels…";
    try {
        const batch = await readBatch(selection, tracks);
        if (!batch) {
            note.textContent = "Choose up to 32 WAV files at a time, 500 in this tab.";
            return;
        }
        const {accepted, skipped} = batch;
        if (accepted.length) {
            tracks.push(...accepted);
            library = libraryIndex(tracks);
            renderedShelf = null;
            showQueue(false);
            browse("Tracks");
        }
        note.textContent = skipped ? skipped + " skipped. Choose local WAV files up to 512 MiB each and 2 GiB in total." : "";
    } finally {
        $("choose").disabled = $("addFiles").disabled = false;
    }
}

$("files").onchange = event => {
    addFiles(event.target.files);
    event.target.value = "";
};
$("choose").onclick = $("addFiles").onclick = () => $("files").click();
window.ondragover = event => event.preventDefault();
window.ondrop = event => {
    event.preventDefault();
    if (!dialog.open) addFiles(event.dataTransfer.files);
};
$("query").oninput = shelf;
for (const view of views) view.onclick = () => browse(view.textContent);
$("back").onclick = () => browse(section);
$("queueTab").onclick = () => showQueue(true);
$("libraryTab").onclick = () => showQueue(false);
$("guide").onclick = () => {
    $("panelTitle").textContent = "Help";
    const settings = element("button", deck.evidence ? "Settings · Recording" : "Settings");
    settings.onclick = diagnostics;
    $("content").replaceChildren(settings, $("helpText").content.cloneNode(true));
    dialog.showModal();
};
$("close").onclick = () => dialog.close();
$("toggle").onclick = () => deck.toggle();
$("skip").onclick = () => deck.next();
let expiry;
function forget() {
    clearTimeout(expiry);
    deck.evidence?.clear();
    deck.evidence = null;
    $("guide").lastChild.textContent = "Help";
}

function diagnostics() {
    const content = $("content");
    $("panelTitle").textContent = "Settings";
    const toggle = element("button", "Developer mode");
    toggle.setAttribute("aria-pressed", !!deck.evidence);
    toggle.textContent += deck.evidence ? " · On" : " · Off";
    toggle.onclick = () => {
        if (deck.evidence) forget();
        else {
            deck.evidence = new LocalEvidence();
            $("guide").lastChild.textContent = "Help •";
            expiry = setTimeout(() => {
                forget();
                if (content.querySelector("textarea[aria-label='Report preview']")) diagnostics();
                else if (content.firstElementChild?.onclick === diagnostics) {
                    content.firstElementChild.textContent = "Settings";
                }
            }, 300000);
        }
        diagnostics();
        content.firstElementChild.focus();
    };
    content.replaceChildren(toggle, element("p",
        "Keep up to 128 playback events in this tab for five minutes. Turning this off clears them. Nothing is sent."));
    if (!deck.evidence) return;
    const evidence = deck.evidence;
    const all = element("button", "Include earlier attempts");
    const clear = element("button", "Clear");
    const save = element("button", "Export JSON Lines");
    const copy = element("button", "Copy events");
    const text = element("textarea");
    const note = element("p");
    const summary = element("p");
    summary.setAttribute("role", "status");
    text.setAttribute("aria-label", "Report preview");
    text.readOnly = true;
    note.setAttribute("role", "status");
    let wide = false;
    function refresh() {
        text.value = evidence.report(wide);
        copy.disabled = save.disabled = !text.value;
        const rows = text.value.trim().split("\n");
        if (text.value) {
            const last = JSON.parse(rows.at(-2));
            summary.textContent = last.event + " · " + last.result + " · +" + last.ms + " ms";
        } else summary.textContent = "";
        note.textContent = text.value ? "Check this snapshot first. Clipboard and file copies may persist." :
            "Close Settings, press Play and return here to see the attempt.";
        all.setAttribute("aria-pressed", wide);
    }
    function valid() {
        if (evidence === deck.evidence && !evidence.expired && text.value) return true;
        refresh();
        return false;
    }
    all.onclick = () => { wide = !wide; refresh(); };
    clear.onclick = () => { evidence.clear(); refresh(); };
    copy.onclick = async () => {
        if (!valid()) return;
        try { await navigator.clipboard.writeText(text.value); note.textContent = "Copied."; }
        catch { text.select(); note.textContent = "Copy the selected text manually."; }
    };
    save.onclick = () => {
        if (!valid()) return;
        const link = element("a");
        link.download = "MPX-Diagnostics.jsonl";
        link.href = URL.createObjectURL(new Blob([text.value], {type: "application/x-ndjson"}));
        try { link.click(); } finally { setTimeout(() => URL.revokeObjectURL(link.href), 1000); }
    };
    const reload = element("button", "Refresh report");
    reload.onclick = refresh;
    content.append(summary, all, clear, reload, note, text, copy, save);
    refresh();
}
dialog.addEventListener("close", () => {
    if (!dialog.open) $("content").replaceChildren();
});
window.onpagehide = () => {
    forget();
    $("content").replaceChildren();
    dialog.close();
    deck.stop();
};
