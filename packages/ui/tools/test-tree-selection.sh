#!/usr/bin/env bash
# The tree view selection test (tests/tree-selection), built and run as its native ctest does (tools/run-ui-program.sh).
exec "$(dirname "${BASH_SOURCE[0]}")/run-ui-program.sh" nativekit_ui_tree_selection_tests "$@"
