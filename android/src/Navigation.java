package org.example.mpxlocal;

// One activity, one retained browsing surface and an optional player on top.
// Routes contain no copy of the library, transport or playback position.
final class Navigation<T> {
    private final T library, player;
    private T browse;
    private boolean expanded;

    Navigation(T library, T player) {
        this.library = browse = library;
        this.player = player;
    }

    T current() { return expanded ? player : browse; }
    T previous() { return expanded ? browse : browse == library ? null : library; }

    boolean open(T target) {
        if (target == null || expanded || target == library) return false;
        if (target == player) expanded = true;
        else if (browse == library) browse = target;
        else return false;
        return true;
    }

    boolean back() {
        if (expanded) expanded = false;
        else if (browse != library) browse = library;
        else return false;
        return true;
    }

    // Android reports a physical edge, independent of the language direction.
    // Dismiss the player vertically from either side. Preview never pops a page.
    float preview(float progress, boolean rightEdge, boolean motion) {
        if (!motion || previous() == null || !(progress > 0)) return 0;
        return Math.min(progress, 1) * (rightEdge && !expanded ? -1 : 1);
    }

    // The platform can disable a seek bar during a drag without a stop
    // callback. Capture the occurrence on DOWN, before tracking may start.
    static final class Scrub {
        interface Target { void cancelTouch(long downTime); }

        private Target owner;
        private long downTime;
        private Shelf.Entry entry;
        private Enum<?> phase;

        boolean busy() { return owner != null; }

        boolean begin(Target bar, long down, Shelf.Entry selected, Enum<?> state) {
            if (busy() || selected == null) return false;
            owner = bar;
            downTime = down;
            entry = selected;
            phase = state;
            return true;
        }

        boolean owns(Target bar, long down) { return busy() && bar == owner && down == downTime; }

        void abandon(Target bar) {
            if (owner == bar) cancel();
        }

        void changed(Shelf.Entry selected, Enum<?> state) {
            if (entry != selected || phase != state) cancel();
        }

        void cancel() {
            if (busy()) {
                // Fence callbacks from the native cancellation itself.
                try { owner.cancelTouch(downTime); }
                finally { clear(); }
            }
        }

        boolean finish(Target bar, long down, Shelf.Entry selected, Enum<?> state, boolean released) {
            if (!owns(bar, down)) return false;
            boolean apply = released && entry == selected && phase == state;
            clear();
            return apply;
        }

        private void clear() {
            owner = null;
            entry = null;
            phase = null;
        }
    }

    // Only a labelled action button starts this gesture. Use raw coordinates
    // so translating the sheet cannot feed back into its own drag distance.
    static final class Pull {
        enum Result { TAP, COMMIT, CANCEL }
        private final float slop, threshold;
        private float x, y, direction, travel;
        private boolean active, moved;

        Pull(float slop, float distance) {
            this.slop = slop;
            threshold = Math.max(distance, 2 * slop);
        }

        void start(boolean expand, float left, float top) {
            x = left;
            y = top;
            direction = expand ? -1 : 1;
            travel = 0;
            active = true;
            moved = false;
        }

        float move(float left, float top) {
            if (!active) return 0;
            float dx = Math.abs(left - x), dy = (top - y) * direction;
            if (!moved && Math.max(dx, Math.abs(dy)) <= slop) return 0;
            if ((!moved && dy <= slop) || (dx > slop && dx >= Math.abs(dy))) {
                cancel();
                return 0;
            }
            moved = true;
            travel = Math.max(0, dy - slop);
            return travel;
        }

        Result finish(float left, float top) {
            move(left, top);
            Result result = !active ? Result.CANCEL : !moved ? Result.TAP
                    : travel >= threshold ? Result.COMMIT : Result.CANCEL;
            cancel();
            return result;
        }

        void cancel() { active = false; }
    }
}
