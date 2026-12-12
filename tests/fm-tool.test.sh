#!/usr/bin/env bash
# bin/fm-tool.sh path and bin/fm-tools-lib.sh: resolve a pinned tool to its
# verified per-version binary, install it from a digest-checked release
# archive, and refuse anything else. tests/fm-tool-helpers.sh owns the
# fixtures; tests/fm-tool-cli.test.sh covers the other subcommands.
# shellcheck source=tests/fm-tool-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-tool-helpers.sh"

test_bumped_registry_moves_every_reader() {
  local w out path shadow
  w=$(fm_tool_test_world bumped)
  fm_tool_publish "$w" shellcheck 9.8.7 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$w" actionlint 7.6.5 actionlint tar.gz actionlint
  out=$(fm_tool_in "$w" "$TOOL" version shellcheck) || fail "version failed: $out"
  [ "$out" = 9.8.7 ] || fail "fm-tool.sh version printed $out, not the registry's 9.8.7"
  # Lint itself installs into the empty cache: no earlier resolution warms it.
  printf '#!/usr/bin/env bash\nexit 0\n' > "$w/root.sh"
  shadow=$(fm_tool_path_shadow "$w")
  out=$(PATH="$shadow:$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" FM_TOOLS_DIR="$w/cache" \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" FM_LINT_CACHE_DIR=off FM_LINT_SLOT_DIR=off \
    CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$LINT" "$w/root.sh" 2>&1) || fail "lint with the bumped pin failed: $out"
  assert_contains "$(cat "$w/curl.log")" \
    "https://github.com/fixture/shellcheck/releases/download/v9.8.7/shellcheck-v9.8.7.$PLATFORM.tar.xz" \
    "lint did not install the bumped asset"
  path=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>/dev/null) || fail "path failed"
  case "$path" in
    "$w/cache/shellcheck/9.8.7/$PLATFORM-"*/shellcheck) ;;
    *) fail "the cache path does not carry the bumped version: $path" ;;
  esac
  assert_contains "$out" "ShellCheck 9.8.7 ($path)" "lint did not run the bumped pin"
  assert_contains "$(cat "$w/marks/calls")" "$w/root.sh" "the bumped ShellCheck never analyzed the root"
  mkdir -p "$w/wf/.github/workflows"
  printf 'on: push\n' > "$w/wf/.github/workflows/x.yml"
  out=$(PATH="$shadow:$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" FM_TOOLS_DIR="$w/cache" \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" "$LINT_WF" --root "$w/wf" 2>&1) \
    || fail "workflow lint with the bumped pin failed: $out"
  assert_contains "$out" "actionlint 7.6.5" "workflow lint did not run the bumped actionlint"
  assert_contains "$(cat "$w/marks/calls")" "$w/wf/.github/workflows/x.yml" "the bumped actionlint never ran"
  [ ! -e "$w/shadow.log" ] || fail "lint ran a linter found on PATH: $(cat "$w/shadow.log")"
  fm_tool_assert_no_staging "$w"
  pass "a registry bump moves the version, download, cache path, and the binary both linters run, never one from PATH"
}

test_digest_mismatch_publishes_and_runs_nothing() {
  local w out rc
  w=$(fm_tool_test_world digest)
  fm_tool_publish "$w" shellcheck 1.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck' \
    0000000000000000000000000000000000000000000000000000000000000000
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an archive digest mismatch installed"
  assert_contains "$out" "checksum mismatch" "the archive mismatch was not named"
  fm_tool_publish "$w" shellcheck 1.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck' '' \
    1111111111111111111111111111111111111111111111111111111111111111
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an executable digest mismatch installed"
  assert_contains "$out" "executable digest mismatch" "the executable mismatch was not named"
  [ -z "$(find "$w/cache" -type f)" ] || fail "a mismatch left files: $(find "$w/cache" -type f)"
  [ ! -s "$w/marks/runs" ] || fail "bytes that failed a digest check were executed"
  pass "an archive or executable digest mismatch publishes nothing, leaves no staging, and runs nothing"
}

test_invalid_cache_file_is_refused_untouched() {
  local w path out rc kind before
  w=$(fm_tool_test_world invalid)
  fm_tool_publish "$w" shellcheck 2.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  path=$(fm_tool_in "$w" fm_tool_cache_path shellcheck)
  for kind in substituted not-executable unreadable shared-directory symlink; do
    rm -rf "$(dirname "$path")"
    mkdir -p "$(dirname "$path")"
    case "$kind" in
      substituted)
        # Same version answer, different bytes: a probe would accept it.
        fm_tool_fake_binary "$path" 2.0.0 shellcheck "$w/marks"
        printf '# substituted\n' >> "$path"
        ;;
      not-executable)
        fm_tool_in "$w" "$TOOL" path shellcheck >/dev/null 2>&1 || fail "setup install failed"
        chmod 0644 "$path"
        ;;
      unreadable)
        # Executable but unreadable: the hash fails, and a failed hash must
        # never pass for a match.
        fm_tool_in "$w" "$TOOL" path shellcheck >/dev/null 2>&1 || fail "setup install failed"
        chmod 0111 "$path"
        ;;
      shared-directory)
        # A verified file in a directory another account could write to.
        fm_tool_in "$w" "$TOOL" path shellcheck >/dev/null 2>&1 || fail "setup install failed"
        chmod 0777 "$(dirname "$path")"
        ;;
      symlink)
        fm_tool_fake_binary "$w/elsewhere" 2.0.0 shellcheck "$w/marks"
        ln -s "$w/elsewhere" "$path"
        ;;
    esac
    : > "$w/marks/runs"
    before=$(ls -l "$path")
    rc=0
    out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "a $kind cache file was accepted"
    assert_contains "$out" "rm -f '$path'" "the $kind refusal did not name the rm line"
    [ "$(ls -l "$path")" = "$before" ] || fail "the $kind cache file was changed"
    [ ! -s "$w/marks/runs" ] || fail "the $kind cache file was executed"
  done
  chmod 0755 "$path" 2>/dev/null || true
  pass "a substituted, non-executable, unreadable, other-writable, or symlinked cache file is refused untouched and never run"
}

