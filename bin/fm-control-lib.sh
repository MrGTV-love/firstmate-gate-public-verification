#!/usr/bin/env bash
# fm-control-lib.sh - the ONE executable owner of firstmate's agent lifecycle
# CONTROL-PLANE mechanics.
#
# Data plane vs control plane (captain-approved root architecture, 2026-07-13).
# bin/fm-send.sh is the DATA plane: conversational text for the agent to read,
# always routing-marked for a kind=secondmate target so the reply comes back
# through the status path. That marking is exactly right for a message and
# exactly wrong for a lifecycle command: a marked "/quit" arrives as ordinary
# chat ("[fm-from-firstmate] /quit") that the agent reasons ABOUT instead of
# executing. bin/fm-control.sh is the CONTROL plane: allowlisted lifecycle
# verbs addressed to an exact task id, with the per-harness mechanics owned
# here rather than improvised per harness in agent prose.
#
# This file owns three capability tables plus their pure artifact-path tables.
# fm_control_endpoint_absence_verdict and its worktree-holder helper perform
# backend and process reads, and fm_control_relaunch_journal_verdict reads one
# journal file; the tables remain pure, and sourcing this file performs no
# probes:
#
#   1. Verb allowlist. There is no arbitrary-text and no generic raw-key entry
#      point on the control plane; a caller either names an allowlisted verb or
#      is refused.
#   2. Per-harness control mechanics: which key interrupts a running turn, how
#      many times it must be sent, whether the composer needs clearing after
#      that key, which adapter-owned cancellation acknowledgement is observable,
#      which command exits the agent, and which task kinds the adapter is
#      verified to run. These are the empirically verified facts previously
#      carried only in the harness-adapters skill's per-adapter tables; that
#      skill now points here so one executable owner holds them, and
#      bin/fm-send.sh's --key path reads the same table rather than a second
#      copy of it.
#   3. Per-backend capability: which named keys a runtime backend can deliver,
#      and whether the backend has a recovery-grade agent-state classifier
#      (bin/fm-backend.sh's fm_backend_agent_state) able to PROVE that an agent
#      stopped. A verb whose postcondition cannot be proven on the recorded
#      backend is refused rather than performed blind.
#
# `resume` is deliberately NOT a verb: it is not deterministic across the
# verified adapters (docs/agent-control.md owns the per-adapter resume facts).
# `relaunch` uses the brief on disk rather than a harness-private session as
# its durable instruction. The relaunch-time exception is
# fm_control_relaunch_resume_flag below: a reference the endpoint's runtime
# bound as its status authority is returned to a replacement with that adapter.

FM_CONTROL_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-tools-lib.sh disable=SC1091
. "$FM_CONTROL_LIB_DIR/fm-tools-lib.sh"

# The complete control-plane verb allowlist, one per line.
fm_control_verbs() {
  cat <<'EOF'
interrupt
exit
relaunch
authorize-continuation
reassociate
adopt
stay
rerecord-slot
EOF
}

fm_control_verb_allowed() {  # <verb>
  case "${1-}" in
    interrupt|exit|relaunch|authorize-continuation|reassociate|adopt|stay|rerecord-slot) return 0 ;;
  esac
  return 1
}

# The harnesses whose control mechanics are verified. Mirrors AGENTS.md
# section 4's verified-adapter list; an unverified adapter is refused rather
# than guessed at, exactly as a spawn on it would be.
fm_control_harnesses() {
  printf '%s\n' claude codex opencode pi pi-signed grok kimi cursor gemini muse rovo omp dsh agy devin
}

fm_control_harness_supported() {  # <harness>
  local harness found=1
  while read -r harness; do
    [ "$harness" = "${1-}" ] && found=0
  done < <(fm_control_harnesses)
  return "$found"
}

