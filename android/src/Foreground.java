package org.example.mpxlocal;

// Owned by one activity on its main looper. Check at delivery, since a
// pending row click can arrive after onPause has released the player.
final class Foreground {
    boolean resumed;

    void invoke(Runnable action) {
        if (resumed) action.run();
    }
}
