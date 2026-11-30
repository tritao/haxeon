#!/usr/bin/env bash
# The search picker test (tests/search-picker), built and run as its native ctest does (tools/run-ui-program.sh).
exec "$(dirname "${BASH_SOURCE[0]}")/run-ui-program.sh" nativekit_ui_search_picker_tests "$@"