test_malformed_registry_and_relative_cache_refuse() {
  local w out rc digest
  w=$(fm_tool_test_world malformed)
  for digest in - '' 0123 "$(printf '%064d' 0 | tr 0 G)"; do
    for field in 8 9; do
      # Plant the value, an empty field included, directly in the asset row.
      fm_tool_publish "$w" shellcheck 2.1.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
      awk -F '\t' -v OFS='\t' -v f="$field" -v d="$digest" '$1 == "asset" { $f = d } { print }' \
        "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
      rc=0
      out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "a digest of '$digest' in asset field $field was accepted"
      assert_contains "$out" "needs two 64-hex sha256 digests" "a malformed digest in field $field was not named"
    done
  done
  [ -z "$(find "$w/cache" -type f)" ] || fail "a malformed registry row published a file"
  [ ! -s "$w/curl.log" ] || fail "a malformed registry row reached a download"
  fm_tool_publish "$w" shellcheck 2.1.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  rc=0
  out=$(cd "$w" && PATH="$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" FM_TOOLS_DIR=cache \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" "$TOOL" path shellcheck 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a relative FM_TOOLS_DIR was accepted: $out"
  assert_contains "$out" "is not absolute" "the relative cache refusal did not explain itself"
  pass "a placeholder or malformed registry digest, or a relative cache root, refuses before any download"
}

test_cold_install_refuses_a_shared_directory() {
  local w path dir out rc
  w=$(fm_tool_test_world cold-shared)
  fm_tool_publish "$w" shellcheck 2.2.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  path=$(fm_tool_in "$w" fm_tool_cache_path shellcheck)
  dir=$(dirname "$path")
  # The install directory exists already, writable by another account.
  mkdir -p "$dir"
  chmod 0777 "$dir"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a cold install into an other-writable directory succeeded: $out"
  assert_contains "$out" "writable by others; nothing installed" "the shared install directory refusal did not explain itself"
  [ ! -s "$w/curl.log" ] || fail "a cold install into an other-writable directory downloaded first"
  [ ! -e "$path" ] || fail "a cold install into an other-writable directory published a file"
  # A directory above the cache root that another account could rewrite.
  rm -rf "$w/cache"
  mkdir -p "$w/open/cache"
  chmod 0777 "$w/open"
  rc=0
  out=$(FM_TOOLS_DIR="$w/open/cache" fm_tool_in_root "$w" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a cache under an other-writable directory was accepted: $out"
  [ ! -s "$w/curl.log" ] || fail "a cache under an other-writable directory downloaded first"
  # The same directory made sticky, as /tmp is, is safe to hold the root.
  chmod 1777 "$w/open"
  out=$(FM_TOOLS_DIR="$w/open/cache" fm_tool_in_root "$w" 2>&1) || fail "a cache under a sticky directory was refused: $out"
  # A root reached through a symbolic link that sits in that writable
  # directory resolves to the link's private target, so re-pointing the link
  # later cannot change the path lint was given.
  chmod 0777 "$w/open"
  mkdir -p "$w/private/cache"
  ln -s "$w/private/cache" "$w/open/link"
  out=$(FM_TOOLS_DIR="$w/open/link" fm_tool_in_root "$w" 2>/dev/null) || fail "a root linked to a private tree was refused"
  case "$out" in "$w/private/cache/"*) ;; *) fail "a linked root returned a path through the link: $out" ;; esac
  chmod 0755 "$w/open"
  # A symbolic link below the root is refused.
  rm -rf "$w/private/cache/shellcheck"
  mkdir -p "$w/elsewhere"
  ln -s "$w/elsewhere" "$w/private/cache/shellcheck"
  rc=0
  out=$(FM_TOOLS_DIR="$w/private/cache" fm_tool_in_root "$w" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an install through a symbolic link below the root succeeded: $out"
  [ -z "$(ls -A "$w/elsewhere")" ] || fail "an install created directories through a symbolic link below the root"
  # The directory opened while the download runs: the published file must not
  # be handed back.
  rm -rf "$w/cache" "$w/curl.log"
  mkdir -p "$dir"
  rc=0
  out=$(FM_STUB_CURL_OPEN_DIR="$dir" fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a file published into a directory opened mid-install was returned: $out"
  assert_contains "$out" "rm -f '$path'" "the opened-directory refusal did not name the rm line"
  chmod 0755 "$dir"
  # The staging directory's parent opened while the download runs: the staged
  # file is never run, not even to probe its version.
  rm -rf "$w/cache" "$w/curl.log" "$w/marks"
  mkdir -p "$(dirname "$dir")" "$w/marks"
  rc=0
  out=$(FM_STUB_CURL_OPEN_DIR="$(dirname "$dir")" fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  chmod 0755 "$(dirname "$dir")"
  [ "$rc" -ne 0 ] || fail "an install whose staging parent opened mid-download succeeded: $out"
  assert_contains "$out" "writable by others; nothing installed" "the opened-staging refusal did not explain itself"
  [ -z "$(ls -A "$w/marks")" ] || fail "a staged file under an opened directory was run"
  [ ! -e "$path" ] || fail "a staged file under an opened directory was published"
  pass "a cold install refuses an other-writable install directory or cache ancestor, or a link below the root, before downloading; accepts a sticky ancestor; resolves a linked root to its target; never runs a staged file whose directory opened mid-download, and never returns a file whose directory opened mid-install"
}

# fm_tool_in_root <world>: resolve shellcheck in <world> with FM_TOOLS_DIR from
# the caller's environment.
fm_tool_in_root() {
  PATH="$1/fakebin:$PATH" FM_TOOLS_FILE="$1/fm-tools.tsv" \
    FM_STUB_STORE="$1/store" FM_STUB_CURL_LOG="$1/curl.log" "$TOOL" path shellcheck
}

# A cold resolution whose cache root is a symbolic link re-pointed between
# the resolver's lookup and the installer's: the path handed back must be the
# file the install verified. The uname stub re-points the link on its Nth
# "uname -s", the platform lookup the resolver and installer each make.
test_cold_install_root_repointed_mid_resolution() {
  local w flipbin out rc want
  w=$(fm_tool_test_world repoint)
  fm_tool_publish "$w" shellcheck 4.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  mkdir -p "$w/a/cache" "$w/b/cache"
  ln -s "$w/a/cache" "$w/link"
  flipbin="$w/flipbin"
  mkdir -p "$flipbin"
  cat > "$flipbin/uname" <<'SH'
#!/usr/bin/env bash
if [ "$1" = -s ]; then
  printf x >> "$FM_STUB_FLIP_COUNT"
  if [ "$(wc -c < "$FM_STUB_FLIP_COUNT" | tr -d ' ')" = "$FM_STUB_FLIP_AT" ]; then
    rm -f "$FM_STUB_FLIP_LINK" && ln -s "$FM_STUB_FLIP_TO" "$FM_STUB_FLIP_LINK"
  fi
fi
exec /usr/bin/uname "$@"
SH
  chmod +x "$flipbin/uname"
  rc=0
  out=$(PATH="$flipbin:$PATH" FM_TOOLS_DIR="$w/link" FM_STUB_FLIP_COUNT="$w/flips" FM_STUB_FLIP_AT=2 \
    FM_STUB_FLIP_LINK="$w/link" FM_STUB_FLIP_TO="$w/b/cache" fm_tool_in_root "$w" 2>"$w/err") || rc=$?
  [ "$rc" -eq 0 ] || fail "a cold install whose root was re-pointed mid-resolution failed: $(cat "$w/err")"
  [ "$(wc -c < "$w/flips" | tr -d ' ')" -ge 2 ] || fail "the root was never re-pointed during the resolution"
  [ "$(readlink "$w/link")" = "$w/b/cache" ] || fail "the stub did not re-point the root"
  case "$out" in
    "$(cd -P "$w/a/cache" && pwd -P)/"*) ;;
    *) fail "the resolution returned a path outside the root it started with: $out" ;;
  esac
  [ -f "$out" ] && [ ! -L "$out" ] || fail "the returned path is not the installed file: $out"
  want=$(awk -F '\t' '$1 == "asset" && $3 == "'"$PLATFORM"'" { print $9 }' "$w/fm-tools.tsv")
  [ "$(fm_tool_sha256 "$out")" = "$want" ] || fail "the returned file does not carry the registry's digest: $out"
  [ -z "$(find "$w/b/cache" -type f)" ] || fail "the install wrote into the re-pointed root"
  pass "a cold resolution computes its cache root once, so a root link re-pointed mid-resolution cannot make it return a path it never verified"
}

# macOS access control lists grant write independently of the mode bits.
test_acl_write_grant_is_refused() {
  local w path rc out node
  if [ "$(uname -s)" != Darwin ]; then
    pass "SKIP (macOS only): an access control list write grant is refused"
    return 0
  fi
  w=$(fm_tool_test_world acl)
  fm_tool_publish "$w" shellcheck 4.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  path=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>/dev/null) || fail "the clean cold install failed"
  # A write grant on the executable, its directory, or the root is refused,
  # though every mode bit still reads private.
  for node in "$path" "$(dirname "$path")" "$w/cache"; do
    chmod +a "everyone allow write,append,add_file,delete_child" "$node"
    rc=0
    out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
    chmod -N "$node"
    [ "$rc" -ne 0 ] || fail "a write grant on $node was accepted: $out"
    assert_contains "$out" "not owned by you or is writable by others" "the write-grant refusal on $node did not explain itself"
  done
  # A read-only grant and a deny entry change nothing.
  chmod +a "everyone allow read,readattr,execute" "$path"
  chmod +a "user:nobody deny write" "$(dirname "$path")"
  out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || fail "a read-only grant or a deny entry was refused: $out"
  chmod -N "$path" "$(dirname "$path")"
  # A cold install under a root carrying a write grant refuses before downloading.
  rm -rf "$w/cache" "$w/curl.log"
  mkdir -p "$w/cache"
  chmod +a "everyone allow add_subdirectory" "$w/cache"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  chmod -N "$w/cache"
  [ "$rc" -ne 0 ] || fail "a cold install under a root with a write grant succeeded: $out"
  [ ! -s "$w/curl.log" ] || fail "a cold install under a root with a write grant downloaded first"
  [ -z "$(ls -A "$w/cache")" ] || fail "a cold install under a root with a write grant created directories"
  pass "on macOS a write grant in an access control list on the executable, its directory, or the root is refused, cold or cached, while read-only grants and deny entries are not"
}

