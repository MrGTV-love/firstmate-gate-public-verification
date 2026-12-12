#!/usr/bin/env bash
# tests/fm-status-cap-no-heredoc.test.sh - the status cap library sources and appends
# without a bash heredoc temp file.
#
# Stock macOS bash 3.2 writes every heredoc and here-string to a temp file in
# /var/tmp, ignoring TMPDIR, and most firstmate processes source the cap library.
# A sandbox that refuses those temp files turns any heredoc on the source or append
# path into bash's own "cannot create temp file" error.
# shellcheck disable=SC2016 # The inline scripts below are single-quoted on purpose.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-status-cap-no-heredoc)

test_sourcing_and_appending_create_no_heredoc_temp_file() {
  local dir profile err
  command -v sandbox-exec >/dev/null 2>&1 && [ -x /bin/bash ] \
    || { echo "skip: sandbox-exec or /bin/bash not found"; return 0; }
  dir=$(make_case heredoc-free); profile="$dir/no-heredoc.sb"
  printf '%s\n' '(version 1)' '(allow default)' \
    '(deny file-write-create (regex #"^/private/var/tmp/sh-thd"))' > "$profile"
  err=$(sandbox-exec -f "$profile" /bin/bash -c 'cat <<< probe' 2>&1 >/dev/null)
  case "$err" in
    *"cannot create temp file"*) ;;
    *) echo "skip: this sandbox does not refuse bash heredoc temp files"; return 0 ;;
  esac
  err=$(sandbox-exec -f "$profile" /bin/bash -c '
    . "$1/bin/fm-status-cap-lib.sh"
    fm_status_append_line "$2" "working: one line" || exit 9
  ' _ "$ROOT" "$dir/state/one.status" 2>&1) || fail "the sandboxed append failed: $err"
  [ -z "$err" ] || fail "sourcing or appending ran a heredoc: $err"
  [ "$(cat "$dir/state/one.status")" = "working: one line" ] || fail "the sandboxed append did not write its line"
  pass "the cap library sources and appends without a heredoc temp file"
}

tests=(
  test_sourcing_and_appending_create_no_heredoc_temp_file
)
fm_test_run_cases "${tests[@]}" -- "$@"