# The verified adapter a RECORDED harness value belongs to. Every table below
# is keyed by the exact verified adapter name, but a task launched from a raw
# command records the command's basename instead (bin/fm-spawn.sh derives
# harness= that way), which is why the spawn adapters match `claude*`, `muse*`,
# and friends. This is the one place that prefix rule is stated. `pi` and
# `pi-signed` are exact because a `pi*` prefix would swallow the signed adapter,
# `omp` is exact because an `omp*` prefix would claim unrelated commands, `agy`
# is exact for the same reason on an even shorter name, and an
# unrecognized value returns nonzero rather than being guessed into a family.
fm_control_harness_family() {  # <recorded-harness>
  case "${1-}" in
    pi) printf 'pi' ;;
    pi-signed) printf 'pi-signed' ;;
    omp) printf 'omp' ;;
    dsh|dsh-tui) printf 'dsh' ;;
    agy) printf 'agy' ;;
    devin) printf 'devin' ;;
    claude*) printf 'claude' ;;
    codex*) printf 'codex' ;;
    opencode*) printf 'opencode' ;;
    grok*) printf 'grok' ;;
    kimi*) printf 'kimi' ;;
    cursor*) printf 'cursor' ;;
    gemini*) printf 'gemini' ;;
    muse*) printf 'muse' ;;
    rovo*) printf 'rovo' ;;
    *) return 1 ;;
  esac
}

fm_control_omp_launch_check() {
  local executable=${1:-} reported version floor
  if [ -z "$executable" ]; then
    executable=$(type -P omp 2>/dev/null) || {
      echo "error: omp executable not found on PATH; install Oh My Pi or select a different verified harness" >&2
      return 1
    }
  fi
  floor=$(fm_tool_version omp 2>/dev/null) || {
    echo "error: cannot read minimum supported omp version from $(fm_tools_file)" >&2
    return 1
  }
  if reported=$(OMP_SKIP_SETUP=1 "$executable" --version 2>/dev/null); then
    version=${reported#omp/}
    if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && fm_tool_version_ge "$version" "$floor"; then
      return 0
    fi
  fi
  echo "error: installed omp version '${reported:-unknown}' is unsupported; minimum supported version is $floor; run 'omp update' to upgrade before launching or relaunching" >&2
  return 1
}

# Which task kinds an adapter is verified to run. muse, gemini, rovo, and
# devin are crewmate/scout adapters only: none has a primary supervision
# protocol, and bin/fm-spawn.sh refuses a --secondmate launch on any of them.
# The control plane asks this BEFORE it stops anything, so an incompatible
# relaunch target is refused while the current agent is still running rather
# than after it has been stopped.
fm_control_harness_supports_kind() {  # <harness> <kind>
  local harness=${1-} kind=${2-}
  fm_control_harness_supported "$harness" || return 1
  case "$harness" in
    muse|gemini|rovo|devin) [ "$kind" != secondmate ] || return 1 ;;
  esac
  return 0
}

# The key that cancels a running turn. Escape for every adapter except grok,
# whose Esc only moves focus to the scrollback; grok cancels on Ctrl+C.
# gemini names its own key in the running turn's status row
# (`(esc to cancel, <n>s)`), and a single Escape was verified to cancel it.
# rovo cancels on a single Escape too, printing "Agent cancelled" (verified,
# 202609.1.2). agy cancels on a single Escape, printing the Interrupted row
# with an idle composer and no repollution (verified live, agy 1.2.0 through
# Herdr). omp (Oh My Pi) shares Pi's single Escape and /quit exit.
# Its queued follow-ups can return to the composer; the recovery contract is
# owned by docs/watcher-continuity.md "omp restored-wake recovery".
fm_control_interrupt_key() {  # <harness>
  case "${1-}" in
    claude|codex|opencode|pi|pi-signed|omp|dsh|kimi|cursor|gemini|muse|rovo|agy|devin) printf 'Escape' ;;
    grok) printf 'C-c' ;;
    *) return 1 ;;
  esac
}

