package org.example.mpxlocal;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioManager;
import android.media.MediaPlayer;
import android.os.Handler;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;

// All transitions, including native callbacks, run on the UI looper. Each
// preparation owns a fresh player. Releasing it invalidates all late events.
final class Playback {
    enum Phase {
        READY("Ready"), PREPARING("Preparing"), PLAYING("Playing"),
        PAUSED("Paused"), ENDED("Queue finished"), UNAVAILABLE("Audio unavailable");
        final String label;
        Phase(String label) { this.label = label; }
    }

    private final Shelf shelf;
    private final File root;
    private final AudioManager audio;
    private final Handler main;
    private final Runnable changed;
    private final AudioAttributes attributes = new AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build();
    private MediaPlayer player;
    private AudioFocusRequest focus;
    private Phase phase;
    Diagnostics diagnostics;
    private void record(Diagnostics.Stage stage) {
        if (diagnostics != null) diagnostics.add(stage, android.os.SystemClock.elapsedRealtime());
    }
    private final Runnable timeout = () -> {
        if (phase == Phase.PREPARING) { record(Diagnostics.Stage.TIMEOUT); fail(player); }
    };

    Playback(Context app, Shelf shelf, Handler main, Runnable changed) {
        this.shelf = shelf;
        root = app.getNoBackupFilesDir();
        audio = app.getSystemService(AudioManager.class);
        this.main = main;
        this.changed = changed;
        phase = shelf.selected == null ? Phase.READY : Phase.PAUSED;
    }

    Phase phase() { return phase; }
    boolean active() { return phase == Phase.PLAYING || phase == Phase.PREPARING; }

    void toggle() {
        if (active()) pause();
        else if (shelf.selected != null) start();
        else if (!shelf.entries.isEmpty()) select(shelf.entries.get(0));
    }

    void select(Shelf.Entry entry) {
        if (!shelf.select(entry)) return;
        start();
    }

    void seek(int position) {
        if (shelf.selected == null) return;
        shelf.position = Math.max(0, Math.min(position, shelf.selected.track.duration - 1));
        if (active()) start();
        else changed.run();
    }

    void previous() {
        Shelf.Entry entry = shelf.previous();
        if (entry == null) return;
        boolean resume = active();
        release();
        shelf.select(entry);
        phase = Phase.PAUSED;
        if (resume) start();
        else changed.run();
    }

    void next() {
        if (shelf.selected == null) return;
        boolean resume = active();
        release();
        phase = shelf.advance() ? Phase.PAUSED : Phase.ENDED;
        if (resume && shelf.selected != null) start();
        else changed.run();
    }

    void sample() {
        if (phase != Phase.PLAYING) return;
        try {
            int cursor = player.getCurrentPosition();
            shelf.position = Math.max(0, Math.min(cursor, shelf.selected.track.duration - 1));
        } catch (IllegalStateException failure) {
            fail(player);
        }
    }

    void pause() {
        if (!active()) return;
        sample();
        if (!active()) return;
        record(Diagnostics.Stage.PAUSE);
        release();
        phase = Phase.PAUSED;
        changed.run();
    }

    private void start() {
        release();
        record(Diagnostics.Stage.PLAY);
        phase = Phase.PREPARING;
        try {
            MediaPlayer next = new MediaPlayer();
            player = next;
            next.setAudioAttributes(attributes);
            next.setOnErrorListener((source, what, extra) -> {
                fail(source);
                return true;
            });
            next.setOnCompletionListener(source -> {
                if (source == player && phase == Phase.PLAYING) {
                    record(Diagnostics.Stage.COMPLETE);
                    next();
                }
            });
            next.setOnPreparedListener(source -> {
                if (source != player || phase != Phase.PREPARING) return;
                try {
                    record(Diagnostics.Stage.PREPARED);
                    if (shelf.position > 0) {
                        source.setOnSeekCompleteListener(this::begin);
                        source.seekTo(shelf.position, MediaPlayer.SEEK_CLOSEST);
                    } else begin(source);
                } catch (RuntimeException failure) { fail(source); }
            });
            try (FileInputStream in = new FileInputStream(shelf.selected.track.file(root))) {
                next.setDataSource(in.getFD());
                record(Diagnostics.Stage.OPEN);
            }
            main.postDelayed(timeout, 12_000);
            next.prepareAsync();
            changed.run();
        } catch (IOException | RuntimeException failure) { fail(player); }
    }

    private void begin(MediaPlayer source) {
        if (source != player || phase != Phase.PREPARING) return;
        try {
            focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                    .setAudioAttributes(attributes)
                    .setWillPauseWhenDucked(true)
                    .setOnAudioFocusChangeListener(change -> {
                        if (source == player && change != AudioManager.AUDIOFOCUS_GAIN) pause();
                    }, main).build();
            if (audio == null || audio.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                record(Diagnostics.Stage.FOCUS);
                fail(source);
                return;
            }
            main.removeCallbacks(timeout);
            source.start();
            record(Diagnostics.Stage.START);
            phase = Phase.PLAYING;
            changed.run();
        } catch (RuntimeException failure) { fail(source); }
    }

    private void fail(MediaPlayer source) {
        if (source != player || !active()) return;
        release();
        record(Diagnostics.Stage.FAILURE);
        phase = Phase.UNAVAILABLE;
        changed.run();
    }

    private void release() {
        main.removeCallbacks(timeout);
        MediaPlayer old = player;
        player = null;
        if (old != null) old.release();
        if (focus != null && audio != null) audio.abandonAudioFocusRequest(focus);
        focus = null;
    }
}
