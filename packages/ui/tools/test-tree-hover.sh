#!/usr/bin/env bash
# The tree view hover test (tests/tree-hover), built and run as its native ctest does (tools/run-ui-program.sh).
exec "$(dirname "${BASH_SOURCE[0]}")/run-ui-program.sh" nativekit_ui_tree_hover_tests "$@"
