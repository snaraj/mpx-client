package org.example.mpxlocal;

import android.animation.ValueAnimator;
import android.app.Activity;
import android.os.Build;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityManager;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.FrameLayout;

import java.util.function.BooleanSupplier;

// The shelf stays attached. A preview translates only the top panel. Nothing
// underneath accepts focus until the system or the handle commits the move.
final class Panels extends FrameLayout {
    static final class Page {
        final ViewGroup view;
        final Button first;
        private View opener;

        Page(ViewGroup view, Button first, String name) {
            this.view = view;
            this.first = first;
            view.setClickable(true);
            view.setFocusable(false);
            if (Build.VERSION.SDK_INT >= 28) view.setAccessibilityPaneTitle(name);
        }

        void show(boolean active) {
            view.setDescendantFocusability(active ? FOCUS_AFTER_DESCENDANTS : FOCUS_BLOCK_DESCENDANTS);
            view.setImportantForAccessibility(active ? IMPORTANT_FOR_ACCESSIBILITY_AUTO
                    : IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
            view.setVisibility(active ? VISIBLE : INVISIBLE);
        }
    }

    private final Activity activity;
    private final Page player;
    private final Navigation<Page> route;
    private final Navigation.Pull pull;
    private final AccessibilityManager accessibility;
    private final BooleanSupplier allowed;
    private Runnable unregister;
    private boolean systemBack;
    private View held;

    Panels(Activity activity, Page library, Page player, BooleanSupplier allowed) {
        super(activity);
        this.activity = activity;
        this.player = player;
        this.allowed = allowed;
        route = new Navigation<>(library, player);
        accessibility = activity.getSystemService(AccessibilityManager.class);
        pull = new Navigation.Pull(ViewConfiguration.get(activity).getScaledTouchSlop(),
                72 * getResources().getDisplayMetrics().density);
        setFitsSystemWindows(true);
        setMotionEventSplittingEnabled(false);
        setImportantForAutofill(IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS);
        addView(library.view);
    }

    boolean accepts(View view) {
        return held == null && !systemBack && view.isShown() && allowed.getAsBoolean();
    }

    @Override public boolean dispatchTouchEvent(MotionEvent event) {
        if (systemBack && event.getActionMasked() != MotionEvent.ACTION_CANCEL) return true;
        // A child layout may split two fingers between different buttons.
        if (held != null && event.getPointerCount() > 1) {
            MotionEvent interrupted = MotionEvent.obtain(event);
            interrupted.setAction(MotionEvent.ACTION_CANCEL);
            try { super.dispatchTouchEvent(interrupted); }
            finally { interrupted.recycle(); cancel(); }
            return true;
        }
        return super.dispatchTouchEvent(event);
    }

    // Attach once. Do not detach a ListView and recycle its rows on Back.
    private void attach(Page page) {
        if (page.view.getParent() == null) {
            page.show(false);
            addView(page.view);
        } else page.view.bringToFront();
    }

    void open(Page page, View opener) {
        if (!accepts(opener)) return;
        Page old = route.current();
        if (!route.open(page)) return;
        InputMethodManager keyboard = activity.getSystemService(InputMethodManager.class);
        if (keyboard != null) keyboard.hideSoftInputFromWindow(getWindowToken(), 0);
        page.opener = opener;
        old.show(false);
        attach(page);
        page.show(true);
        focus(page.first);
        if (Build.VERSION.SDK_INT >= 33 && unregister == null) unregister = NativeBack.register(activity, this);
    }

    boolean back() {
        if (held != null) { cancel(); return true; }
        Page old = route.current();
        if (route.previous() == null) return false;
        cancel();
        if (!allowed.getAsBoolean()) return true;
        route.back();
        old.show(false);
        Page prior = route.current();
        prior.show(true);
        focus(old.opener.isShown() && old.opener.isEnabled() ? old.opener : prior.first);
        old.opener = null;
        if (route.previous() == null) detachBack();
        return true;
    }

    private void focus(View target) {
        if (accessibility.isTouchExplorationEnabled()) {
            target.post(() -> {
                if (target.isShown() && allowed.getAsBoolean())
                    target.performAccessibilityAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS, null);
            });
        } else if (!isInTouchMode()) target.requestFocus();
    }

    private void detachBack() {
        if (unregister != null) { unregister.run(); unregister = null; }
    }

