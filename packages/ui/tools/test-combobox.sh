#!/usr/bin/env bash
# The combobox and popup overlay tests (tests/combobox), built and run as its native ctest does (tools/run-ui-program.sh).
exec "$(dirname "${BASH_SOURCE[0]}")/run-ui-program.sh" nativekit_ui_combobox_tests "$@"
