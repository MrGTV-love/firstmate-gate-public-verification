#!/usr/bin/env bash
# Regressions for Slice 5 runtime floors driven by bin/fm-tools.tsv:
# cmux bundle-only probe / nonzero exit / raised floor before app launch,
# zellij raised floor / nonzero exit / malformed banners,
# omp strict banner & suffix rejection / raised floor,
# bootstrap single-probe Lavish three-way fail-closed floors,
# and quota-axi multi-digit major + raised registry floors.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-tool-floors)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

make_registry_set() {  # <src> <dest> <id> <version>
  local src=$1 dest=$2 id=$3 ver=$4
  awk -F '\t' -v OFS='\t' -v id="$id" -v ver="$ver" \
    '$1=="tool" && $2==id { $4=ver } { print }' "$src" > "$dest"
}

make_registry_drop() {  # <src> <dest> <id>
  local src=$1 dest=$2 id=$3
  awk -F '\t' -v OFS='\t' -v id="$id" \
    '!($1=="tool" && $2==id) { print }' "$src" > "$dest"
}

test_cmux_bundle_only_nonzero_exit_and_raised_floor() {
  local dir bin_dir bundle_bin open_log cmux_log reg out rc
  dir="$TMP_ROOT/cmux"
  bin_dir="$dir/bin"
  mkdir -p "$bin_dir" "$dir/bundle"
  bundle_bin="$dir/bundle/cmux"
  open_log="$dir/open.log"
  cmux_log="$dir/cmux.log"

  cat > "$bin_dir/jq" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$bin_dir/open" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$open_log"
exit 0
SH
  cat > "$bundle_bin" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$cmux_log"
if [ "\${1-}" = version ]; then
  printf 'cmux %s (97) [abcdef1]\n' "\${FM_FAKE_CMUX_VER:-0.64.17}"
  exit "\${FM_FAKE_CMUX_EXIT:-0}"
fi
printf 'Socket not found\n'
exit 1
SH
  chmod +x "$bin_dir/jq" "$bin_dir/open" "$bundle_bin"

  # 1. Bundle-only resolution (no cmux on PATH) passes and invokes `version`.
  : > "$cmux_log"
  rc=0
  out=$(PATH="$bin_dir:$BASE_PATH" FM_BACKEND_CMUX_BUNDLE_BIN="$bundle_bin" \
    bash -c '. "$1/bin/backends/cmux.sh"; fm_backend_cmux_version_check' _ "$ROOT" 2>&1) || rc=$?
  expect_code 0 "$rc" "bundle-only cmux should pass version check: $out"
  [ "$(cat "$cmux_log")" = "version" ] \
    || fail "cmux version check must invoke 'version', got: $(cat "$cmux_log")"

  # 2. Nonzero exit with plausible version stdout must refuse before app startup.
  rm -f "$open_log"
  rc=0
  out=$(PATH="$bin_dir:$BASE_PATH" FM_BACKEND_CMUX_BUNDLE_BIN="$bundle_bin" \
    FM_FAKE_CMUX_VER=0.64.17 FM_FAKE_CMUX_EXIT=1 \
    bash -c '. "$1/bin/backends/cmux.sh"; fm_backend_cmux_container_ensure' _ "$ROOT" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "nonzero cmux version exit must fail container_ensure"
  assert_contains "$out" "'cmux version' failed" "nonzero cmux probe lacked error: $out"
  [ ! -e "$open_log" ] || fail "nonzero cmux probe still launched app: $(cat "$open_log")"

  # 3. Raised floor in FM_TOOLS_FILE refuses 0.64.17 before app startup.
  reg="$dir/cmux-raised.tsv"
  make_registry_set "$ROOT/bin/fm-tools.tsv" "$reg" cmux 0.65.0
  rm -f "$open_log"
  rc=0
  out=$(PATH="$bin_dir:$BASE_PATH" FM_BACKEND_CMUX_BUNDLE_BIN="$bundle_bin" \
    FM_TOOLS_FILE="$reg" FM_FAKE_CMUX_VER=0.64.17 \
    bash -c '. "$1/bin/backends/cmux.sh"; fm_backend_cmux_container_ensure' _ "$ROOT" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "raised cmux floor must fail container_ensure"
  assert_contains "$out" "0.65.0" "raised cmux refusal did not name registry floor: $out"
  [ ! -e "$open_log" ] || fail "raised cmux floor still launched app: $(cat "$open_log")"

  # 4. 4-part and prerelease version tokens are refused.
  local bad
  for bad in 0.64.17.1 0.64.17-rc.1; do
    rc=0
    out=$(PATH="$bin_dir:$BASE_PATH" FM_BACKEND_CMUX_BUNDLE_BIN="$bundle_bin" \
      FM_FAKE_CMUX_VER="$bad" \
      bash -c '. "$1/bin/backends/cmux.sh"; fm_backend_cmux_version_check' _ "$ROOT" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "cmux accepted invalid version token '$bad'"
  done
  pass "cmux supports bundle-only resolution, rejects nonzero/invalid probes, and refuses raised floors before app startup"
}

test_zellij_raised_floor_and_bad_probe() {
  local dir bin_dir attach_log reg out rc bad
  dir="$TMP_ROOT/zellij"
  bin_dir="$dir/bin"
  mkdir -p "$bin_dir"
  attach_log="$dir/attach.log"

  cat > "$bin_dir/jq" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$bin_dir/zellij" <<SH
#!/usr/bin/env bash
case "\${1-}" in
  --version)
    printf 'zellij %s\n' "\${FM_FAKE_ZELLIJ_VER:-0.44.0}"
    exit "\${FM_FAKE_ZELLIJ_EXIT:-0}"
    ;;
  list-sessions) exit 0 ;;
  attach) printf '%s\n' "\$*" >> "$attach_log"; exit 0 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$bin_dir/jq" "$bin_dir/zellij"

  # 1. Raised floor refuses 0.44.0 before starting a session.
  reg="$dir/zellij-raised.tsv"
  make_registry_set "$ROOT/bin/fm-tools.tsv" "$reg" zellij 0.45.0
  rm -f "$attach_log"
  rc=0
  out=$(PATH="$bin_dir:$BASE_PATH" FM_TOOLS_FILE="$reg" FM_FAKE_ZELLIJ_VER=0.44.0 \
    bash -c '. "$1/bin/backends/zellij.sh"; fm_backend_zellij_container_ensure' _ "$ROOT" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "raised zellij floor must fail container_ensure"
  assert_contains "$out" "0.45.0" "raised zellij refusal did not name registry floor: $out"
  [ ! -e "$attach_log" ] || fail "raised zellij floor still started session: $(cat "$attach_log")"

  # 2. Nonzero exit with plausible stdout fails closed.
  rc=0
  out=$(PATH="$bin_dir:$BASE_PATH" FM_FAKE_ZELLIJ_VER=0.44.0 FM_FAKE_ZELLIJ_EXIT=1 \
    bash -c '. "$1/bin/backends/zellij.sh"; fm_backend_zellij_version_check' _ "$ROOT" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "nonzero zellij --version must fail"

  # 3. 4-part and prerelease version tokens are refused.
  for bad in 0.44.0.1 0.44.0-rc.1; do
    rc=0
    out=$(PATH="$bin_dir:$BASE_PATH" FM_FAKE_ZELLIJ_VER="$bad" \
      bash -c '. "$1/bin/backends/zellij.sh"; fm_backend_zellij_version_check' _ "$ROOT" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "zellij accepted invalid version token '$bad'"
  done
  pass "zellij refuses raised registry floors before session startup and rejects nonzero/invalid version probes"
}

test_omp_strict_banner_and_raised_floor() {
  local dir fake_omp reg out rc banner
  dir="$TMP_ROOT/omp"
  mkdir -p "$dir"
  fake_omp="$dir/omp"
  cat > "$fake_omp" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$FM_FAKE_OMP_BANNER"
SH
  chmod +x "$fake_omp"

  # Valid banners (prefixed omp/X.Y.Z and plain X.Y.Z) pass.
  for banner in "18.1.20" "omp/18.1.20" "omp/18.2.0" "omp/100.0.0"; do
    rc=0
    out=$(FM_FAKE_OMP_BANNER="$banner" \
      bash -c '. "$1/bin/fm-control-lib.sh"; fm_control_omp_launch_check "$2"' _ "$ROOT" "$fake_omp" 2>&1) || rc=$?
    expect_code 0 "$rc" "omp launch check should accept '$banner': $out"
  done

  # Non-omp banners, prereleases, 4-part, 2-part, and v-prefixed banners fail.
  for banner in "dev build (Bun 99.0.0)" "other/99.0.0" "omp/18.1.20-rc.1" "omp/18.1.20.4" "omp/18.1" "omp/v18.1.20" "v18.1.20"; do
    rc=0
    out=$(FM_FAKE_OMP_BANNER="$banner" \
      bash -c '. "$1/bin/fm-control-lib.sh"; fm_control_omp_launch_check "$2"' _ "$ROOT" "$fake_omp" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "omp launch check accepted invalid banner '$banner'"
  done

  # Raised floor in FM_TOOLS_FILE refuses omp/18.1.20 and names the raised floor.
  reg="$dir/omp-raised.tsv"
  make_registry_set "$ROOT/bin/fm-tools.tsv" "$reg" omp 19.0.0
  rc=0
  out=$(FM_TOOLS_FILE="$reg" FM_FAKE_OMP_BANNER="omp/18.1.20" \
    bash -c '. "$1/bin/fm-control-lib.sh"; fm_control_omp_launch_check "$2"' _ "$ROOT" "$fake_omp" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "raised omp floor must refuse omp/18.1.20"
  assert_contains "$out" "minimum supported version is 19.0.0" "raised omp refusal did not name floor: $out"
  pass "omp launch check preserves strict omp/X.Y.Z banner rules and honors the registry floor"
}

test_bootstrap_lavish_single_probe_and_fail_closed_floors() {
  local dir bin_dir home count_log rc ver want reg case_name
  dir="$TMP_ROOT/lavish"
  bin_dir="$dir/bin"
  home="$dir/home"
  mkdir -p "$bin_dir" "$home/config"
  printf 'manual\n' > "$home/config/backlog-backend"
  count_log="$dir/lavish.calls"

  cat > "$bin_dir/lavish-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$count_log"
printf '%s\n' "\${FM_FAKE_LAVISH_VER:-0.1.80}"
SH
  chmod +x "$bin_dir/lavish-axi"

  # 1. lavish-reply-compatible probes lavish-axi --version ONCE for all three outcomes.
  while IFS='^' read -r ver want; do
    [ -n "$ver" ] || continue
    : > "$count_log"
    rc=0
    PATH="$bin_dir:$BASE_PATH" FM_FAKE_LAVISH_VER="$ver" \
      "$ROOT/bin/fm-bootstrap.sh" lavish-reply-compatible >/dev/null 2>&1 || rc=$?
    expect_code "$want" "$rc" "lavish-reply-compatible for $ver"
    [ "$(wc -l < "$count_log" | tr -d ' ')" -eq 1 ] \
      || fail "lavish-reply-compatible probed lavish-axi more than once for $ver: $(cat "$count_log")"
  done <<'ROWS'
0.1.80^0
0.1.79^1
0.1.76^2
0.1.80-rc.1^2
0.1.80.1^2
ROWS

  # 2. Malformed, missing, inverted, and raised floors NEVER return 1 (fail closed with 2).
  for case_name in malformed-reply malformed-board missing-board inverted raised-board; do
    reg="$dir/lavish-$case_name.tsv"
    case "$case_name" in
      malformed-reply)
        make_registry_set "$ROOT/bin/fm-tools.tsv" "$reg" lavish-axi bad ;;
      malformed-board)
        make_registry_set "$ROOT/bin/fm-tools.tsv" "$reg" lavish-axi-board bad ;;
      missing-board)
        make_registry_drop "$ROOT/bin/fm-tools.tsv" "$reg" lavish-axi-board ;;
      inverted)
        make_registry_set "$ROOT/bin/fm-tools.tsv" "$reg.tmp" lavish-axi 0.1.77
        make_registry_set "$reg.tmp" "$reg" lavish-axi-board 0.1.80 ;;
      raised-board)
        make_registry_set "$ROOT/bin/fm-tools.tsv" "$reg.tmp" lavish-axi 0.1.82
        make_registry_set "$reg.tmp" "$reg" lavish-axi-board 0.1.80 ;;
    esac
    rc=0
    FM_TOOLS_FILE="$reg" PATH="$bin_dir:$BASE_PATH" FM_FAKE_LAVISH_VER=0.1.79 \
      "$ROOT/bin/fm-bootstrap.sh" lavish-reply-compatible >/dev/null 2>&1 || rc=$?
    expect_code 2 "$rc" "$case_name must fail closed with exit 2 (never legacy 1)"
    rc=0
    FM_TOOLS_FILE="$reg" PATH="$bin_dir:$BASE_PATH" FM_FAKE_LAVISH_VER=0.1.79 \
      "$ROOT/bin/fm-bootstrap.sh" lavish-compatible >/dev/null 2>&1 || rc=$?
    expect_code 1 "$rc" "lavish-compatible must fail closed for $case_name"
  done

  # 3. detect_local_tools also probes lavish-axi --version only ONCE per run.
  for ver in 0.1.80 0.1.79 0.1.76; do
    : > "$count_log"
    PATH="$bin_dir:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" \
      FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip FM_FAKE_LAVISH_VER="$ver" \
      "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1 || true
    [ "$(wc -l < "$count_log" | tr -d ' ')" -eq 1 ] \
      || fail "detect_local_tools probed lavish-axi more than once for $ver: $(cat "$count_log")"
  done
  pass "bootstrap probes lavish-axi once and fails closed on malformed, missing, inverted, or raised floors"
}