    @Override protected void onDetachedFromWindow() {
        cancel();
        detachBack();
        super.onDetachedFromWindow();
    }

    private boolean motion() {
        return ValueAnimator.areAnimatorsEnabled() && !accessibility.isTouchExplorationEnabled();
    }

    // Only labelled handles recognize pulls. Keep the seek bar, scroll views,
    // artwork and both system edges outside the recognizer.
    void handle(Button button, boolean expand) {
        button.setOnClickListener(v -> {
            if (expand) open(player, button);
            else if (accepts(button)) back();
        });
        button.setOnTouchListener((v, event) -> {
            int action = event.getActionMasked();
            float x = event.getRawX(), y = event.getRawY();
            if (action == MotionEvent.ACTION_DOWN) {
                if (!accepts(button) || !button.isEnabled()) return true;
                if (accessibility.isTouchExplorationEnabled()) return false;
                held = v;
                pull.start(expand, x, y);
                v.getParent().requestDisallowInterceptTouchEvent(true);
                v.setPressed(true);
            } else if (held != v) return false;
            else if (event.getPointerCount() != 1 || action == MotionEvent.ACTION_CANCEL
                    || !allowed.getAsBoolean() || accessibility.isTouchExplorationEnabled()) cancel();
            else if (action == MotionEvent.ACTION_MOVE) {
                float travel = pull.move(x, y);
                if (!motion()) return true;
                if (expand) {
                    if (player.view.getParent() == null || player.view.getVisibility() != VISIBLE) {
                        if (travel == 0) return true;
                        attach(player);
                    }
                    player.view.setTranslationY(Math.max(0, getHeight() - travel));
                    player.view.setVisibility(travel > 0 ? VISIBLE : INVISIBLE);
                } else preview(0, travel);
            } else if (action == MotionEvent.ACTION_UP) {
                Navigation.Pull.Result result = pull.finish(x, y);
                cancel();
                if (result != Navigation.Pull.Result.CANCEL) button.performClick();
            }
            return true;
        });
    }

    private void preview(float dx, float dy) {
        Page prior = route.previous();
        if (prior == null) return;
        prior.view.setVisibility(dx == 0 && dy == 0 ? INVISIBLE : VISIBLE);
        route.current().view.setTranslationX(dx);
        route.current().view.setTranslationY(dy);
    }

    void cancel() {
        if (held != null) {
            held.setPressed(false);
            if (held.getParent() != null) held.getParent().requestDisallowInterceptTouchEvent(false);
            held = null;
        }
        pull.cancel();
        systemBack = false;
        if (route.current() != player && player.view.getParent() == this) {
            player.show(false);
            player.view.setTranslationY(0);
        }
        preview(0, 0);
    }

    // Keep classes added in 33 and 34 out of the minimum-SDK activity.
    private static final class NativeBack {
        static Runnable register(Activity activity, Panels panels) {
            android.window.OnBackInvokedDispatcher dispatcher = activity.getOnBackInvokedDispatcher();
            android.window.OnBackInvokedCallback callback = Build.VERSION.SDK_INT >= 34
                    ? Animated.callback(panels) : panels::back;
            dispatcher.registerOnBackInvokedCallback(
                    android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT, callback);
            return () -> dispatcher.unregisterOnBackInvokedCallback(callback);
        }
    }

    private static final class Animated {
        static android.window.OnBackInvokedCallback callback(Panels panels) {
            return new android.window.OnBackAnimationCallback() {
                @Override public void onBackStarted(android.window.BackEvent event) {
                    panels.cancel();
                    // A captured scrub must still receive UP or CANCEL.
                    panels.systemBack = panels.allowed.getAsBoolean();
                }
                @Override public void onBackProgressed(android.window.BackEvent event) {
                    if (!panels.systemBack || !panels.allowed.getAsBoolean()) return;
                    float fraction = panels.route.preview(event.getProgress(),
                            event.getSwipeEdge() == android.window.BackEvent.EDGE_RIGHT, panels.motion());
                    if (panels.route.current() == panels.player)
                        panels.preview(0, fraction * panels.getHeight());
                    else panels.preview(fraction * panels.getWidth(), 0);
                }
                @Override public void onBackCancelled() { panels.cancel(); }
                @Override public void onBackInvoked() { panels.back(); }
            };
        }
    }
}