# A caller whose umask leaves new files group-writable still gets a cold
# install: staging is private whatever the umask.
test_cold_install_under_a_group_writable_umask() {
  local w out
  w=$(fm_tool_test_world umask)
  fm_tool_publish "$w" shellcheck 4.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  out=$(umask 002 && fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) \
    || fail "a cold install under umask 002 failed: $out"
  out=$(umask 002 && fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) \
    || fail "a cached resolution under umask 002 failed: $out"
  fm_tool_assert_no_staging "$w"
  pass "a cold install and a later resolution both succeed under a group-writable umask"
}

test_concurrent_cold_resolutions_converge() {
  local w a b pa pb
  w=$(fm_tool_test_world concurrent)
  fm_tool_publish "$w" actionlint 3.0.0 actionlint tar.gz actionlint
  FM_STUB_CURL_DELAY=1 fm_tool_in "$w" "$TOOL" path actionlint > "$w/a.out" 2>"$w/a.err" &
  a=$!
  FM_STUB_CURL_DELAY=1 fm_tool_in "$w" "$TOOL" path actionlint > "$w/b.out" 2>"$w/b.err" &
  b=$!
  wait "$a" || fail "the first cold resolution failed: $(cat "$w/a.err")"
  wait "$b" || fail "the second cold resolution failed: $(cat "$w/b.err")"
  pa=$(cat "$w/a.out")
  pb=$(cat "$w/b.out")
  [ -n "$pa" ] && [ "$pa" = "$pb" ] || fail "concurrent resolutions returned different paths: $pa / $pb"
  [ "$(find "$w/cache" -type f | wc -l | tr -d ' ')" = 1 ] || fail "concurrent installs published more than one file"
  fm_tool_assert_no_staging "$w"
  pass "two concurrent cold resolutions both succeed on one published file with no staging left"
}