test_quota_and_bootstrap_respect_registry_floors() {
  local dir reg rc out
  dir="$TMP_ROOT/quota"
  mkdir -p "$dir"

  # Multi-digit major must not lose leading digits to greedy matching.
  rc=0
  bash -c '. "$1/bin/fm-quota-axi-lib.sh"; fm_quota_axi_version_compatible "quota-axi 12.3.4"' _ "$ROOT" || rc=$?
  expect_code 0 "$rc" "quota-axi comparator must accept multi-digit major 12.3.4"
  rc=0
  bash -c '. "$1/bin/fm-quota-axi-lib.sh"; fm_quota_axi_version_compatible "quota-axi v0.1.51"' _ "$ROOT" || rc=$?
  expect_code 0 "$rc" "quota-axi comparator must accept v-prefixed floor"
  for bad in "quota-axi 0.1.51-rc.1" "quota-axi 0.1.51.4" "quota-axi dev"; do
    rc=0
    bash -c '. "$1/bin/fm-quota-axi-lib.sh"; fm_quota_axi_version_compatible "$2"' _ "$ROOT" "$bad" || rc=$?
    expect_code 1 "$rc" "quota-axi comparator must reject '$bad'"
  done

  # Raised quota-axi floor in FM_TOOLS_FILE moves both FM_QUOTA_AXI_MIN and the check.
  reg="$dir/quota-raised.tsv"
  make_registry_set "$ROOT/bin/fm-tools.tsv" "$reg" quota-axi 0.2.0
  out=$(FM_TOOLS_FILE="$reg" bash -c '. "$1/bin/fm-quota-axi-lib.sh"; printf "%s" "$FM_QUOTA_AXI_MIN"' _ "$ROOT")
  [ "$out" = "0.2.0" ] || fail "FM_QUOTA_AXI_MIN did not read raised registry floor, got '$out'"
  rc=0
  FM_TOOLS_FILE="$reg" bash -c '. "$1/bin/fm-quota-axi-lib.sh"; fm_quota_axi_version_compatible "quota-axi 0.1.55"' _ "$ROOT" || rc=$?
  expect_code 1 "$rc" "raised quota-axi floor must reject 0.1.55"
  pass "quota-axi comparator handles multi-digit versions, rejects invalid tokens, and honors the registry floor"
}

fm_tool_floors_cases=(
test_cmux_bundle_only_nonzero_exit_and_raised_floor
test_zellij_raised_floor_and_bad_probe
test_omp_strict_banner_and_raised_floor
test_bootstrap_lavish_single_probe_and_fail_closed_floors
test_quota_and_bootstrap_respect_registry_floors
)
fm_test_run_cases "${fm_tool_floors_cases[@]}" -- "$@"
