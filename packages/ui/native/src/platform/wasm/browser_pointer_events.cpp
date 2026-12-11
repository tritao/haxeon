// Touch and pen input for the UI on the web: the canvas's Pointer Events, which NativeKit's browser backend does not route,
// queued as NativeKit touch events for the window that asked for them (nkui_browser_pointer_events, NativeKitUIBrowser in
// bindings/nativekit-ui-browser.hxi).
#include <emscripten/emscripten.h>

#include "core/runtime.hpp"
#include "nativekit_input.h"

#include <cstring>
#include <utility>

extern "C" {

EMSCRIPTEN_KEEPALIVE void nkui_browser_pointer_event(
    nk_handle window, uint32_t pointer_id, nk_touch_action action, nk_touch_tool tool,
    nk_modifiers modifiers, double x, double y, float pressure, float tilt_x, float tilt_y) {
    const nk_touch_event touch{pointer_id, action, tool, modifiers, x, y, pressure, tilt_x, tilt_y, 0};
    nk::core::QueuedEvent event;
    event.kind = NK_EVENT_TOUCH;
    event.source = window;
    event.data.resize(sizeof touch);
    std::memcpy(event.data.data(), &touch, sizeof touch);
    nk::core::push_event(std::move(event));
}

EM_JS(void, install_pointer_events,
      (nk_handle window, int enabled, int begin, int move, int end, int cancel, int finger, int stylus,
       int shift, int control, int alt, int meta), {
    const canvas = Module.canvas;
    if (!canvas) return;
    if (Module.removeUiPointerEvents) Module.removeUiPointerEvents();
    if (!enabled) return;

    const listeners = new AbortController();
    const touchAction = canvas.style.touchAction;
    canvas.style.touchAction = 'none';
    Module.removeUiPointerEvents = () => {
        listeners.abort();
        canvas.style.touchAction = touchAction;
        delete Module.removeUiPointerEvents;
    };
    const options = { capture: true, passive: false, signal: listeners.signal };
    // NativeKit still owns mouse input. Suppress the compatibility mouse sequence
    // and the legacy touch stream when Pointer Events provide the same contact.
    for (const type of ['touchstart', 'touchmove', 'touchend', 'touchcancel']) {
        canvas.ownerDocument.addEventListener(type, event => {
            if (event.target !== canvas) return;
            event.preventDefault();
            event.stopImmediatePropagation();
        }, options);
    }
    for (const [type, action] of [['pointerdown', begin], ['pointermove', move],
                                 ['pointerup', end], ['pointercancel', cancel]]) {
        canvas.addEventListener(type, event => {
            if (event.pointerType !== 'touch' && event.pointerType !== 'pen') return;
            if (action === begin) {
                event.preventDefault();
                canvas.focus({ preventScroll: true });
                canvas.setPointerCapture(event.pointerId);
            }
            const rect = canvas.getBoundingClientRect();
            const modifiers = (event.shiftKey ? shift : 0) | (event.ctrlKey ? control : 0)
                | (event.altKey ? alt : 0) | (event.metaKey ? meta : 0);
            _nkui_browser_pointer_event(window, event.pointerId, action,
                event.pointerType === 'pen' ? stylus : finger, modifiers,
                event.clientX - rect.left, event.clientY - rect.top,
                event.pressure, event.tiltX, event.tiltY);
        }, options);
    }
});

void nkui_browser_pointer_events(nk_handle window, uint32_t enabled) {
    install_pointer_events(window, enabled, NK_TOUCH_BEGIN, NK_TOUCH_MOVE, NK_TOUCH_END, NK_TOUCH_CANCEL,
                           NK_TOUCH_TOOL_FINGER, NK_TOUCH_TOOL_STYLUS, NK_MOD_SHIFT, NK_MOD_CONTROL,
                           NK_MOD_ALT, NK_MOD_SUPER);
}

} // extern "C"
