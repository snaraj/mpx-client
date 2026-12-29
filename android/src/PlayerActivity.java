package org.example.mpxlocal;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.drawable.GradientDrawable;
import android.media.AudioManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.text.Editable;
import android.text.InputFilter;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.EditorInfo;
import android.widget.BaseAdapter;
import android.widget.Button;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.ScrollView;
import android.widget.SeekBar;
import android.widget.TextView;

import java.io.IOException;
import java.util.ArrayList;
import java.util.IdentityHashMap;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicReference;

public final class PlayerActivity extends Activity {
    private static final int INK = 0xff12171c, PANEL = 0xff222a31, PAPER = 0xfffff9ed;
    private static final int MUTED = 0xffc3cbd0, GOLD = 0xffffba5c;
    private static final int PICK = 1;
    private static final ExecutorService IO = Executors.newSingleThreadExecutor();
    private final AtomicReference<Shelf> pending = new AtomicReference<>();
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Rows rows = new Rows(false), queueRows = new Rows(true), albumRows = new Rows(false);
    private final ArrayList<Transport> transports = new ArrayList<>();
    private Panels panels;
    private Panels.Page queuePage, albumPage;
    private TextView queueTitle, albumTitle;
    private ListView albumList;
    private Shelf.Track release;
    private Storage storage;
    private Shelf shelf;
    private Playback audio;
    private final Navigation.Scrub scrub = new Navigation.Scrub();
    private Button library, queue, add, settings;
    private AlertDialog evidence;
    private final Runnable expiry = this::disableDiagnostics;
    private final ArrayList<TextView> notices = new ArrayList<>();
    private TextView empty;
    private EditText search;
    private ListView list;
    private final Foreground foreground = new Foreground();
    private boolean importing, saveFailed;
    private String notice = "";
    private Uri picked;
    private int ticks;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        TextView loading = label("Opening saved recordings…", 18, PAPER);
        loading.setGravity(Gravity.CENTER);
        loading.setBackgroundColor(INK);
        setContentView(loading);
        IO.execute(() -> {
            try {
                Storage files = new Storage(getNoBackupFilesDir());
                Shelf saved = files.load();
                main.post(() -> {
                    if (isDestroyed() || isFinishing()) return;
                    storage = files;
                    shelf = saved;
                    rows.titles = shelf.libraryTitles();
                    audio = new Playback(this, saved, main, this::changed);
                    build();
                    updateRows();
                    refresh();
                    if (picked != null) accept(picked);
                });
            } catch (IOException | RuntimeException failure) {
                main.post(() -> loading.setText("Cannot restore this library. Saved files were left untouched."));
            }
        });
    }

    private final BroadcastReceiver noisy = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) {
            if (AudioManager.ACTION_AUDIO_BECOMING_NOISY.equals(intent.getAction()) && audio != null) audio.pause();
        }
    };

    @Override protected void onResume() {
        super.onResume();
        foreground.resumed = true;
        IntentFilter filter = new IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY);
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(noisy, filter, Context.RECEIVER_NOT_EXPORTED);
        else registerReceiver(noisy, filter);
        main.post(tick);
    }

    @Override protected void onPause() {
        foreground.resumed = false;
        if (scrub.busy()) {
            scrub.cancel();
            progress(true);
        }
        if (panels != null) panels.cancel();
        main.removeCallbacks(tick);
        unregisterReceiver(noisy);
        if (audio != null) audio.pause();
        disableDiagnostics();
        super.onPause();
    }

    private final Runnable tick = new Runnable() {
        @Override public void run() {
            if (!foreground.resumed) return;
            if (audio != null && audio.phase() == Playback.Phase.PLAYING) {
                audio.sample();
                progress(false);
                if (++ticks >= 20) { ticks = 0; save(); }
            }
            main.postDelayed(this, 250);
        }
    };

    private void changed() {
        refresh();
        save();
    }

    private void save() {
        if (pending.getAndSet(shelf.snapshot()) != null) return;
        IO.execute(() -> {
            Shelf latest = pending.getAndSet(null);
            try {
                storage.save(latest);
                main.post(() -> saved(true));
            } catch (IOException | RuntimeException failure) {
                main.post(() -> saved(false));
            }
        });
    }

    private void saved(boolean ok) {
        if (isDestroyed()) return;
        saveFailed = !ok;
        showNotice();
    }

    private void pick() {
        if (importing || !foreground.resumed) return;
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE).setType("audio/*")
                .putExtra(Intent.EXTRA_LOCAL_ONLY, true);
        try { startActivityForResult(intent, PICK); }
        catch (android.content.ActivityNotFoundException | SecurityException unavailable) {
            say("No local file picker available.");
        }
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request != PICK || result != RESULT_OK || data == null || data.getData() == null) return;
        picked = data.getData();
        if (shelf != null) accept(picked);
    }

    private void accept(Uri uri) {
        picked = null;
        if (importing) return;
        if (shelf.tracks.size() >= Shelf.LIMIT) { say("Library full. Limit 500 recordings."); return; }
        if (!"content".equals(uri.getScheme()) || checkUriPermission(uri, Process.myPid(),
                Process.myUid(), Intent.FLAG_GRANT_READ_URI_PERMISSION) != PackageManager.PERMISSION_GRANTED) {
            say("Choose a readable local WAV file.");
            return;
        }
        importing = true;
        add.setEnabled(false);
        say("Saving a private copy…");
        IO.execute(() -> {
            try {
                Shelf.Track track = storage.copy(getContentResolver(), uri);
                main.post(() -> {
                    if (isDestroyed() || isFinishing()) {
                        IO.execute(() -> track.file(getNoBackupFilesDir()).delete());
                        return;
                    }
                    importing = false;
                    add.setEnabled(true);
                    shelf.tracks.add(track);
                    rows.titles = shelf.libraryTitles();
                    say("Saved on this device.");
                    search.setText("");
                    if (release != null) fillAlbum(release);
                    changed();
                    list.setSelection(0);
                });
            } catch (IOException | RuntimeException failure) {
                main.post(() -> {
                    if (isDestroyed()) return;
                    importing = false;
                    add.setEnabled(true);
                    say("Could not save. Check PCM16 WAV format, access and space. Limit 512 MiB each, 2 GiB total.");
                });
            }
        });
    }

    @SuppressWarnings("deprecation")
    @Override public void onBackPressed() {
        if (panels == null || !panels.back()) super.onBackPressed();
    }

    private ListView recordings() {
        ListView view = new ListView(this);
        view.setItemsCanFocus(true);
        view.setDivider(null);
        view.setPadding(dp(16), 0, dp(16), 0);
        return view;
    }

    private boolean compact() {
        Configuration c = getResources().getConfiguration();
        return c.screenHeightDp < 620 || c.screenWidthDp < 350 || c.fontScale > 1.3f;
    }

    private void build() {
        LinearLayout root = column();
        root.setBackgroundColor(INK);
        list = recordings();
        LinearLayout header = column();
        header.setPadding(dp(16), dp(12), dp(16), 0);
        LinearLayout top = line();
        ImageView mark = new ImageView(this);
        mark.setImageDrawable(getApplicationInfo().loadIcon(getPackageManager()));
        mark.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        LinearLayout.LayoutParams size = new LinearLayout.LayoutParams(dp(36), dp(36));
        size.setMarginEnd(dp(10));
        top.addView(mark, size);
        top.addView(label("MPX", 28, PAPER), weight());
        add = button("Save WAV", "Save WAV offline", true, this::pick);
        top.addView(add);
        header.addView(top);
        LinearLayout tabs = compact() ? column() : line();
        library = button("Library", "Library, scroll to start", false, () -> list.setSelection(0));
        library.setSelected(true);
        library.setTextColor(GOLD);
        queue = button("Queue", "Queue", false, () -> panels.open(queuePage, queue));
        tabs.setPadding(0, dp(8), 0, dp(6));
        action(tabs, library);
        action(tabs, queue);
        settings = button("Settings", "Settings", false, this::diagnostics);
        action(tabs, settings);
        header.addView(tabs);
        header.addView(noticeLabel());
        search = new EditText(this);
        search.setHint("Search titles, artists, albums");
        search.setTextColor(PAPER);
        search.setHintTextColor(MUTED);
        search.setTextSize(16);
        search.setSingleLine(true);
        search.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        search.setImeOptions(EditorInfo.IME_ACTION_DONE | EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING);
        search.setFilters(new InputFilter[] {new InputFilter.LengthFilter(120)});
        search.addTextChangedListener(new TextWatcher() {
            @Override public void afterTextChanged(Editable value) {
                updateRows();
                list.setSelection(0);
            }
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {}
        });
        header.addView(search);
        empty = label("", 17, MUTED);
        empty.setPadding(dp(6), dp(20), dp(6), dp(20));
        header.addView(empty);
        Transport full = new Transport(true);
        LinearLayout player = column();
        player.setBackgroundColor(INK);
        Button minimize = button("Minimize player", "Minimize player", false, null);
        player.addView(minimize);
        ScrollView body = new ScrollView(this);
        body.addView(full);
        player.addView(body);
        panels = new Panels(this, new Panels.Page(root, library, "Library"),
                new Panels.Page(player, minimize, "Now playing"), () -> foreground.resumed && !scrub.busy());
        panels.handle(minimize, false);
        layout(root, header, list, rows);
        queueTitle = label("", 20, PAPER);
        queuePage = collection("Queue", queueTitle, recordings(), queueRows);
        albumTitle = label("", 20, PAPER);
        albumList = recordings();
        albumPage = collection("Recording details", albumTitle, albumList, albumRows);
        setContentView(panels);
    }

    private Panels.Page collection(String name, TextView heading, ListView records, Rows adapter) {
        LinearLayout page = column();
        page.setBackgroundColor(INK);
        Button close = button("Back to library", "Back to library", false, null);
        panels.handle(close, false);
        page.addView(close);
        heading.setPadding(0, dp(12), 0, dp(6));
        records.addHeaderView(heading, null, false);
        records.addHeaderView(noticeLabel(), null, false);
        layout(page, column(), records, adapter);
        return new Panels.Page(page, close, name);
    }

    private void layout(LinearLayout page, LinearLayout header, ListView records, Rows adapter) {
        Transport mini = new Transport(false);
        if (compact()) {
            header.setPadding(0, dp(12), 0, 0);
            header.addView(mini);
            records.addHeaderView(header);
            page.addView(records);
        } else {
            page.addView(header);
            page.addView(records, new LinearLayout.LayoutParams(-1, 0, 1));
            page.addView(mini);
        }
        records.setAdapter(adapter);
    }

    private void disableDiagnostics() {
        main.removeCallbacks(expiry);
        if (evidence != null) { evidence.dismiss(); evidence = null; }
        if (audio == null || audio.diagnostics == null) return;
        audio.diagnostics.clear();
        audio.diagnostics = null;
        settings.setText("Settings");
        settings.setContentDescription("Settings");
    }

    private void diagnostics() {
        long now = android.os.SystemClock.elapsedRealtime();
        if (audio.diagnostics != null && audio.diagnostics.expired(now)) disableDiagnostics();
        Diagnostics capture = audio.diagnostics;
        if (capture == null) {
            evidence = new AlertDialog.Builder(this).setTitle("Developer mode")
                    .setMessage("Keep the next playback attempt for up to five minutes in memory. "
                            + "Another Play replaces it. Leaving this app clears it. Nothing is sent.")
                    .setPositiveButton("Turn on", (dialog, which) -> foreground.invoke(() -> {
                        audio.diagnostics = new Diagnostics(android.os.SystemClock.elapsedRealtime());
                        main.postDelayed(expiry, Diagnostics.WINDOW);
                        settings.setText("Settings •");
                        settings.setContentDescription("Settings, recording diagnostics");
                    })).setNegativeButton("Cancel", null).show();
            return;
        }
        String report = capture.report(now);
        AlertDialog.Builder panel = new AlertDialog.Builder(this).setTitle("Diagnostics")
                .setMessage(report.isEmpty() ? "Press Play, then return to Settings."
                        : "Review before copying. Clipboard copies may sync or persist.\n\n" + report)
                .setNegativeButton("Turn off", (dialog, which) -> disableDiagnostics())
                .setNeutralButton("Clear", (dialog, which) -> capture.clear());
        if (!report.isEmpty()) {
            panel.setPositiveButton("Copy", (dialog, which) -> foreground.invoke(() -> {
                if (audio.diagnostics != capture || capture.expired(android.os.SystemClock.elapsedRealtime())) return;
                android.content.ClipboardManager clipboard = getSystemService(android.content.ClipboardManager.class);
                try {
                    if (clipboard != null) {
                        clipboard.setPrimaryClip(android.content.ClipData.newPlainText("MPX diagnostics", report));
                        return;
                    }
                } catch (RuntimeException unavailable) { /* Clipboard access may be restricted. */ }
                say("Could not copy diagnostics.");
            }));
        } else panel.setPositiveButton("Done", null);
        evidence = panel.show();
        evidence.setOnDismissListener(dialog -> {
            if (dialog == evidence) evidence = null;
        });
    }

    private final class PositionBar extends SeekBar
            implements SeekBar.OnSeekBarChangeListener, Navigation.Scrub.Target {
        private boolean stopped;

        PositionBar() {
            super(PlayerActivity.this);
            setProgressTintList(ColorStateList.valueOf(GOLD));
            setThumbTintList(ColorStateList.valueOf(GOLD));
            setContentDescription("Playback position");
            setOnSeekBarChangeListener(this);
        }

        @Override public boolean dispatchTouchEvent(MotionEvent event) {
            int action = event.getActionMasked();
            long down = event.getDownTime();
            if (action == MotionEvent.ACTION_DOWN) {
                if (!isEnabled() || !panels.accepts(this)
                        || !scrub.begin(this, down, shelf.selected, audio.phase())) return false;
                stopped = false;
            }
            if (action == MotionEvent.ACTION_CANCEL) {
                // A parent can synthesize cancellation with a new timestamp.
                scrub.abandon(this);
                progress(true);
                return true;
            }
            // Once invalidated, do not offer the rest of this stream to a
            // re-enabled widget, even if the next entry is another copy of A.
            if (!scrub.owns(this, down)) return true;
            if (!isEnabled() || event.getPointerCount() != 1) {
                scrub.cancel();
                progress(true);
                return true;
            }
            boolean handled = super.dispatchTouchEvent(event);
            if (!handled || action == MotionEvent.ACTION_UP) {
                boolean seek = scrub.finish(this, down, shelf.selected, audio.phase(),
                        handled && action == MotionEvent.ACTION_UP && stopped);
                if (seek && panels.accepts(this)) audio.seek(getProgress());
                else progress(true);
            }
            return handled;
        }

        @Override protected void onDetachedFromWindow() {
            scrub.abandon(this);
            super.onDetachedFromWindow();
        }

        @Override public void cancelTouch(long down) {
            MotionEvent cancel = MotionEvent.obtain(down, android.os.SystemClock.uptimeMillis(),
                    MotionEvent.ACTION_CANCEL, 0, 0, 0);
            try { super.dispatchTouchEvent(cancel); }
            finally { cancel.recycle(); }
        }

        @Override public void onStartTrackingTouch(SeekBar bar) {}
        @Override public void onStopTrackingTouch(SeekBar bar) { stopped = true; }
        @Override public void onProgressChanged(SeekBar bar, int value, boolean user) {
            // Outside a touch stream, keyboard and accessibility commands
            // seek directly. Touch can commit only after a matching UP.
            if (user && !scrub.busy() && isEnabled() && panels.accepts(this)) audio.seek(value);
        }
    }

    private final class Transport extends LinearLayout {
        private final TextView title, time;
        private final Button toggle, previous, next;
        private final SeekBar seek;
        private final Print cover;

        Transport(boolean expanded) {
            super(PlayerActivity.this);
            transports.add(this);
            setOrientation(VERTICAL);
            setPadding(dp(16), dp(12), dp(16), dp(6));
            setBackgroundColor(PANEL);
            title = label("", expanded ? 24 : 17, PAPER);
            if (expanded) {
                cover = new Print();
                LayoutParams art = new LayoutParams(dp(156), dp(156));
                art.gravity = Gravity.CENTER_HORIZONTAL;
                art.bottomMargin = dp(14);
                addView(cover, art);
                addView(title);
                addView(noticeLabel());
                previous = button("Previous", "Previous queue item", false, audio::previous);
            } else {
                cover = null;
                previous = null;
                LinearLayout row = line();
                title.setMaxLines(2);
                title.setEllipsize(android.text.TextUtils.TruncateAt.END);
                row.addView(title, weight());
                Button expand = button("Expand", "Expand player", false, null);
                panels.handle(expand, true);
                row.addView(expand);
                addView(row);
            }
            LinearLayout actions = expanded && compact() ? column() : line();
            toggle = button("Play", "Play", true, audio::toggle);
            next = button("Next", "Next", false, audio::next);
            if (previous != null) action(actions, previous);
            action(actions, toggle);
            action(actions, next);
            time = label("", 14, MUTED);
            addView(actions);
            addView(time);
            seek = new PositionBar();
            addView(seek, new LayoutParams(-1, dp(48)));
        }

        void update() {
            setVisibility(shelf.entries.isEmpty() ? GONE : VISIBLE);
            if (shelf.entries.isEmpty()) return;
            Shelf.Entry display = shelf.selected == null ? shelf.entries.get(0) : shelf.selected;
            Shelf.Track track = display.track;
            String name = audio.phase().label + " · " + track.title + legacyNote(track);
            if (cover != null) {
                cover.seed = track.id.hashCode();
                cover.invalidate();
                if (!track.artist.isEmpty()) name += "\n" + track.artist;
                if (!track.album.isEmpty()) name += "\n" + track.album;
                name += (shelf.selected == null ? "\nPlay starts at item 1" :
                        "\nQueue item " + (shelf.entries.indexOf(display) + 1)) + " of " + shelf.entries.size();
                previous.setEnabled(shelf.entries.indexOf(shelf.selected) > 0);
            }
            title.setText(name);
            String action = audio.active() ? "Pause" : "Play";
            toggle.setText(action);
            toggle.setContentDescription(action);
            next.setEnabled(shelf.selected != null);
            seek.setVisibility(shelf.selected == null ? GONE : VISIBLE);
            seek.setEnabled(audio.phase() != Playback.Phase.PREPARING);
        }

        @Override protected void onVisibilityChanged(View changed, int visibility) {
            super.onVisibilityChanged(changed, visibility);
            if (seek != null && visibility == VISIBLE && isShown()) position(timecode());
        }

        void position(String value) {
            if (!value.contentEquals(time.getText())) time.setText(value);
            if (!scrub.busy() && shelf.selected != null) {
                seek.setMax(shelf.selected.track.duration);
                seek.setKeyProgressIncrement(10_000);
                seek.setProgress(shelf.position);
            }
        }
    }

    private TextView noticeLabel() {
        TextView status = label("", 15, GOLD);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        notices.add(status);
        return status;
    }

    private void say(String message) { notice = message; showNotice(); }
    private void showNotice() {
        String message = saveFailed ? "Changes are in memory only. Check free space." : notice;
        for (TextView status : notices) {
            if (!message.contentEquals(status.getText())) status.setText(message);
            status.setVisibility(message.isEmpty() ? View.GONE : View.VISIBLE);
        }
    }

    private void refresh() {
        // Cancel before update() hides or disables the native control.
        scrub.changed(shelf.selected, audio.phase());
        showNotice();
        String count = "Queue · " + shelf.entries.size();
        queue.setText(count);
        queue.setContentDescription(count);
        queueTitle.setText(shelf.entries.isEmpty() ? "Queue is empty. Choose Queue beside a recording." : count);
        search.setVisibility(shelf.tracks.isEmpty() ? View.GONE : View.VISIBLE);
        queueRows.notifyDataSetChanged();
        for (Transport control : transports) control.update();
        progress(true);
    }

    private String timecode() {
        return shelf.selected == null ? "" : clock(shelf.position) + " / " + clock(shelf.selected.track.duration);
    }

    private void progress(boolean all) {
        String value = timecode();
        for (Transport control : transports)
            if (all || control.isShown()) control.position(value);
    }

    private void updateRows() {
        rows.visible.clear();
        String query = search.getText().toString().toLowerCase(Locale.ROOT);
        for (Shelf.Track track : shelf.tracks) if (track.matches(query)) rows.visible.add(track);
        empty.setVisibility(rows.getCount() == 0 ? View.VISIBLE : View.GONE);
        empty.setText(shelf.tracks.isEmpty() ? "Save a local 16-bit PCM WAV to listen offline. Keep the original."
                : "No recordings match this search.");
        rows.notifyDataSetChanged();
    }

    private void enqueue(Shelf.Track track, boolean play) {
        Shelf.Entry entry = shelf.append(track);
        if (entry == null) { say("Queue full. Remove a queue item first."); return; }
        say("");
        if (play) audio.select(entry);
        else changed();
    }

    private static String legacyNote(Shelf.Track track) {
        return track.legacy() ? " · Unverified copy" : "";
    }

    private String metadata(Shelf.Track track) {
        String artist = track.artist.isEmpty() ? "Artist unavailable" : track.artist;
        String album = track.album.isEmpty() ? "Album unavailable" : track.album;
        String format = "PCM 16-bit  ·  " + track.rate + " Hz  ·  " + (track.channels == 1 ? "Mono" : "Stereo");
        return artist + "\n" + album
                + "\n\n" + format + "\n" + clock(track.duration) + "  ·  Saved on this device"
                + (track.legacy() ? "\n\nUnverified copy. Save the original again to check the new copy on restore." : "");
    }

    private void fillAlbum(Shelf.Track track) {
        albumRows.visible.clear();
        for (Shelf.Track copy : shelf.tracks)
            if (track.sharesAlbum(copy)) albumRows.visible.add(copy);
        albumRows.notifyDataSetChanged();
    }

    private void details(Shelf.Track track, View opener) {
        if (track != release) {
            release = track;
            albumTitle.setText(track.title + "\n" + metadata(track));
            fillAlbum(track);
            albumList.setSelection(0);
        }
        panels.open(albumPage, opener);
    }

    private final class Rows extends BaseAdapter {
        private final boolean queued;
        Rows(boolean queued) { this.queued = queued; }
        final ArrayList<Shelf.Track> visible = new ArrayList<>();
        IdentityHashMap<Shelf.Track, String> titles;
        @Override public int getCount() { return queued ? shelf.entries.size() : visible.size(); }
        @Override public Shelf.Track getItem(int i) {
            return queued ? shelf.entries.get(i).track : visible.get(i);
        }
        @Override public long getItemId(int i) { return i; }
        @Override public View getView(int i, View reuse, ViewGroup parent) {
            Tile tile = reuse == null ? new Tile(queued, this == albumRows) : (Tile) reuse;
            tile.bind(getItem(i), queued ? shelf.entries.get(i) : null, i);
            return tile;
        }
    }

    private final class Tile extends LinearLayout {
        private final TextView name, caption;
        private final Print print;
        private final LinearLayout info;
        private final Button first, second, third;
        private Shelf.Track track;
        private Shelf.Entry entry;

        Tile(boolean queued, boolean inAlbum) {
            super(PlayerActivity.this);
            setOrientation(VERTICAL);
            setPadding(0, dp(14), 0, dp(8));
            info = line();
            print = new Print();
            info.addView(print, new LayoutParams(dp(54), dp(54)));
            LinearLayout titles = column();
            titles.setPadding(dp(12), 0, 0, 0);
            name = label("", 18, PAPER);
            caption = label("", 14, MUTED);
            titles.addView(name);
            titles.addView(caption);
            info.addView(titles, weight());
            info.setFocusable(true);
            info.setOnClickListener(click(() -> {
                if (entry != null) audio.select(entry);
                else if (inAlbum) new AlertDialog.Builder(PlayerActivity.this).setTitle(track.title)
                        .setMessage(metadata(track)).setPositiveButton("Done", null).show();
                else details(track, info);
            }));
            addView(info);
            LinearLayout actions = compact() ? column() : line();
            actions.setPadding(0, dp(6), 0, 0);
            if (queued) {
                first = button("Up", "", false, () -> shift(-1));
                second = button("Down", "", false, () -> shift(1));
                third = button("Remove", "", false, () -> {
                    if (shelf.remove(entry)) changed();
                });
            } else {
                first = button("Queue", "", false, () -> enqueue(track, false));
                second = button("Play", "", true, () -> enqueue(track, true));
                third = null;
            }
            action(actions, first);
            action(actions, second);
            if (third != null) action(actions, third);
            addView(actions);
        }

        private void shift(int delta) {
            int from = shelf.entries.indexOf(entry);
            if (from >= 0 && shelf.move(entry, from + delta)) changed();
        }

        void bind(Shelf.Track value, Shelf.Entry row, int index) {
            track = value;
            entry = row;
            boolean current = row != null && row == shelf.selected;
            print.seed = track.id.hashCode();
            print.invalidate();
            name.setText((row == null ? "" : (index + 1) + " · ") + track.title);
            name.setTextColor(current ? GOLD : PAPER);
            String by = track.artist.isEmpty() ? "Artist unavailable" : track.artist;
            caption.setText((current ? audio.phase().label : by) + "  ·  " + clock(track.duration) + legacyNote(track));
            info.setSelected(current);
            if (row == null) {
                String label = rows.titles.get(track);
                // An old copy's status must not collide with a literal title.
                String status = track.legacy() ? "Unverified copy · " : "";
                info.setContentDescription(status + "Details for " + label + ", " + by + ", " + clock(track.duration));
                first.setContentDescription(status + "Queue " + label);
                second.setContentDescription(status + "Play " + label);
            } else {
                String item = "queue item " + (index + 1) + " of " + shelf.entries.size() + ", " + track.title + legacyNote(track);
                info.setContentDescription("Play " + item + " from the beginning"
                        + (current ? ", " + audio.phase().label : ""));
                first.setContentDescription("Move up, " + item);
                second.setContentDescription("Move down, " + item);
                third.setContentDescription("Remove " + item);
                first.setEnabled(index > 0);
                second.setEnabled(index + 1 < shelf.entries.size());
                third.setEnabled(!current);
            }
        }
    }

    // A small original print per local copy. No embedded or remote artwork.
    private final class Print extends View {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        int seed;
        Print() {
            super(PlayerActivity.this);
            setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        }
        @Override protected void onDraw(Canvas canvas) {
            float width = getWidth();
            paint.setStyle(Paint.Style.FILL);
            paint.setColor((seed & 1) == 0 ? GOLD : 0xff76d6bf);
            canvas.drawRoundRect(0, 0, width, width, dp(7), dp(7), paint);
            paint.setColor(INK);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeWidth(width * 0.035f);
            for (int i = 0; i < 10; i++) {
                float x = width * (0.14f + 0.08f * i);
                float h = width * (0.08f + ((seed >>> (i * 3)) & 7) * 0.035f);
                canvas.drawLine(x, width / 2 - h, x, width / 2 + h, paint);
            }
        }
    }

    private static String clock(int ms) {
        return String.format(Locale.ROOT, "%d:%02d", ms / 60_000, (ms / 1000) % 60);
    }

    private int dp(int value) {
        return Math.round(getResources().getDisplayMetrics().density * value);
    }

    private LinearLayout.LayoutParams weight() { return new LinearLayout.LayoutParams(0, -2, 1); }
    private LinearLayout column() {
        LinearLayout view = new LinearLayout(this);
        view.setOrientation(LinearLayout.VERTICAL);
        return view;
    }
    private LinearLayout line() {
        LinearLayout view = new LinearLayout(this);
        view.setGravity(Gravity.CENTER_VERTICAL);
        return view;
    }
    private TextView label(String text, int size, int color) {
        TextView view = new TextView(this);
        view.setText(text);
        view.setTextSize(size);
        view.setTextColor(color);
        return view;
    }
    private View.OnClickListener click(Runnable action) {
        return view -> {
            if (panels != null && panels.accepts(view)) foreground.invoke(action);
        };
    }

    private void action(LinearLayout actions, Button button) {
        if (actions.getOrientation() == LinearLayout.VERTICAL) actions.addView(button);
        else actions.addView(button, weight());
    }

    private Button button(String text, String description, boolean primary, Runnable action) {
        Button button = new Button(this);
        button.setText(text);
        button.setContentDescription(description);
        button.setAllCaps(false);
        button.setSingleLine(false);
        button.setTextSize(15);
        button.setMinWidth(0);
        button.setMinHeight(dp(48));
        button.setPadding(dp(10), 0, dp(10), 0);
        button.setTextColor(new ColorStateList(new int[][] {{-android.R.attr.state_enabled}, {}},
                new int[] {0xff858e95, primary ? INK : PAPER}));
        GradientDrawable shape = new GradientDrawable();
        shape.setCornerRadius(dp(14));
        shape.setColor(primary ? GOLD : PANEL);
        button.setBackground(new android.graphics.drawable.RippleDrawable(
                ColorStateList.valueOf(0x44ffffff),
                new android.graphics.drawable.InsetDrawable(shape, dp(2), 0, dp(2), 0), null));
        if (action != null) button.setOnClickListener(click(action));
        return button;
    }
}