# How many times the interrupt key must be delivered. OpenCode and Devin need a double
# Escape; every other verified adapter interrupts on a single press.
fm_control_interrupt_repeat() {  # <harness>
  case "${1-}" in
    opencode|devin) printf '2' ;;
    claude|codex|pi|pi-signed|omp|dsh|grok|kimi|cursor|gemini|muse|rovo|agy) printf '1' ;;
    *) return 1 ;;
  esac
}

# The rendered proof, read from the visible viewport between presses, that the
# first interrupt press landed on a RUNNING turn; empty when the adapter sends
# its presses blind. Devin needs it because the same fast double Escape that
# cancels a running turn opens its /revert "Revert to step" picker on an idle
# agent, where a later Enter reverts file changes. One Escape on a running turn
# renders `esc again to interrupt` for about three seconds, while an idle agent
# renders nothing, so the second press is sent only after that proof and never
# sooner than fm_control_interrupt_press_gap: an unproven arm sends nothing
# more. Verified live on devin 3000.11.1: an idle pair opened the picker at a
# 0.05-0.1 s gap and did not at 0.15 s or more, and a running turn cancelled
# with a 0.6 s gap.
fm_control_interrupt_arm_signal() {  # <harness>
  case "${1-}" in
    devin) printf '%s' 'esc again to interrupt' ;;
    claude|codex|opencode|pi|pi-signed|omp|dsh|grok|kimi|cursor|gemini|muse|rovo|agy) ;;
    *) return 1 ;;
  esac
}

# The minimum seconds between two presses of an armed interrupt: several times
# Devin's observed idle double-tap window, well inside its three-second armed
# window. A turn that ends between the presses therefore cannot pair them.
fm_control_interrupt_press_gap() {  # <harness>
  case "${1-}" in
    devin) printf '0.5' ;;
    claude|codex|opencode|pi|pi-signed|omp|dsh|grok|kimi|cursor|gemini|muse|rovo|agy) printf '0.2' ;;
    *) return 1 ;;
  esac
}

# A rendered surface that a mistimed interrupt press can open and that must be
# dismissed with one more interrupt key before anything else is typed; empty
# when the adapter has none. Devin's revert picker is recognized by either of
# two independent rows, its `Revert to step:` title or its `↵ revert` footer,
# and Escape cancels it without reverting (verified live, devin 3000.11.1).
fm_control_interrupt_hazard_signal() {  # <harness>
  case "${1-}" in
    devin) printf '%s' 'Revert to step:|↵ revert' ;;
    claude|codex|opencode|pi|pi-signed|omp|dsh|grok|kimi|cursor|gemini|muse|rovo|agy) ;;
    *) return 1 ;;
  esac
}

# The adapter-owned post-interrupt clear key, or nothing when none is configured.
# muse restores the cancelled prompt as real bright text, so its interrupt
# sequence includes Ctrl+U; leaving it there would
# make the next submitted line - a steer, or this plane's own exit command -
# concatenate onto it. cursor was checked for exactly that behaviour and does
# NOT repollute: after a single Escape its composer shows only the `Add a
# follow-up` placeholder, so it needs no clear key. gemini was checked the
# same way and also does not repollute: after a single Escape it prints
# `Request cancelled.` and its composer shows only the `Type your message
# or @path/to/file` placeholder. omp sends no clear key even though queued
# follow-ups can return to the composer; watcher recovery is owned by
# docs/watcher-continuity.md "omp restored-wake recovery".
# Prints the key or nothing;
# a harness with no verified mechanics returns nonzero, matching the tables
# above.
fm_control_interrupt_clear_key() {  # <harness>
  case "${1-}" in
    muse) printf 'C-u' ;;
    claude|codex|opencode|pi|pi-signed|omp|dsh|grok|kimi|cursor|gemini|rovo|agy|devin) ;;
    *) return 1 ;;
  esac
}

