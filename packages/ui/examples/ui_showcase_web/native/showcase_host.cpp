// The showcase's own part of its web host: the diagnostics the program reports when it fails
// (../ui_showcase/bindings/nativekit-ui-showcase.hxi), kept for its page to read. The page's getters are exported here, as
// the host exports only what the program imports.
#include <emscripten/emscripten.h>

#include "nativekit.h"

#include <string>

namespace {

std::string diagnostic_message;
std::string diagnostic_stack;
std::string diagnostic_breadcrumbs;

} // namespace

extern "C" {

void nkui_showcase_diagnostic_report(int, const char *message, const char *stack,
                                     const char *breadcrumbs) {
    diagnostic_message = message ? message : "";
    if (const auto native_diagnostic = nk_last_error(); native_diagnostic && *native_diagnostic) {
        diagnostic_message += " [NativeKit: ";
        diagnostic_message += native_diagnostic;
        diagnostic_message += ']';
    }
    diagnostic_stack = stack ? stack : "";
    diagnostic_breadcrumbs = breadcrumbs ? breadcrumbs : "";
}

EMSCRIPTEN_KEEPALIVE const char *nkui_showcase_diagnostic_message() {
    return diagnostic_message.c_str();
}

EMSCRIPTEN_KEEPALIVE const char *nkui_showcase_diagnostic_stack() {
    return diagnostic_stack.c_str();
}

EMSCRIPTEN_KEEPALIVE const char *nkui_showcase_diagnostic_breadcrumbs() {
    return diagnostic_breadcrumbs.c_str();
}

} // extern "C"
