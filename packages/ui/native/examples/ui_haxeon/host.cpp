// The showcase's own part of its web host (haxeon_add_web_host in native/CMakeLists.txt): the diagnostics its page reads
// when the guest fails (bindings/nativekit-ui-showcase.hxi).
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

const char *nkui_showcase_diagnostic_message() {
    return diagnostic_message.c_str();
}

const char *nkui_showcase_diagnostic_stack() {
    return diagnostic_stack.c_str();
}

const char *nkui_showcase_diagnostic_breadcrumbs() {
    return diagnostic_breadcrumbs.c_str();
}

} // extern "C"
