#!/usr/bin/env bash
# The UI framework smoke test (tests/haxeon), built and run as its native ctest does (tools/run-ui-program.sh).
exec "$(dirname "${BASH_SOURCE[0]}")/run-ui-program.sh" nativekit_ui_framework_tests "$@"