fm_control_interrupt_ack_source() {  # <harness>
  case "${1-}" in
    muse) printf 'muse-session-terminal' ;;
    # cursor's transcript DOES type an aborted close, but its write latency
    # after an interrupt was measured as variable - sometimes seconds, sometimes
    # not within 20 - so a cancellation claim built on it would be unreliable.
    # Normal turn completion is prompt, which is what the busy fold depends on.
    # rovo's TUI prints "Agent cancelled" on Escape, but for parity with
    # claude/cursor this stays 'none': the ack is a rendered string, not a
    # recorded state source, and rovo has no busy wiring to confirm against.
    claude|codex|opencode|pi|pi-signed|omp|dsh|grok|kimi|cursor|gemini|rovo|agy|devin) printf 'none' ;;
    *) return 1 ;;
  esac
}

# The command that exits the agent from its own composer.
fm_control_exit_command() {  # <harness>
  case "${1-}" in
    claude|opencode|grok|kimi|cursor|muse|rovo|dsh) printf '/exit' ;;
    codex|pi|pi-signed|omp|gemini|agy|devin) printf '/quit' ;;
    *) return 1 ;;
  esac
}

# The key that answers a recognised exit picker with its Stay option, which
# closes the picker and leaves the agent running; nothing for an adapter with
# no recognised picker. Only Claude's background-task exit picker is recognised
# (fm_composer_blocking_dialog in bin/fm-composer-lib.sh owns the structure).
# Its Dialog binds Escape to the same handler as its Stay row, read from the
# bundled source of Claude Code 2.1.301. A Down-and-Enter sequence is not used
# because the row count varies: "Move to background and exit" is absent when
# the session has no background handler. Ctrl+C is never sent: the dialog
# exits the session on Ctrl+C and Ctrl+D.
fm_control_exit_picker_stay_key() {  # <harness>
  case "${1-}" in
    claude) printf 'Escape' ;;
    codex|opencode|pi|pi-signed|omp|dsh|grok|kimi|cursor|gemini|muse|rovo|agy|devin) ;;
    *) return 1 ;;
  esac
}

# The key that confirms the recognised exit picker's selected row, which the
# recogniser requires to be "Exit and stop tasks"; nothing for an adapter with
# no recognised picker.
fm_control_exit_picker_confirm_key() {  # <harness>
  case "${1-}" in
    claude) printf 'Enter' ;;
    codex|opencode|pi|pi-signed|omp|dsh|grok|kimi|cursor|gemini|muse|rovo|agy|devin) ;;
    *) return 1 ;;
  esac
}

# The launch argument that makes a RELAUNCH of <harness> RESUME an exact agent
# session instead of starting a fresh one, printed only when <registered-agent>
# is the label that session reference belongs to; nothing otherwise.
#
# This exists for one runtime failure, not as a general resume feature. Herdr
# gives a pane one status authority, and for Pi with its installed integration
# that authority is the lifecycle hooks, which also suppress Herdr's screen
# detection for the pane. That registration outlives its agent process in the
# crew shape - a nested worktree shell under the pane's top shell - and Herdr
# then applies only reports carrying the session identity it bound. A
# replacement agent started fresh in that same pane reports a NEW session, so
# its state reports are ignored and the pane stays frozen at whatever the
# previous agent last reported: a working crewmate reads idle until its task
# ends (reproduced and fixed live 2026-09-21; see docs/verification/runtime-backends.md; the read that
# supplies the reference is
# bin/backends/herdr.sh's fm_backend_herdr_pane_agent_session_ref).
#
# So the reference is not chosen from what looks recent - it is the exact
# identity the endpoint's own runtime recorded, which is why a matched
# registered-agent label is required: resuming a reference reported by a
# DIFFERENT agent would inject another agent's conversation into this launch.
# `pi` is the label Pi and pi-signed both report, so one entry covers both.
# Every other harness returns nothing and keeps today's fresh-session
# relaunch, which is what the adapter tables above (and the absence of a
# verified resume form for those harnesses) require.
#
# Prints the flag name only; the caller quotes and appends the reference, since
# shell quoting belongs to the owner of the launch line (bin/fm-spawn.sh).
fm_control_relaunch_resume_flag() {  # <harness> <registered-agent>
  case "${1-}" in
    pi|pi-signed)
      [ "${2-}" = pi ] && printf -- '--session'
      ;;
  esac
  return 0
}

