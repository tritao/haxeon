#!/usr/bin/env bash
# The settings store test (tests/settings), which writes under build/settings-test of the directory it runs in, built and run as its native ctest does (tools/run-ui-program.sh).
exec "$(dirname "${BASH_SOURCE[0]}")/run-ui-program.sh" nativekit_ui_settings_tests "$@"
