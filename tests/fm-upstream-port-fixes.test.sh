#!/usr/bin/env bash
# Behavior tests for upstream port fixes:
# - fm_pending_reply_new_id fallback under set -u without openssl (#8780)
# - case-insensitive harness process matching on macOS (#8955)
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-upstream-port-fixes)

link_tools() {
  local dir=$1 tool p
  shift
  mkdir -p "$dir"
  for tool in "$@"; do
    p=$(command -v "$tool" 2>/dev/null || true)
    [ -n "$p" ] || continue
    ln -sf "$p" "$dir/$tool"
  done
}

test_pending_reply_new_id_without_openssl_uses_shasum() {
  local fakebin="$TMP_ROOT/shasum-bin" id
  link_tools "$fakebin" awk cksum cut date tr
  cat > "$fakebin/shasum" <<'SH'
#!/bin/sh
printf 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210  -\n'
SH
  chmod +x "$fakebin/shasum"
  id=$(PATH="$fakebin" "$(command -v bash)" -uc ". '$ROOT/bin/fm-pending-reply-lib.sh'; fm_pending_reply_new_id") \
    || fail "fm_pending_reply_new_id failed under set -u without openssl"
  assert_equals "fedcba9876543210" "$id" "shasum fallback should return 16 hex chars"
  pass "fm-pending-reply-lib: shasum fallback works under set -u without openssl"
}

test_pending_reply_new_id_falls_back_to_sha256sum() {
  local fakebin="$TMP_ROOT/sha256sum-bin" id
  link_tools "$fakebin" awk cksum cut date tr
  cat > "$fakebin/sha256sum" <<'SH'
#!/bin/sh
printf '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  -\n'
SH
  chmod +x "$fakebin/sha256sum"
  id=$(PATH="$fakebin" "$(command -v bash)" -uc ". '$ROOT/bin/fm-pending-reply-lib.sh'; fm_pending_reply_new_id") \
    || fail "fm_pending_reply_new_id failed under set -u with sha256sum fallback"
  assert_equals "0123456789abcdef" "$id" "sha256sum fallback should return 16 hex chars"
  pass "fm-pending-reply-lib: sha256sum fallback works when openssl and shasum are absent"
}

test_capitalized_claude_process_matches_case_insensitively() {
  local got
  got=$("$(command -v bash)" -uc ". '$ROOT/bin/fm-session-lock-lib.sh'; fm_harness_process_matches Claude Claude && printf '%s' \"\$FM_HARNESS_IS_CLAUDE\"") \
    || fail "fm_harness_process_matches did not match capitalized 'Claude'"
  assert_equals "1" "$got" "capitalized 'Claude' must set FM_HARNESS_IS_CLAUDE=1"
  pass "fm-session-lock-lib: capitalized 'Claude' matches case-insensitively"
}

test_pending_reply_new_id_without_openssl_uses_shasum
test_pending_reply_new_id_falls_back_to_sha256sum
test_capitalized_claude_process_matches_case_insensitively