KILLED_WORLD=
fm_tool_killed_staging_exists() {
  [ -n "$(find "$KILLED_WORLD/cache" -name '.stage.*')" ]
}
fm_tool_killed_staging_gone() {
  ! fm_tool_killed_staging_exists
}
fm_tool_killed_requester_is_zombie() {
  case "$(ps -o stat= -p "$1" 2>/dev/null)" in Z*) return 0 ;; esac
  return 1
}
fm_tool_killed_requester_settled() {
  fm_tool_killed_staging_gone && [ -z "$(find "$KILLED_WORLD/cache" -name '.registry.*')" ]
}

test_killed_install_never_blocks_the_next() {
  local w pid path requester
  w=$(fm_tool_test_world killed)
  KILLED_WORLD=$w
  fm_tool_publish "$w" shellcheck 4.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  # Its own process group, so the termination reaches the install and its
  # download together, as a cancelled job's does. (SIGINT would not do: a
  # non-interactive shell starts background jobs with SIGINT ignored.)
  PATH="$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" FM_TOOLS_DIR="$w/cache" \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" FM_STUB_CURL_DELAY=30 \
    perl -e 'setpgrp(0, 0); exec @ARGV or die "exec: $!"' "$TOOL" path shellcheck > /dev/null 2>&1 &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- fm_tool_killed_staging_exists \
    || fail "the install never created its staging"
  kill -TERM -- "-$pid" 2>/dev/null || fail "could not terminate the install"
  wait "$pid" 2>/dev/null
  # Both the install subshell (.stage.*) and its parent resolver subshell
  # (.registry.*) clean up as they exit, which can trail the outer process.
  fm_test_wait_until --progress-file "$w/curl.log" -- fm_tool_killed_requester_settled \
    || fail "a terminated install left its staging or registry snapshot"
  [ -z "$(find "$w/cache" -type f)" ] || fail "a terminated install published a file: $(find "$w/cache" -type f)"
  # A supervisor may signal only the requester's PID. Its install subshell
  # outlives it, so the install must notice and abandon, and the resolver must
  # still remove its registry snapshot.
  rm -f "$w/gate"
  PATH="$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" FM_TOOLS_DIR="$w/cache" \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" FM_STUB_CURL_GATE="$w/gate" \
    "$TOOL" path shellcheck > /dev/null 2> "$w/second.err" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- fm_tool_killed_staging_exists \
    || { : > "$w/gate"; fail "the second install never created its staging: $(cat "$w/second.err")"; }
  kill -TERM "$pid" 2>/dev/null || fail "could not terminate the requester"
  wait "$pid" 2>/dev/null
  : > "$w/gate"
  fm_test_wait_until --progress-file "$w/curl.log" -- fm_tool_killed_requester_settled \
    || fail "an install outliving its terminated requester left staging or a registry snapshot"
  [ -z "$(find "$w/cache" -type f)" ] || fail "an install published after its requester was terminated"
  # The requester may also be terminated and left unreaped by a parent that
  # has not waited yet; kill -0 still succeeds for that zombie.
  rm -f "$w/requester.pid" "$w/release" "$w/gate"
  PATH="$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" FM_TOOLS_DIR="$w/cache" \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" FM_STUB_CURL_GATE="$w/gate" W="$w" \
    perl -e 'my $pid = fork; defined $pid or die "fork: $!";
      if (!$pid) { open STDOUT, ">", "/dev/null"; open STDERR, ">", "/dev/null"; exec @ARGV or die }
      open my $f, ">", "$ENV{W}/requester.pid.tmp" or die; print $f "$pid\n"; close $f;
      rename "$ENV{W}/requester.pid.tmp", "$ENV{W}/requester.pid";
      select(undef, undef, undef, 0.1) until -e "$ENV{W}/release";
      waitpid $pid, 0' "$TOOL" path shellcheck &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- test -s "$w/requester.pid" \
    || fail "the unreaped requester never started"
  requester=$(cat "$w/requester.pid")
  fm_test_wait_until --while-alive "$requester" -- fm_tool_killed_staging_exists \
    || { : > "$w/gate" "$w/release"; fail "the third install never created its staging"; }
  kill -TERM "$requester" 2>/dev/null || fail "could not terminate the unreaped requester"
  fm_test_wait_until --while-alive "$pid" -- fm_tool_killed_requester_is_zombie "$requester" \
    || { : > "$w/gate" "$w/release"; fail "the terminated requester never became an unreaped zombie"; }
  # Only now, with the requester an unreaped zombie, let the download finish.
  : > "$w/gate"
  fm_test_wait_until --progress-file "$w/curl.log" -- fm_tool_killed_requester_settled \
    || { : > "$w/release"; fail "an install outliving its unreaped requester left staging or a registry snapshot"; }
  [ -z "$(find "$w/cache" -type f)" ] || fail "an install published for an unreaped, terminated requester"
  : > "$w/release"
  wait "$pid" 2>/dev/null
  # A SIGKILLed installer cannot clean up; its staging must never matter.
  mkdir -p "$w/cache/shellcheck/4.0.0/.stage.KILLED"
  printf 'partial' > "$w/cache/shellcheck/4.0.0/.stage.KILLED/partial"
  path=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>/dev/null) || fail "a resolution after a killed install failed"
  [ -x "$path" ] || fail "the resolution after a killed install published nothing"
  [ -d "$w/cache/shellcheck/4.0.0/.stage.KILLED" ] || fail "resolution removed another installer's staging"
  pass "a terminated install, or one whose requester alone is terminated, reaped or not, publishes nothing and leaves no staging or snapshot; a SIGKILLed one's staging never blocks the next"
}

