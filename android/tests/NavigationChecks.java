package org.example.mpxlocal;

import java.io.IOException;
import java.util.Arrays;
import java.util.UUID;

// Host checks of the production route and pointer decisions. Android delivers
// the actual gestures, announcement, view focus and media callbacks.
public final class NavigationChecks {
    private static void check(boolean ok) {
        if (!ok) throw new AssertionError();
    }

    private static void motion() {
        Navigation.Pull drag = new Navigation.Pull(8, 72);
        for (boolean up : new boolean[] {false, true}) {
            int dy = up ? -1 : 1;
            drag.start(up, 100, 300);
            check(drag.finish(104, 302) == Navigation.Pull.Result.TAP);
            drag.start(up, 100, 300);
            check(drag.move(102, 300 + dy * 110) == 102);
            check(drag.move(102, 300 + dy * 30) == 22);
            check(drag.finish(100, 300) == Navigation.Pull.Result.CANCEL);
            drag.start(up, 100, 300);
            check(drag.finish(100, 300 + dy * 79) == Navigation.Pull.Result.CANCEL);
            drag.start(up, 100, 300);
            check(drag.finish(100, 300 + dy * 80) == Navigation.Pull.Result.COMMIT);
            check(drag.finish(100, 300 + dy * 80) == Navigation.Pull.Result.CANCEL);
            drag.start(up, 100, 300);
            drag.move(101, 300 + dy * 110);
            drag.cancel();
            check(drag.finish(101, 300 + dy * 120) == Navigation.Pull.Result.CANCEL);
            drag.start(up, 100, 300);
            check(drag.finish(100, 300 - dy * 200) == Navigation.Pull.Result.CANCEL);
            for (int dx : new int[] {-200, 200}) {
                drag.start(up, 100, 300);
                check(drag.move(100 + dx, 300 + dy * 40) == 0);
                check(drag.finish(100, 300 + dy * 140) == Navigation.Pull.Result.CANCEL);
                drag.start(up, 100, 300);
                drag.move(100, 300 + dy * 150);
                check(drag.finish(100 + dx, 300 + dy * 120) == Navigation.Pull.Result.CANCEL);
            }
        }
    }

    public static void main(String[] args) throws IOException {
        motion();
        Object library = new Object(), album = new Object(), queue = new Object(), player = new Object();
        Navigation<Object> route = new Navigation<>(library, player);
        check(route.current() == library && !route.back() && !route.open(library));
        Shelf shelf = new Shelf();
        Shelf.Track first = new Shelf.Track(UUID.randomUUID(), "A", "Paper Glass", "Inlet",
                44, 48000, 1, 6000, null);
        Shelf.Track other = new Shelf.Track(UUID.randomUUID(), "B", "Paper Glass", "Inlet",
                44, 48000, 1, 6000, null);
        Shelf.Track unknown = new Shelf.Track(UUID.randomUUID(), "A", "", "Inlet", 44, 48000, 1, 6000, null);
        Shelf.Track unnamed = new Shelf.Track(UUID.randomUUID(), "B", "", "Inlet", 44, 48000, 1, 6000, null);
        check(first.sharesAlbum(other) && unknown.sharesAlbum(unknown));
        check(!first.sharesAlbum(unknown) && !unknown.sharesAlbum(unnamed));
        shelf.tracks.addAll(Arrays.asList(first, other));
        Shelf.Entry a = shelf.append(first), b = shelf.append(other), again = shelf.append(first);
        check(shelf.select(again));
        shelf.position = 2300;
        for (Object page : new Object[] {library, album, queue}) {
            check(route.preview(.5f, false, true) == 0);
            if (page != library) {
                check(route.open(page) && !route.open(queue));
                check(route.preview(.7f, false, true) == .7f && route.preview(.7f, true, true) == -.7f);
                check(route.preview(.7f, false, false) == 0 && route.current() == page);
            }
            check(route.open(player) && !route.open(album) && !route.open(player));
            for (boolean right : new boolean[] {true, false}) {
                check(route.preview(1.5f, right, true) == 1 && route.preview(.3f, right, true) == .3f);
                check(route.preview(-1, right, true) == 0 && route.preview(Float.NaN, right, true) == 0);
                check(route.preview(.7f, right, false) == 0 && route.preview(0, right, true) == 0);
                check(route.previous() == page && route.current() == player);
            }
            check(route.back() && route.current() == page);
            if (page != library) {
                check(route.previous() == library && route.back());
                check(route.open(page) && route.current() == page && route.back());
            }
            check(!route.back() && route.current() == library);
            check(shelf.selected == again && shelf.position == 2300);
        }
        check(shelf.entries.equals(Arrays.asList(a, b, again)));
        check(shelf.previous() == b && shelf.select(shelf.previous()));
        check(shelf.selected == b && shelf.position == 0);
        check(shelf.select(shelf.previous()) && shelf.selected == a);
        check(shelf.previous() == null && !shelf.select(null) && shelf.selected == a);
        check(shelf.advance() && shelf.selected == b && shelf.advance() && shelf.selected == again);
        check(shelf.move(b, 0) && shelf.previous() == a);
        System.out.println("Back stack, pull threshold, reversal, cancellation and repeated occurrences passed.");
    }
}
