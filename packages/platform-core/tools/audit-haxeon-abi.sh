#!/usr/bin/env bash
set -euo pipefail

package_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
haxeon_dir=${HAXEON_DIR:-"$(cd "$package_dir/../.." && pwd)"}
nativekit_dir=${NATIVEKIT_DIR:-"$haxeon_dir/vendor/nativekit"}
platform_dir="$haxeon_dir/packages/platform-core"
gpu_dir="$haxeon_dir/packages/gpu"

# A relative --output names a path from where the script was run, not from the platform package it works in.
arguments=()
for argument in "$@"; do
    if [[ $argument == --output=* && ${argument#--output=} != /* ]]; then
        argument="--output=$PWD/${argument#--output=}"
    fi
    arguments+=("$argument")
done

# What draws, shows a window or talks to a desktop is `NativeKitWindow`, of packages/platform. The core keeps the types its
# event decoders read, for a payload a window sends is an event like any other.
selection=()
for header in accessibility clipboard gamepad graphics haptics input joystick menu mobile monitor notification sensor \
    system tray view webview window; do
    selection+=("--exclude-header=$nativekit_dir/include/nativekit_$header.h")
done
for declaration in nk_window nk_surface nk_webview nk_monitor nk_cursor nk_joystick nk_mobile_host nk_clipboard_\* \
    nk_dialog_\* nk_file_dialog_\* nk_message_\* nk_share\* nk_received_share\* nk_shell_\* nk_drop_\* nk_resource_drop_\*; do
    selection+=("--exclude-declaration=$declaration")
done
for declaration in nk_get_capabilities nk_capabilities nk_accessibility_action nk_text_position nk_input_action nk_key \
    nk_modifiers nk_gamepad_axis nk_gamepad_button nk_joystick_hat_flags nk_pointer_button nk_scroll_source \
    nk_text_edit_action nk_text_edit_history_kind nk_touch_action nk_touch_tool nk_window_state nk_window_state_flags \
    nk_message_result nk_navigation_error nk_resource_drop nk_\*_axis_event nk_\*_button_event nk_joystick_hat_event \
    nk_key_event nk_pointer_\*_event nk_text_edit_event nk_text_input_event nk_touch_event nk_surface_resize_event \
    nk_window_\*_event; do
    selection+=("--keep-declaration=$declaration")
done

cd "$platform_dir"

"$haxeon_dir/scripts/haxeon" ffi audit \
    --target=x86_64-linux-gnu \
    --target=x86_64-w64-windows-gnu \
    --target=x86_64-apple-darwin \
    --target=arm64-apple-darwin \
    --target=wasm32-unknown-wasi \
    --target=wasm32-unknown-emscripten \
    --profile=portable \
    --library=nativekit \
    --interface=NativeKit \
    --include="$nativekit_dir/include" \
    --source-label=bindings/haxe/nativekit_import.h \
    --exclude-header="$nativekit_dir/include/nativekit_net.h" \
    --exclude-header="$nativekit_dir/include/nativekit_http_server.h" \
    --exclude-header="$nativekit_dir/include/nativekit_io.h" \
    "${selection[@]}" \
    ${arguments[@]+"${arguments[@]}"} \
    "$platform_dir/bindings/nativekit_import.h"
