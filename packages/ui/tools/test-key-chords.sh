#!/usr/bin/env bash
# The key chord test (tests/key-chords), built and run as its native ctest does (tools/run-ui-program.sh).
exec "$(dirname "${BASH_SOURCE[0]}")/run-ui-program.sh" nativekit_ui_key_chord_tests "$@"