# Every file under a shared TMPDIR replaced while the download is held: the
# resolution reads nothing from there, so it still installs and returns the
# registry's bytes.
SHARED_TMP_WORLD=
fm_tool_shared_tmp_staging_exists() {
  [ -n "$(find "$SHARED_TMP_WORLD/cache" -name '.stage.*')" ]
}
test_shared_tmpdir_cannot_replace_the_registry() {
  local w pid rc f want out
  w=$(fm_tool_test_world shared-tmp)
  SHARED_TMP_WORLD=$w
  fm_tool_publish "$w" shellcheck 4.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  mkdir -p "$w/shared"
  chmod 0777 "$w/shared"
  awk -F '\t' 'BEGIN { OFS = FS } $1 == "asset" { $9 = "0000000000000000000000000000000000000000000000000000000000000000" } { print }' \
    "$w/fm-tools.tsv" > "$w/forged.tsv"
  rm -f "$w/gate"
  TMPDIR="$w/shared" FM_STUB_CURL_GATE="$w/gate" fm_tool_in "$w" "$TOOL" path shellcheck > "$w/out" 2> "$w/err" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- fm_tool_shared_tmp_staging_exists \
    || { : > "$w/gate"; fail "the install never created its staging: $(cat "$w/err")"; }
  for f in "$w/shared"/* "$w/shared"/.[!.]*; do
    [ -f "$f" ] || continue
    rm -f "$f" && cp "$w/forged.tsv" "$f"
  done
  : > "$w/gate"
  rc=0
  wait "$pid" || rc=$?
  chmod 0755 "$w/shared"
  [ "$rc" -eq 0 ] || fail "a resolution whose shared TMPDIR was rewritten failed: $(cat "$w/err")"
  out=$(cat "$w/out")
  want=$(awk -F '\t' '$1 == "asset" { print $9 }' "$w/fm-tools.tsv")
  [ "$(fm_tool_sha256 "$out")" = "$want" ] || fail "the resolution returned bytes other than the registry's: $out"
  [ -z "$(find "$w/cache" -name '.registry.*')" ] || fail "the resolution left its registry snapshot"
  pass "a resolution keeps its registry snapshot in the private cache root, so rewriting a shared TMPDIR mid-install changes nothing"
}

test_cancel_after_final_check_publishes_verified() {
  local w pid path want downloads rc
  w=$(fm_tool_test_world late-cancel)
  fm_tool_publish "$w" shellcheck 4.1.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  path=$(fm_tool_in "$w" fm_tool_cache_path shellcheck)
  want=$(fm_tool_in "$w" fm_tool_asset shellcheck "$PLATFORM" | awk -F '\t' '{ print $6 }')
  # A ps that answers the requester check truthfully, then holds the install
  # just past that final check until the test releases it.
  cat > "$w/fakebin/ps" <<SH
#!/usr/bin/env bash
out=\$(/bin/ps "\$@")
rc=\$?
: > "$w/checked"
while [ ! -e "$w/publish-gate" ]; do /bin/sleep 0.05; done
printf '%s\n' "\$out"
exit "\$rc"
SH
  chmod +x "$w/fakebin/ps"
  # The CLI itself is the background job, so its PID is the requester's ($$).
  PATH="$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" FM_TOOLS_DIR="$w/cache" \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" "$TOOL" path shellcheck > /dev/null 2>&1 &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- test -e "$w/checked" \
    || { : > "$w/publish-gate"; fail "the install never reached its final requester check"; }
  kill -TERM "$pid" 2>/dev/null || fail "could not terminate the requester"
  rc=0
  wait "$pid" 2>/dev/null || rc=$?
  [ "$rc" -eq 143 ] || { : > "$w/publish-gate"; fail "the requester did not end by SIGTERM (exit $rc)"; }
  : > "$w/publish-gate"
  fm_test_wait_until --progress-file "$w/curl.log" -- test -e "$path" \
    || fail "an install cancelled after its final check never published"
  fm_test_wait_until --progress-file "$w/curl.log" -- fm_tool_killed_staging_gone_in "$w" \
    || fail "an install cancelled after its final check left its staging"
  [ "$(fm_tool_sha256 "$path")" = "$want" ] || fail "a file published after a late cancel does not carry the registry digest"
  downloads=$(grep -c . "$w/curl.log")
  rm -f "$w/fakebin/ps"
  [ "$(fm_tool_in "$w" "$TOOL" path shellcheck 2>/dev/null)" = "$path" ] || fail "the next resolution did not reuse the late-published file"
  [ "$(grep -c . "$w/curl.log")" = "$downloads" ] || fail "the next resolution downloaded again"
  pass "a requester cancelled after the final check may see the verified file published, and the next resolution reuses it without a download"
}

fm_tool_killed_staging_gone_in() {
  [ -z "$(find "$1/cache" -name '.stage.*')" ]
}

test_download_retries_then_refuses_offline() {
  local w out rc
  w=$(fm_tool_test_world offline)
  fm_tool_publish "$w" shellcheck 5.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  FM_STUB_CURL_FAIL_UNTIL=2 fm_tool_in "$w" "$TOOL" path shellcheck >/dev/null 2>&1 \
    || fail "two transient download failures were not retried"
  [ "$(grep -c . "$w/curl.log")" = 3 ] || fail "expected 3 download attempts, saw $(grep -c . "$w/curl.log")"
  rm -rf "$w/cache"/* "$w/curl.log"
  rc=0
  out=$(FM_STUB_CURL_OFFLINE=1 fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an offline install with no cache succeeded"
  assert_contains "$out" "could not download shellcheck 5.0.0 after 6 attempts" "the refusal did not name the tool, version and attempts"
  assert_contains "$out" "bin/fm-tool.sh path shellcheck" "the refusal did not name the install command"
  fm_tool_assert_no_staging "$w"
  rm -f "$w/curl.log"
  rc=0
  out=$(FM_STUB_CURL_STALL=1 fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a stalled download succeeded"
  assert_contains "$out" "could not download shellcheck 5.0.0 after 6 attempts" "a stalled download did not end in the refusal"
  awk '!($1 + 0 > 0) { bad = 1 } END { exit bad || NR != 6 }' "$w/curl.log.deadlines" \
    || fail "not every download attempt carried a deadline: $(cat "$w/curl.log.deadlines")"
  fm_tool_assert_no_staging "$w"
  pass "a transient download failure is retried; offline or stalled with no cache, every attempt is bounded and it refuses with the install line"
}

test_path_never_shadows_the_pin() {
  local w fake out
  w=$(fm_tool_test_world shadow)
  fm_tool_publish "$w" shellcheck 6.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fake="$w/shadow"
  mkdir -p "$fake"
  printf '#!/usr/bin/env bash\ntouch %q\nprintf "version: 6.0.0\\n"\n' "$w/shadow-ran" > "$fake/shellcheck"
  chmod +x "$fake/shellcheck"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$w/root.sh"
  out=$(PATH="$fake:$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" FM_TOOLS_DIR="$w/cache" \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" FM_LINT_CACHE_DIR=off FM_LINT_SLOT_DIR=off \
    CI='' GITHUB_ACTIONS='' FM_LINT_JOBS=1 "$LINT" "$w/root.sh" 2>&1) || fail "lint failed: $out"
  [ ! -e "$w/shadow-ran" ] || fail "lint ran the ShellCheck first on PATH"
  assert_contains "$(cat "$w/marks/calls")" "$w/root.sh" "lint did not run the pinned ShellCheck"
  pass "a ShellCheck earlier on PATH, even one reporting the pinned version, never runs"
}

test_same_version_different_bytes_never_share() {
  local w1 w2 p1 p2
  w1=$(fm_tool_test_world bytes-one)
  w2=$(fm_tool_test_world bytes-two)
  fm_tool_publish "$w1" shellcheck 7.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$w2" shellcheck 7.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  printf '# a different build of the same version\n' >> "$w2/build-shellcheck-7.0.0/shellcheck-v7.0.0/shellcheck"
  (cd "$w2/build-shellcheck-7.0.0" && tar -cJf "$w2/store/shellcheck-v7.0.0.$PLATFORM.tar.xz" shellcheck-v7.0.0/shellcheck) \
    || fail "could not rebuild the second archive"
  awk -F '\t' -v OFS='\t' -v a="$(fm_tool_sha256 "$w2/store/shellcheck-v7.0.0.$PLATFORM.tar.xz")" \
    -v b="$(fm_tool_sha256 "$w2/build-shellcheck-7.0.0/shellcheck-v7.0.0/shellcheck")" \
    '$1 == "asset" { $8 = a; $9 = b } { print }' "$w2/fm-tools.tsv" > "$w2/t" && mv "$w2/t" "$w2/fm-tools.tsv"
  p1=$(fm_tool_in "$w1" "$TOOL" path shellcheck 2>/dev/null) || fail "the first registry did not resolve"
  p2=$(PATH="$w2/fakebin:$PATH" FM_TOOLS_FILE="$w2/fm-tools.tsv" FM_TOOLS_DIR="$w1/cache" \
    FM_STUB_STORE="$w2/store" FM_STUB_CURL_LOG="$w2/curl.log" "$TOOL" path shellcheck 2>/dev/null) \
    || fail "the second registry did not resolve in the shared cache"
  [ "$p1" != "$p2" ] || fail "two builds of one version shared a cache path: $p1"
  [ -s "$w2/curl.log" ] || fail "the second registry reused the first registry's binary instead of installing its own"
  pass "two registries that give one version different bytes resolve to different cache files"
}

test_registry_rewrite_mid_install_stays_consistent() {
  local w other path dir_digest
  w=$(fm_tool_test_world rewrite)
  other=$(fm_tool_test_world rewrite-other)
  fm_tool_publish "$w" shellcheck 7.5.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$other" shellcheck 7.5.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  printf '# another build of the same version\n' >> "$other/build-shellcheck-7.5.0/shellcheck-v7.5.0/shellcheck"
  awk -F '\t' -v OFS='\t' -v b="$(fm_tool_sha256 "$other/build-shellcheck-7.5.0/shellcheck-v7.5.0/shellcheck")" \
    '$1 == "asset" { $9 = b } { print }' "$other/fm-tools.tsv" > "$other/rewritten.tsv"
  path=$(FM_STUB_REWRITE_FROM="$other/rewritten.tsv" FM_STUB_REWRITE_TO="$w/fm-tools.tsv" \
    fm_tool_in "$w" "$TOOL" path shellcheck 2>/dev/null) || fail "a resolution during a registry rewrite failed"
  dir_digest=$(basename "$(dirname "$path")")
  dir_digest=${dir_digest##*-}
  [ "$(fm_tool_sha256 "$path")" = "$dir_digest" ] \
    || fail "a registry rewrite mid-install published bytes under another digest's path: $path"
  [ "$(find "$w/cache" -type f | wc -l | tr -d ' ')" = 1 ] || fail "a rewrite mid-install published more than one file"
  pass "a registry rewritten mid-install cannot pair one row's bytes with another row's path"
}

test_formats_members_and_probes() {
  local w out rc
  w=$(fm_tool_test_world formats)
  # Record what each extraction wrote while its staging still exists.
  cat > "$w/fakebin/tar" <<SH
#!/usr/bin/env bash
dir=
prev=
for arg in "\$@"; do
  [ "\$prev" != -C ] || dir=\$arg
  prev=\$arg
done
/usr/bin/tar "\$@"
rc=\$?
[ -z "\$dir" ] || (cd "\$dir" && find . -type f) >> "$w/marks/extracted"
exit \$rc
SH
  chmod +x "$w/fakebin/tar"
  fm_tool_publish "$w" shellcheck 8.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$w" actionlint 8.1.0 actionlint tar.gz actionlint
  fm_tool_in "$w" "$TOOL" path shellcheck >/dev/null 2>&1 || fail "a nested tar.xz member with a second-line probe failed"
  fm_tool_in "$w" "$TOOL" path actionlint >/dev/null 2>&1 || fail "a root tar.gz member with a first-line probe failed"
  [ "$(LC_ALL=C sort "$w/marks/extracted")" = "$(printf '%s\n' ./actionlint ./shellcheck-v8.0.0/shellcheck)" ] \
    || fail "extraction wrote more than the registered member: $(cat "$w/marks/extracted")"
  fm_tool_assert_no_staging "$w"
  # A digest-valid archive without the registered member.
  fm_tool_publish "$w" shellcheck 8.2.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  awk -F '\t' -v OFS='\t' '$1 == "asset" && $2 == "shellcheck" { $6 = "missing/shellcheck" } { print }' \
    "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an archive without the registered member installed"
  assert_contains "$out" "has no regular file missing/shellcheck" "the missing member was not named"
  # The staged binary reports a newer version than the registry pins.
  fm_tool_publish "$w" shellcheck 8.3.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  awk -F '\t' -v OFS='\t' '$1 == "tool" && $2 == "shellcheck" { $4 = "8.2.9" } { print }' \
    "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
  cp "$w/store/shellcheck-v8.3.0.$PLATFORM.tar.xz" "$w/store/shellcheck-v8.2.9.$PLATFORM.tar.xz"
  awk -F '\t' -v OFS='\t' '$1 == "asset" && $2 == "shellcheck" { $6 = "shellcheck-v8.3.0/shellcheck" } { print }' \
    "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path shellcheck 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a staged binary reporting a newer version installed"
  assert_contains "$out" "reports version 8.3.0, pinned 8.2.9" "the version mismatch was not named"
  # A probe that exits nonzero.
  fm_tool_publish "$w" actionlint 8.4.0 actionlint tar.gz actionlint '' '' --fail-probe -
  printf '#!/usr/bin/env bash\nexit 3\n' > "$w/build-actionlint-8.4.0/actionlint"
  (cd "$w/build-actionlint-8.4.0" && tar -czf "$w/store/actionlint-v8.4.0.$PLATFORM.tar.gz" actionlint) || fail "rebuild failed"
  awk -F '\t' -v OFS='\t' -v a="$(fm_tool_sha256 "$w/store/actionlint-v8.4.0.$PLATFORM.tar.gz")" \
    -v b="$(fm_tool_sha256 "$w/build-actionlint-8.4.0/actionlint")" \
    '$1 == "asset" && $2 == "actionlint" { $8 = a; $9 = b } { print }' "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path actionlint 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a binary whose probe exits nonzero installed"
  assert_contains "$out" "version probe exited 3" "the failing probe was not named"
  [ -z "$(find "$w/cache" -path '*8.[234]*' -type f)" ] || fail "a refused install published a file"
  fm_tool_assert_no_staging "$w"
  pass "tar.xz and tar.gz members install alone; a missing member, newer version, or failing probe publishes nothing"
}

test_cache_location_precedence() {
  local w path
  w=$(fm_tool_test_world location)
  fm_tool_publish "$w" shellcheck 11.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  # A GitHub Actions job's private RUNNER_TEMP holds the cache even when a test
  # clears GITHUB_ACTIONS to exercise local lint modes.
  path=$(env -u FM_TOOLS_DIR PATH="$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" \
    RUNNER_TEMP="$w/runner" GITHUB_ACTIONS='' XDG_CACHE_HOME="$w/xdg" \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" "$TOOL" path shellcheck 2>/dev/null) \
    || fail "resolution under RUNNER_TEMP failed"
  case "$path" in "$w/runner/fm-tools/"*) ;; *) fail "RUNNER_TEMP did not hold the cache: $path" ;; esac
  # An explicit FM_TOOLS_DIR is the operator's choice and wins over both.
  path=$(PATH="$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" FM_TOOLS_DIR="$w/explicit" \
    RUNNER_TEMP="$w/runner" XDG_CACHE_HOME="$w/xdg" \
    FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" "$TOOL" path shellcheck 2>/dev/null) \
    || fail "resolution under FM_TOOLS_DIR failed"
  case "$path" in "$w/explicit/"*) ;; *) fail "FM_TOOLS_DIR did not hold the cache: $path" ;; esac
  path=$(env -u FM_TOOLS_DIR -u RUNNER_TEMP PATH="$w/fakebin:$PATH" FM_TOOLS_FILE="$w/fm-tools.tsv" \
    XDG_CACHE_HOME="$w/xdg" FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" \
    "$TOOL" path shellcheck 2>/dev/null) || fail "resolution under the operator cache failed"
  case "$path" in "$w/xdg/firstmate/tools/"*) ;; *) fail "the operator cache did not hold the file: $path" ;; esac
  pass "the cache is FM_TOOLS_DIR when set, else a job's RUNNER_TEMP even with GITHUB_ACTIONS cleared, else the operator cache"
}

test_raw_format_invariants_word_probe_and_floor_refusal() {
  local w path out rc
  w=$(fm_tool_test_world raw-and-floor)
  # Raw binary (herdr style) and archive-root tar.gz with single-char v prefix (treehouse style).
  fm_tool_publish "$w" herdr 0.7.4 herdr raw -
  fm_tool_publish "$w" treehouse 2.0.1 treehouse tar.gz treehouse
  path=$(fm_tool_in "$w" "$TOOL" path herdr 2>/dev/null) || fail "raw binary cold install failed"
  [ -x "$path" ] || fail "raw binary was not published executable: $path"
  [ "$(fm_tool_in "$w" "$TOOL" path herdr 2>/dev/null)" = "$path" ] || fail "raw binary warm cache hit failed"
  fm_tool_in "$w" "$TOOL" path treehouse >/dev/null 2>&1 || fail "treehouse v-prefix tar.gz install failed"
  # Warm cache hit must still refuse raw invariant violations before returning the cached binary.
  awk -F '\t' -v OFS='\t' '$1 == "asset" && $2 == "herdr" { $6 = "herdr" } { print }' \
    "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path herdr 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "warm hit accepted raw row with member != '-': $out"
  assert_contains "$out" "must use member '-'" "raw member violation was not named"
  awk -F '\t' -v OFS='\t' '$1 == "asset" && $2 == "herdr" { $6 = "-"; $8 = sprintf("%064d", 0) } { print }' \
    "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path herdr 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "warm hit accepted raw row with mismatched archive/binary digests: $out"
  assert_contains "$out" "matching archive and binary sha256 digests" "raw digest mismatch invariant was not named"
  # A cold raw download that lands as a symlink is refused before hashing.
  rm -rf "$w/cache"/*
  fm_tool_publish "$w" herdr 0.7.4 herdr raw -
  rc=0
  out=$(FM_STUB_CURL_SYMLINK_TO="$w/store/herdr-$PLATFORM" fm_tool_in "$w" "$TOOL" path herdr 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "raw download symlink was accepted: $out"
  assert_contains "$out" "not a regular file" "raw symlink refusal did not explain itself"
  [ -z "$(find "$w/cache" -type f)" ] || fail "raw symlink refusal published a file"
  # Word-prefix probe rejects missing whitespace ("herdr0.7.4"), while v-prefix and colon-prefix keep working.
  fm_tool_publish "$w" herdr 0.7.4 herdr-glued raw -
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" path herdr 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "word-prefix probe accepted glued 'herdr0.7.4': $out"
  assert_contains "$out" "reports version <none>, pinned 0.7.4" "glued word-prefix rejection was not reported"
  # Non-exact rows (floor, npm, verified) are refused by path and fm_tool_cache_path naming tool and kind.
  printf 'tool\therdr-presentation\tfloor\t0.8.0\togulcancelik/herdr\t--version\therdr\n' >> "$w/fm-tools.tsv"
  printf 'tool\tpi-pkg\tnpm\t1.0.0\t@scope/pi\t--version\t-\n' >> "$w/fm-tools.tsv"
  for pair in herdr-presentation:floor pi-pkg:npm; do
    IFS=: read -r tid tkind <<EOF
$pair
EOF
    rc=0
    out=$(fm_tool_in "$w" "$TOOL" path "$tid" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "path accepted non-exact tool $tid ($tkind): $out"
    assert_contains "$out" "tool '$tid' has kind '$tkind'" "path refusal did not name tool and kind"
    rc=0
    out=$(fm_tool_in "$w" fm_tool_cache_path "$tid" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "fm_tool_cache_path accepted non-exact tool $tid ($tkind): $out"
    assert_contains "$out" "tool '$tid' has kind '$tkind'" "cache_path refusal did not name tool and kind"
  done
  fm_tool_assert_no_staging "$w"
  pass "raw format invariants, symlink-before-hash refusal, word-prefix probe boundary, and non-exact path refusals all hold"
}

test_version_ge_comparator() {
  local cand flr want got id
  while IFS='^' read -r cand flr want; do
    [ -n "$want" ] || continue
    got=0
    fm_tool_version_ge "$cand" "$flr" || got=$?
    [ "$got" -eq "$want" ] \
      || fail "fm_tool_version_ge '$cand' '$flr': expected $want, got $got"
  done <<'CASES'
18.1.20^18.1.20^0
18.1.21^18.1.20^0
18.2.0^18.1.20^0
100.0.0^18.1.20^0
18.1.19^18.1.20^1
18.0.99^18.1.20^1
2.0.0^18.1.20^1
0.64^0.64.0^0
0.64.0^0.64^0
0.64.1^0.64^0
0.63.9^0.64^1
0.64^0.64.1^1
v1.46.0^1.46.0^0
1.46.0^v1.46.0^0
v1.45.9^1.46.0^1
08.09.010^8.9.9^0
08.09.008^8.9.9^1
999999999999999999999999999.0.1^999999999999999999999999999.0.0^0
999999999999999999999999999.0.0^999999999999999999999999999.0.1^1
18.1.20.4^18.1.20^2
18.1.20^18.1.20.4^2
18.1.20-rc.1^18.1.20^2
18.1.20+build.1^18.1.20^2
18.1.20^18.1.20-rc.1^2
1^1.0.0^2
1.0.0^1^2
 1.0.0^1.0.0^2
1.0.0 ^1.0.0^2
abc^1.0.0^2
1.0.0^abc^2
CASES

  # Empty, missing-arg, and embedded-newline inputs all return 2.
  got=0; fm_tool_version_ge "" "1.0.0" || got=$?
  [ "$got" -eq 2 ] || fail "empty candidate expected 2, got $got"
  got=0; fm_tool_version_ge "1.0.0" "" || got=$?
  [ "$got" -eq 2 ] || fail "empty floor expected 2, got $got"
  got=0; fm_tool_version_ge "1.0.0" || got=$?
  [ "$got" -eq 2 ] || fail "missing floor arg expected 2, got $got"
  got=0; fm_tool_version_ge $'1.0.0\nextra' "1.0.0" || got=$?
  [ "$got" -eq 2 ] || fail "embedded newline candidate expected 2, got $got"

  # Pipefail safety in a subshell with set -o pipefail enabled.
  got=0
  ( set -o pipefail; fm_tool_version_ge 18.1.20 18.1.20 ) || got=$?
  [ "$got" -eq 0 ] || fail "pipefail subshell >= expected 0, got $got"
  got=0
  ( set -o pipefail; fm_tool_version_ge 18.1.19 18.1.20 ) || got=$?
  [ "$got" -eq 1 ] || fail "pipefail subshell < expected 1, got $got"
  got=0
  ( set -o pipefail; fm_tool_version_ge 18.1.20.4 18.1.20 ) || got=$?
  [ "$got" -eq 2 ] || fail "pipefail subshell invalid expected 2, got $got"

  # Every floor/verified tool row in bin/fm-tools.tsv resolves to a valid token.
  for id in no-mistakes gh-axi lavish-axi lavish-axi-board quota-axi grok omp cmux zellij; do
    cand=$(FM_TOOLS_FILE="$ROOT/bin/fm-tools.tsv" fm_tool_version "$id") \
      || fail "registry missing $id"
    fm_tool_version_ge "$cand" "$cand" \
      || fail "registry version '$cand' for $id is not a valid version token"
  done
  pass "fm_tool_version_ge enforces strict whole-token base-10 tri-state comparison safely under Bash 3.2 and pipefail"
}

fm_tool_test_cases=(
test_bumped_registry_moves_every_reader
test_digest_mismatch_publishes_and_runs_nothing
test_invalid_cache_file_is_refused_untouched
test_malformed_registry_and_relative_cache_refuse
test_cold_install_refuses_a_shared_directory
test_cold_install_root_repointed_mid_resolution
test_acl_write_grant_is_refused
test_cold_install_under_a_group_writable_umask
test_concurrent_cold_resolutions_converge
test_killed_install_never_blocks_the_next
test_cancel_after_final_check_publishes_verified
test_shared_tmpdir_cannot_replace_the_registry
test_download_retries_then_refuses_offline
test_path_never_shadows_the_pin
test_same_version_different_bytes_never_share
test_registry_rewrite_mid_install_stays_consistent
test_formats_members_and_probes
test_cache_location_precedence
test_raw_format_invariants_word_probe_and_floor_refusal
test_version_ge_comparator
)
fm_test_run_cases "${fm_tool_test_cases[@]}" -- "$@"
