package org.example.mpxlocal;

// Owned by the foreground activity, cleared on pause. Each start replaces
// the previous attempt. No MediaPlayer, source path or free text is retained.
final class Diagnostics {
    enum Stage {
        PLAY("play.requested", "pending"), OPEN("input.open", "ok"),
        PREPARED("media.prepared", "ok"), START("output.start", "ok"),
        FOCUS("output.focus", "rejected"), TIMEOUT("media.prepare", "timeout"),
        FAILURE("media.error", "failed"), PAUSE("play.paused", "cancelled"),
        COMPLETE("play.end", "ok");

        final String event, result;
        Stage(String event, String result) { this.event = event; this.result = result; }
    }

    static final long WINDOW = 300_000;
    private final long end;
    private final Stage[] events = new Stage[12];
    private final int[] elapsed = new int[12];
    private int count, lost;
    private long start;

    Diagnostics(long now) { end = now + WINDOW; }
    boolean expired(long now) { return now >= end; }

    void add(Stage stage, long now) {
        if (expired(now)) { clear(); return; }
        if (stage == Stage.PLAY) { clear(); start = now; }
        else if (count == 0) return;
        if (count == events.length) { lost++; return; }
        events[count] = stage;
        elapsed[count++] = (int) (now - start);
    }

    void clear() {
        java.util.Arrays.fill(events, null);
        java.util.Arrays.fill(elapsed, 0);
        count = lost = 0;
    }

    String report(long now) {
        if (expired(now)) clear();
        if (count == 0) return "";
        final String prefix = "{\"v\":1,\"src\":\"client\",\"seq\":";
        StringBuilder body = new StringBuilder(prefix)
                .append("0,\"ms\":0,\"op\":0,\"event\":\"capture.begin\"}\n");
        for (int i = 0; i < count; i++) {
            Stage stage = events[i];
            body.append(prefix).append(i + 1).append(",\"ms\":").append(elapsed[i])
                    .append(",\"op\":1,\"event\":\"").append(stage.event)
                    .append("\",\"result\":\"").append(stage.result).append("\"}\n");
        }
        return body.append(prefix).append(count + 1).append(",\"ms\":").append(elapsed[count - 1])
                .append(",\"op\":0,\"event\":\"capture.end\",\"lost\":").append(lost)
                .append(",\"writer_dropped\":").append(lost)
                .append(",\"overwritten\":0,\"contended\":0,\"suppressed\":0,\"complete\":")
                .append(lost == 0).append("}\n").toString();
    }
}