# Which named keys a backend adapter can deliver. Every session provider
# normalizes Enter, Ctrl+C, and the Ctrl+U composer clear; Orca's terminal API
# exposes only an interrupt and an Enter, so it can deliver neither Escape nor
# Ctrl+U (bin/backends/orca.sh's fm_backend_orca_send_key).
fm_control_backend_supports_key() {  # <backend> <key>
  local backend=${1-} key=${2-}
  case "$backend" in
    tmux|herdr|zellij|cmux)
      case "$key" in Escape|Enter|C-c|C-u) return 0 ;; esac
      ;;
    orca)
      case "$key" in Enter|C-c) return 0 ;; esac
      ;;
  esac
  return 1
}

# Whether <backend> has a recovery-grade agent-state classifier. Only tmux and
# herdr implement fm_backend_agent_state; zellij, orca, and cmux report
# `unverified`, so no reading of theirs can prove an agent stopped. The control
# plane refuses a stop-proving verb there instead of reporting an unprovable
# transition as success.
fm_control_backend_state_verified() {  # <backend>
  case "${1-}" in
    tmux|herdr) return 0 ;;
  esac
  return 1
}

# fm_control_relaunch_journal_verdict: the ONE classification of a task's
# relaunch journal (state/<id>.control-relaunch), shared by reassociate and
# rerecord-slot, each of which maps the classes to its own verdicts. It reads
# only the file and prints one class:
#   absent               no journal;
#   unreadable           not a regular file, a symlink, unreadable, or its
#                        task= is not this task;
#   complete             phase=complete;
#   failed-closed        a failed:* phase whose rollback kept or restored the
#                        prior incarnation (prior-record-kept,
#                        prior-record-kept-agent-dead, instructions-restored);
#   failed-needs-stopped a failed:* phase that left the old agent alive or its
#                        state unproven (instructions-restored-agent-alive,
#                        instructions-restored-agent-state-<s>);
#   failed-open          any other or missing rollback on a failed:* phase;
#   in-flight            every other phase, a missing one and a bare failed:.
fm_control_relaunch_journal_verdict() {  # <journal> <task-id>
  local journal=${1-} id=${2-} phase rollback
  if [ ! -e "$journal" ] && [ ! -L "$journal" ]; then
    printf 'absent\n'
    return 0
  fi
  if [ ! -f "$journal" ] || [ -L "$journal" ] || [ ! -r "$journal" ] \
     || ! cat -- "$journal" >/dev/null 2>&1 \
     || [ "$(fm_backend_meta_exact_value "$journal" task)" != "$id" ]; then
    printf 'unreadable\n'
    return 0
  fi
  phase=$(fm_backend_meta_exact_value "$journal" phase) || phase=
  case "$phase" in
    complete) printf 'complete\n' ;;
    failed:?*)
      rollback=$(fm_backend_meta_exact_value "$journal" rollback) || rollback=
      case "$rollback" in
        instructions-restored-agent-state-*)
          case "${rollback#instructions-restored-agent-state-}" in
            ''|*[!A-Za-z0-9._-]*) rollback= ;;
          esac ;;
      esac
      case "$rollback" in
        prior-record-kept|prior-record-kept-agent-dead|instructions-restored) printf 'failed-closed\n' ;;
        instructions-restored-agent-alive|instructions-restored-agent-state-?*) printf 'failed-needs-stopped\n' ;;
        *) printf 'failed-open\n' ;;
      esac ;;
    *) printf 'in-flight\n' ;;
  esac
}

