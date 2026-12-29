package org.example.mpxlocal;

public final class DiagnosticsChecks {
    public static void main(String[] args) {
        Diagnostics d = new Diagnostics(10);
        d.add(Diagnostics.Stage.OPEN, 13);
        if (!d.report(14).isEmpty()) throw new AssertionError();
        d.add(Diagnostics.Stage.PLAY, 18);
        d.add(Diagnostics.Stage.FOCUS, 27);
        if (!d.report(30).contains("\"ms\":9,\"op\":1,\"event\":\"output.focus\"")) throw new AssertionError();
        d.clear();
        d.add(Diagnostics.Stage.FAILURE, 31);
        if (!d.report(32).isEmpty()) throw new AssertionError();
        d.add(Diagnostics.Stage.PLAY, 40);
        for (int i = 0; i < 5000; i++) d.add(Diagnostics.Stage.OPEN, 42);
        String report = d.report(43);
        if (report.length() > 2048 || !report.contains("\"lost\":4989")
                || !report.contains("\"complete\":false")) throw new AssertionError();
        d.add(Diagnostics.Stage.PLAY, 44);
        if (d.report(45).contains("input.open") || !d.report(300010).isEmpty()) throw new AssertionError();
        System.out.println("Android diagnostic selection, rejection, clear, loss and expiry passed");
    }
}