fm_control_lsof_path() (
  set -o pipefail
  printf '%s' "$1" | LC_ALL=C od -An -v -tu1 | LC_ALL=C awk '
    {
      for (i = 1; i <= NF; i++) {
        c = $i + 0
        if (c == 255) exit 1
        if (c == 8) printf "\\b"
        else if (c == 9) printf "\\t"
        else if (c == 10) printf "\\n"
        else if (c == 12) printf "\\f"
        else if (c == 13) printf "\\r"
        else if (c < 32) printf "^%c", c + 64
        else if (c == 92) printf "\\\\"
        else if (c >= 127) printf "\\x%02x", c
        else printf "%c", c
      }
    }
  '
)

# fm_control_worktree_agent_holder: whether a harness agent process has the
# recorded worktree (or a directory under it) as its working directory.
# Prints `none`, `held`, or `unknown`; only `none` is absence evidence.
# Unresolved evidence must stay `unknown`, never become a negative finding.
# docs/agent-control.md "Reclaiming a task whose endpoint is gone" owns the
# proof requirements; fm_agent_process_classify owns holder attribution.
fm_control_worktree_agent_holder() {  # <worktree>
  local wt=${1-} wt_real records rc line pid="" path root comm args argv0 holders="" seen=0 has_cwd=1
  case "$wt" in /*) ;; *) printf 'unknown'; return 0 ;; esac
  wt=${wt%/}
  [ -n "$wt" ] || { printf 'unknown'; return 0; }
  wt_real=$(cd "$wt" 2>/dev/null && pwd -P) || wt_real=$wt
  wt=$(fm_control_lsof_path "$wt") || { printf 'unknown'; return 0; }
  wt_real=$(fm_control_lsof_path "$wt_real") || { printf 'unknown'; return 0; }
  command -v lsof >/dev/null 2>&1 || { printf 'unknown'; return 0; }
  # Move the command-substitution shell as well as lsof out of the worktree:
  # either can disappear before the subsequent holder identity reads.
  records=$(cd / && LC_ALL=C lsof -w +c 0 -d cwd -F pn 2>/dev/null)
  rc=$?
  [ "$rc" -eq 0 ] || { printf 'unknown'; return 0; }
  while IFS= read -r line; do
    case "$line" in
      p*)
        [ "$has_cwd" -eq 1 ] || { printf 'unknown'; return 0; }
        pid=${line#p}
        seen=1
        has_cwd=0
        ;;
      n*)
        path=${line#n}
        case "$path" in /*) ;; *) printf 'unknown'; return 0 ;; esac
        has_cwd=1
        for root in "$wt" "$wt_real"; do
          case "$path/" in
            "$root"/*) holders="$holders $pid" ;;
          esac
        done
        ;;
    esac
  done <<HOLDERS
$records
HOLDERS
  [ "$seen" -eq 1 ] && [ "$has_cwd" -eq 1 ] || { printf 'unknown'; return 0; }
  for pid in $holders; do
    case "$pid" in ''|*[!0-9]*) printf 'unknown'; return 0 ;; esac
    comm=$(LC_ALL=C ps -p "$pid" -o comm= 2>/dev/null) || { printf 'unknown'; return 0; }
    args=$(LC_ALL=C ps -p "$pid" -o args= 2>/dev/null) || { printf 'unknown'; return 0; }
    [ -n "$comm" ] && [ -n "$args" ] || { printf 'unknown'; return 0; }
    argv0=${args%% *}
    case "$(fm_agent_process_classify "$comm" "$argv0" "$args" "$pid")" in
      agent) printf 'held'; return 0 ;;
      shell) ;;
      *) printf 'unknown'; return 0 ;;
    esac
  done
  printf 'none'
}

# fm_control_endpoint_absence_verdict: the ONE owner of the per-backend proof
# that an endpoint reading `missing` is actually GONE rather than merely
# unreachable from this seat. Call it only for a `missing` raw state.
#
# Prints "<verdict>\t<reason>" - always exactly one TAB, so a caller splits
# unambiguously with ${raw%%$'\t'*} and ${raw#*$'\t'}. The reason is empty
# except on `unproven`, where it is the concrete sentence the caller's refusal
# message embeds. It is returned on stdout rather than set in a variable
# because every caller reads this through a command substitution, where an
# assignment made here could never reach them.
#
# The verdicts:
#   gone     - absence is PROVEN. There is no endpoint and therefore no agent.
#   dead     - the endpoint is there after all and holds no agent.
#   alive    - the endpoint is there and an agent is running in it.
#   unproven - neither could be established; the caller must refuse.
#
# fm_backend_agent_state's `missing` conflates "the endpoint was DESTROYED"
# with "the endpoint is UNREACHABLE from here right now". An unreachable
# endpoint can still hold a live agent on the task's worktree, so every caller
# that would act on absence - `exit` claiming the agent stopped, `relaunch`
# re-creating the endpoint - must come through here rather than trusting the
# raw verdict.
#
# docs/agent-control.md "Reclaiming a task whose endpoint is gone" owns the
# backend proof requirements and reclaim policy. tmux callers must supply the
# recorded worktree as well as the target; a socket-local read alone cannot
# rule out a live owner on another socket.
fm_control_endpoint_absence_verdict() {  # <backend> <target> [worktree]
  local backend=${1-} target=${2-} worktree=${3-} session window inventory status holder pass=0
  fm_backend_source "$backend" \
    || { printf 'unproven\tbackend %s could not be loaded to prove anything about that endpoint' "'$backend'"; return 0; }
  case "$backend" in
    tmux)
      case "$target" in
        *:*:*|'':*|*:'') printf 'unproven\tthe recorded tmux endpoint is not a session:window pair'; return 0 ;;
        *:*) ;;
        *) printf 'unproven\tthe recorded tmux endpoint is not a session:window pair'; return 0 ;;
      esac
      session=${target%%:*}
      window=${target#*:}
      # Read the recorded session's inventory before and after the worktree
      # scan, so a window that appears between the two reads is caught.
      while [ "$pass" -lt 2 ]; do
        pass=$((pass + 1))
        inventory=$(fm_backend_tmux_window_inventory "=$session")
        status=$?
        case "$status" in
          0)
            if grep -Fqx -- "$window" <<<"$inventory"; then
              printf 'unproven\tthe recorded tmux window answers on the addressed server'
              return 0
            fi
            ;;
          2) ;;
          *) printf 'unproven\ttmux did not answer definitively about the recorded session'; return 0 ;;
        esac
        if [ "$pass" -eq 1 ]; then
          holder=$(fm_control_worktree_agent_holder "$worktree")
          case "$holder" in
            none) ;;
            held) printf 'unproven\tan agent process still holds the recorded worktree, so its endpoint may live on a server this process does not address'; return 0 ;;
            *) printf 'unproven\tthe processes holding the recorded worktree could not be read'; return 0 ;;
          esac
        fi
      done
      printf 'gone\t'
      ;;
    herdr)
      # Explicit recovery may restore the recorded session only after proven
      # server absence. The endpoint recheck itself stays read-only.
      if ! fm_backend_herdr_parse_target "$target" \
        || ! fm_backend_herdr_server_ensure "$FM_BACKEND_HERDR_SESSION" >/dev/null 2>&1; then
        printf 'unproven\tthe recorded herdr session server could not be safely ensured'
        return 0
      fi
      case "$(fm_backend_herdr_endpoint_absence_recheck "$target")" in
        dead) printf 'dead\t' ;;
        alive) printf 'alive\t' ;;
        missing) printf 'gone\t' ;;
        *) printf 'unproven\tthe recorded herdr session'"'"'s server could not be started, or its pane could not be classified once it was running' ;;
      esac
      ;;
    *)
      printf 'unproven\tbackend %s has no recovery-grade classifier, so absence cannot be proven on it at all' "'$backend'"
      ;;
  esac
}

# The per-task wiring artifacts a harness leaves behind, so a relaunch that
# changes harness (or re-arms the same one with a fresh busy generation) can
# clear the previous incarnation's wiring instead of leaving a stale hook
# pointing at a retired generation. Prints zero or more absolute paths, one per
# line: worktree-resident hook files and firstmate-owned state tokens only,
# never a harness's own managed config.
fm_control_harness_wiring_paths() {  # <harness> <worktree> <state-dir> <id> [kind]
  local harness=${1-} wt=${2-} state=${3-} id=${4-} kind=${5-}
  [ -n "$wt" ] && [ -n "$state" ] && [ -n "$id" ] || return 1
  if [ "$kind" != secondmate ]; then
    case "$harness" in omp|claude) printf '%s\n' "$state/$id.write-confinement.sb" ;; esac
  fi
  case "$harness" in
    # A secondmate's .claude/settings.local.json belongs to the captain.
    # Retire only the firstmate-owned settings file the launch passes to
    # --settings and the Stop pointer that carries the same busy generation.
    # A crewmate's hook file is the worktree settings.local.json.
    claude)
      if [ "$kind" = secondmate ]; then
        printf '%s\n' "$state/$id.claude-settings.json"
        printf '%s\n' "$wt/.fm-busy-stop"
      else
        printf '%s\n' "$wt/.claude/settings.local.json"
      fi
      ;;
    opencode) printf '%s\n' "$wt/.opencode/plugins/fm-busy-state.js" ;;
    pi|pi-signed) printf '%s\n' "$state/$id.pi-ext.ts" ;;
    omp) printf '%s\n' "$state/$id.omp-ext.ts" "$state/$id.omp-session.json" "$state/$id.omp-fallback.yml" ;;
    grok)
      printf '%s\n' "$wt/.fm-grok-turnend"
      printf '%s\n' "$state/$id.grok-turnend-token"
      ;;
    kimi)
      printf '%s\n' "$wt/.fm-kimi-turnend"
      printf '%s\n' "$state/$id.kimi-turnend-token"
      ;;
    muse)
      # muse installs no hook: its busy source is its own session event log,
      # bound to the pane by these two firstmate-owned sidecars. A relaunch
      # ONTO muse rewrites them, but a relaunch AWAY from muse must retire them
      # so no retired incarnation's session binding outlives the agent.
      printf '%s\n' "$state/$id.muse-session"
      printf '%s\n' "$state/$id.muse-session-current"
      ;;
    cursor) printf '%s\n' "$state/$id.cursor-session" ;;
    # gemini's busy-state and turn-end hooks live in a firstmate-owned
    # settings file the launch reaches through GEMINI_CLI_SYSTEM_SETTINGS_PATH,
    # so retiring that one file retires the whole incarnation's wiring. Nothing
    # is written into the worktree, whose own .gemini/settings.json belongs to
    # the project, and nothing global is installed.
    gemini) printf '%s\n' "$state/$id.gemini-settings.json" ;;
    devin) printf '%s\n' "$state/$id.devin-config.json" ;;
  esac
}

# The firstmate-owned global turn-end registry entry a harness mints per task.
# grok and kimi are the two adapters whose turn-end hook is global and gated by
# a private token file; every other adapter's wiring is fully covered by
# fm_control_harness_wiring_paths. Prints the registry path or nothing.
fm_control_harness_turnend_token_path() {  # <harness> <state-dir> <id>
  local harness=${1-} state=${2-} id=${3-}
  [ -n "$state" ] && [ -n "$id" ] || return 1
  case "$harness" in
    grok) printf '%s\n' "$state/$id.grok-turnend-token" ;;
    kimi) printf '%s\n' "$state/$id.kimi-turnend-token" ;;
  esac
}

fm_control_harness_turnend_auth_path() {  # <harness> <token>
  local harness=${1-} token=${2-}
  case "$token" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  case "$harness" in
    grok) printf '%s\n' "${GROK_HOME:-$HOME/.grok}/hooks/fm-turn-end.d/$token" ;;
    kimi) printf '%s\n' "$HOME/.kimi-code/fm-turn-end.d/$token" ;;
    *) return 0 ;;
  esac
}
