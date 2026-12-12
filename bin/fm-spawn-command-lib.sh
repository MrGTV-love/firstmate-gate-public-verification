#!/usr/bin/env bash
# fm-spawn-command-lib.sh - backlog/preservation helpers and final launch-command
# assembly for bin/fm-spawn.sh.
#
# Extracted from bin/fm-spawn.sh with zero behavioral changes so source-aware
# ShellCheck stays under its per-root memory cap.

preserve_relaunch_meta() {
  awk -F= '
    BEGIN {
      split("window endpoint_task_id worktree project harness kind mode yolo branch tasktmp slot_manifest slot_base_sha slot_source_ref slot_owned_path slot_prepared_head base_branch upstream_consent model model_stale effort fixed_family omp_no_helpers dispatch_rule dispatch_route account account_provider api_key skill_selection skill_selection_reason skill_selection_picked write_confinement claude_session_id busy_gen spawn_gen launch_proof traceparent backend herdr_session herdr_workspace_id herdr_tab_id herdr_pane_id zellij_session zellij_tab_id zellij_pane_id orca_worktree_id terminal cmux_workspace_id cmux_surface_id home projects control_relaunch_tx recovery", keys, " ")
      for (i in keys) owned[keys[i]] = 1
    }
    !($1 in owned)
  ' "$RELAUNCH_META"
}

# Commit ordinary dispatch's In-flight transition, or recheck reconciliation's
# read-only admission (bin/fm-backlog-transition-lib.sh owns the invariant).
# It runs under this task's own meta lock so a steer or teardown racing the same
# id stays serialized. Defer it to the final commit point below so every earlier
# launch-delivery failure remains unwindable.
spawn_commit_backlog_transition() {
  [ "$BACKLOG_TRANSITION" = 1 ] || return 0
  if [ "$RECONCILE_ONLY" = 1 ]; then
    fm_backlog_relaunch_admission "$CONFIG" "$DATA" "$KIND" "$ID" 1
    return $?
  fi
  fm_backlog_atomic_transition dispatch "$STATE/$ID.meta" "$DATA" "$ID" "$STATE"
}

# The deferred-signal exit path's preservation report. A claim about preserved
# state is only trustworthy if that state is read back after the commit: the
# commit's own exit status has been observed to agree with a row that did not
# actually move (fm-yi4j evidence, 2026-09-05). This re-reads the paired record
# and the backlog row under the same per-task lock as the commit, repairs a row
# the commit believed it moved, and sets SPAWN_PRESERVED_CLAIM to exactly what
# was verified or attempted - never intent phrased as outcome.
spawn_report_preserved_state() {
  local repair_error=
  if ! fm_backlog_record_present "$STATE/$ID.meta" "task record" "$STATE"; then
    SPAWN_PRESERVED_CLAIM="preservation could not be verified: its paired task record is missing; close out its backlog item by hand"
    return 1
  fi
  if ! fm_backlog_row_probe "$DATA" "$ID"; then
    if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item was not found; close out its paired task record by hand"
    else
      SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item state is unreadable (${FM_BACKLOG_ROW_ERROR:-no error recorded}); close out its paired task record and backlog item by hand"
    fi
    return 1
  fi
  if [ "$RECONCILE_ONLY" = 1 ]; then
    if fm_backlog_relaunch_admission "$CONFIG" "$DATA" "$KIND" "$ID" 1; then
      SPAWN_PRESERVED_CLAIM="verified preserved: reconciliation-only owner with backlog state $FM_BACKLOG_ROW_STATE; no hold or dependency was changed"
      return 0
    fi
    SPAWN_PRESERVED_CLAIM="reconciliation-only preservation could not be verified: $FM_BACKLOG_TRANSITION_ERROR; no backlog repair was attempted"
    return 1
  fi
  if [ "$FM_BACKLOG_ROW_STATE" = "in_flight no no" ]; then
    SPAWN_PRESERVED_CLAIM="verified preserved: its paired task record is present and its backlog item is In flight"
    return 0
  fi
  # The commit reported success, but the row does not read back In flight:
  # move it now under the same lock and verify the result before naming it.
  fm_backlog_start "$DATA" "$ID" || repair_error=$FM_BACKLOG_TRANSITION_ERROR
  if [ -z "$repair_error" ] &&
    fm_backlog_row_probe "$DATA" "$ID" &&
    [ "$FM_BACKLOG_ROW_STATE" = "in_flight no no" ]; then
    SPAWN_PRESERVED_CLAIM="its backlog item did not read back In flight after the commit; it was moved to In flight now and verified, together with its paired task record"
    return 0
  fi
  # shellcheck disable=SC2034 # Output global read by bin/fm-spawn.sh signal trap.
  SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item reads ${FM_BACKLOG_ROW_STATE:-unreadable}${repair_error:+, and moving it to In flight failed ($repair_error)}; close out its paired task record and backlog item by hand"
  return 1
}

spawn_compose_launch_command() {
  local guard_data=${1:-} guard_config=${2:-}
  local tc_env tc_var sq_brief sq_turnend sq_piext sq_piturnend sq_piwatch \
    sq_ompext sq_ompcfg sq_ompsessioncfg sq_opinput sq_worktree sq_home \
    sq_primary_home supervision_model inbox_doorbells brief_opstate \
    brief_doorbell dsh_cfg_abs dsh_data_abs dsh_sp_json claude_settings
  sq_brief=$(shell_quote "$BRIEF")
  sq_turnend=$(shell_quote "$TURNEND")
  sq_piext=$(shell_quote "$STATE/$ID.pi-ext.ts")
  sq_piturnend=$(shell_quote "$PROJ_ABS/.pi/extensions/fm-primary-turnend-guard.ts")
  sq_piwatch=$(shell_quote "$PROJ_ABS/.pi/extensions/fm-primary-pi-watch.ts")
  sq_ompext=$(shell_quote "$STATE/$ID.omp-ext.ts")
  if [ "${ZERO_CONTEXT_SKILLS:-0}" = 1 ]; then
    sq_ompext="$sq_ompext -e $(shell_quote "$FM_ROOT/extensions/omp-zero-ctx-skill-picker.ts")"
  fi
  sq_ompcfg=$(shell_quote "${OMP_WORKER_CFG:-$FM_ROOT/.omp/fm-worker-overlay.yml}")
  sq_ompsessioncfg=$(shell_quote "${OMP_SESSION_CFG:-$FM_ROOT/.omp/fm-session-overlay.yml}")
  # shellcheck disable=SC2153 # Global HARNESS from bin/fm-spawn.sh.
  if [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ]; then
    # Title generation otherwise routes to any credentialed OpenRouter model.
    sq_ompcfg="$sq_ompcfg --config $(shell_quote "$STATE/$ID.omp-fallback.yml") --no-title"
    if [ "$OMP_NO_HELPERS" = 1 ]; then
      sq_ompcfg="$sq_ompcfg --config $(shell_quote "$FM_ROOT/.omp/fm-no-helpers-overlay.yml") --no-extensions --no-skills --no-rules --tools read,bash,edit,write,grep,glob,todo,ask"
    fi
  fi
  sq_opinput=$(shell_quote "$FM_ROOT/bin/fm-operational-input.sh")
  sq_worktree=$(shell_quote "$WT")
  MODELFLAG=$(model_flag_for_harness "$HARNESS" "$MODEL")
  # A pinned Pi launch confines Pi's model lookup to the declared provider.
  [ -z "$WORKER_ACCOUNT_PROVIDER" ] || MODELFLAG="--provider $(shell_quote "$WORKER_ACCOUNT_PROVIDER") $MODELFLAG"
  EFFORTFLAG=$(effort_flag_for_harness "$HARNESS" "$EFFORT" "$MODEL") || exit 1
  LAUNCH=${LAUNCH//__MODELFLAG__/$MODELFLAG}
  LAUNCH=${LAUNCH//__EFFORTFLAG__/$EFFORTFLAG}
  # Relaunch session continuity. Computed here, where the adopted endpoint (T) is
  # known, and substituted only into the Pi-family template's `__PIRESUME__`
  # placeholder; an empty value leaves every other launch byte-identical.
  RESUME_ARGS=
  if [ "$RELAUNCH" -eq 1 ]; then
    # shellcheck disable=SC2153 # Global BACKEND from bin/fm-spawn.sh.
    RESUME_ARGS=$(relaunch_resume_args "$HARNESS" "$BACKEND" "$T") || RESUME_ARGS=
  fi
  LAUNCH=${LAUNCH//__PIRESUME__/$RESUME_ARGS}
  CLAUDE_DEBUG_FLAG=
  [ "$CLAUDE_DEBUG" = 1 ] && CLAUDE_DEBUG_FLAG='--debug '
  LAUNCH=${LAUNCH//__CLAUDEDEBUG__/$CLAUDE_DEBUG_FLAG}
  CLAUDE_SESSION_FLAG=
  [ -z "$CLAUDE_SESSION_ID" ] || CLAUDE_SESSION_FLAG="--session-id $CLAUDE_SESSION_ID "
  LAUNCH=${LAUNCH//__CLAUDESESSION__/$CLAUDE_SESSION_FLAG}
  # Claude writes its shutdown_signal event only to CLAUDE_CODE_DIAGNOSTICS_FILE,
  # not to the --debug log, so a debug launch also names that file.
  # Teardown leaves it in place as evidence of the stop.
  if [ "$CLAUDE_DEBUG" = 1 ]; then
    LAUNCH="CLAUDE_CODE_DIAGNOSTICS_FILE=$(shell_quote "$STATE_REAL/$ID.claude-diagnostics.jsonl") $LAUNCH"
  fi
  if [ "$ZERO_CONTEXT_SKILLS" = 1 ] && [ "$HARNESS" = claude ] && [ -n "$CLAUDE_SKILL_HANDOFF_DIR" ]; then
    LAUNCH="FM_TC_ZERO_CTX_SKILLS=1 FM_TC_SKILL_HANDOFF_DIR=$(shell_quote "$CLAUDE_SKILL_HANDOFF_DIR") $LAUNCH"
  fi
  LAUNCH=${LAUNCH//__CLAUDEPERMFLAG__/$CLAUDE_PERM_FLAG}
  # A direct launch keeps the bare word, byte-identical to launches before the
  # launcher setting existed; only the wrapper's path needs quoting.
  [ "$CLAUDE_LAUNCH_BIN" = claude ] || CLAUDE_LAUNCH_BIN=$(shell_quote "$CLAUDE_LAUNCH_BIN")
  LAUNCH=${LAUNCH//__CLAUDEBIN__/$CLAUDE_LAUNCH_BIN}
  LAUNCH=${LAUNCH//__CLAUDEATTEMPTENV__/$CLAUDE_ATTEMPT_ENV}
  case "$LAUNCH" in
  *__CLAUDESETTINGS__*)
    if [ "$KIND" = secondmate ]; then
      LAUNCH=${LAUNCH//__CLAUDESETTINGS__/$(shell_quote "$STATE_REAL/$ID.claude-settings.json")}
    else
      claude_settings="'{\"feedbackDrafts\":\"off\"__CLAUDEATTRIBUTION____CLAUDEMDEXCLUDES__}'"
      LAUNCH=${LAUNCH//__CLAUDESETTINGS__/$claude_settings}
    fi
    ;;
  esac
  if [ "$KEEP_AI_TRAILERS" = 1 ]; then
    LAUNCH=${LAUNCH//__CLAUDEATTRIBUTION__/}
  else
    LAUNCH=${LAUNCH//__CLAUDEATTRIBUTION__/,'"attribution":{"commit":"","pr":"","sessionUrl":false}'}
  fi
  case "$LAUNCH" in
  *__CLAUDEMDEXCLUDES__*)
    LAUNCH=${LAUNCH//__CLAUDEMDEXCLUDES__/"$(fm_claude_md_excludes_json "$WT")"}
    ;;
  esac
  if [ "$RAW_LAUNCH" = 1 ] && [ "$HARNESS" = claude ]; then
    CLAUDE_MD_EXCLUDES=$(fm_claude_md_excludes_json "$WT")
    CLAUDE_RAW_PREFIX=
    if [ -n "$CLAUDE_MD_EXCLUDES" ]; then
      CLAUDE_RAW_PREFIX="bash $(shell_quote "$SCRIPT_DIR/fm-claude-memory-lib.sh") '{${CLAUDE_MD_EXCLUDES#,}}' "
    fi
    if [ -n "$CLAUDE_SESSION_ID" ]; then
      LAUNCH=$(python3 "$SCRIPT_DIR/fm-raw-launch.py" render-claude "$LAUNCH" "$CLAUDE_SESSION_ID" "$CLAUDE_RAW_PREFIX") || exit 1
    else
      LAUNCH=${LAUNCH//__CLAUDERAWPREFIX__/"$CLAUDE_RAW_PREFIX"}
    fi
  fi
  if [ "$HARNESS" = rovo ]; then
    ROVOCONFIGOVERRIDE=$(rovo_config_override_flag "$EFFORT" "$DATA" "$STATE" "$ID") || {
      echo "error: could not resolve this task's home paths for rovo's allowedExternalPaths grant" >&2
      exit 1
    }
    LAUNCH=${LAUNCH//__ROVOCONFIGOVERRIDE__/$ROVOCONFIGOVERRIDE}
  fi
  inbox_doorbells=''
  if [ "$KIND" != secondmate ]; then
    inbox_doorbells=$(fm_task_inbox_doorbells "$STATE" "$ID") || {
      echo "error: could not announce surviving instruction records for $ID" >&2
      exit 1
    }
    if [ -n "$inbox_doorbells" ]; then
      printf '\n%s\n' "$inbox_doorbells" >> "$BRIEF" || exit 1
    fi
  fi
  LAUNCH=${LAUNCH//__BRIEF__/$sq_brief}
  LAUNCH=${LAUNCH//__TURNEND__/$sq_turnend}
  LAUNCH=${LAUNCH//__PIEXT__/$sq_piext}
  LAUNCH=${LAUNCH//__PITURNEND__/$sq_piturnend}
  LAUNCH=${LAUNCH//__PIWATCH__/$sq_piwatch}
  LAUNCH=${LAUNCH//__OMPEXT__/$sq_ompext}
  LAUNCH=${LAUNCH//__OMPWORKERCFG__/$sq_ompcfg}
  LAUNCH=${LAUNCH//__OMPSESSIONCFG__/$sq_ompsessioncfg}
  LAUNCH=${LAUNCH//__OPINPUT__/$sq_opinput}
  case "$HARNESS" in
  dsh)
    # The launch patch replaces the dsh-tui row config, so it must also carry
    # the sessionId that the stock profile patch would otherwise take from the
    # launcher's --resume env. `resume` rewrites it for the task's newest
    # session and prints nothing when the binding changed or holds no session,
    # which prepares a fresh one; a binding it cannot read refuses the launch
    # rather than replace the conversation it holds.
    DSH_RUNTIME=
    # Inside a DSH primary or secondmate DSH_HOME is that session's private
    # runtime; FM_DSH_SOURCE_HOME keeps naming the operator's installed DSH.
    DSH_SOURCE_HOME=${FM_DSH_SOURCE_HOME:-${DSH_HOME:-$HOME/.dsh}}
    DSH_OPERATOR_HOME=${FM_DSH_OPERATOR_HOME:-$HOME}
    DSH_SKILL_ARGS=()
    if [ "$ZERO_CONTEXT_SKILLS" = 1 ] && [ "$KIND" != secondmate ]; then
      dsh_cfg_abs=$CONFIG
      case "$dsh_cfg_abs" in /*) ;; *) dsh_cfg_abs="$PWD/$dsh_cfg_abs" ;; esac
      dsh_data_abs="$DATA/$ID/skill-picker"
      case "$dsh_data_abs" in /*) ;; *) dsh_data_abs="$PWD/$dsh_data_abs" ;; esac
      dsh_sp_json=$(jq -cn \
        --arg fmRoot "$FM_ROOT" --arg fmHome "$FM_HOME" --arg configDir "$dsh_cfg_abs" \
        --arg stateDir "$dsh_data_abs" --arg workspace "$WT" --arg taskId "$ID" \
        --arg operatorHome "$DSH_OPERATOR_HOME" --arg workerKind "$KIND" \
        --arg taskInbox "$STATE_REAL/$ID.inbox" \
        '{fmRoot:$fmRoot, fmHome:$fmHome, configDir:$configDir, stateDir:$stateDir, workspace:$workspace, taskId:$taskId, operatorHome:$operatorHome, workerKind:$workerKind, taskInbox:$taskInbox}')
      DSH_SKILL_ARGS=(--skill-picker-json "$dsh_sp_json")
    fi
    if [ "$RELAUNCH" = 1 ] && [ "$RELAUNCH_PRIOR_HARNESS" = dsh ]; then
      if [ "$KIND" = secondmate ]; then
        DSH_RUNTIME=$(python3 "$SCRIPT_DIR/fm-dsh.py" resume "$STATE_REAL" "$ID" "$MODEL" "$EFFORT" "$WT" --primary-root "$FM_ROOT") || exit 1
      else
        DSH_RUNTIME=$(python3 "$SCRIPT_DIR/fm-dsh.py" resume "$STATE_REAL" "$ID" "$MODEL" "$EFFORT" "$WT" ${DSH_SKILL_ARGS[@]+"${DSH_SKILL_ARGS[@]}"}) || exit 1
      fi
    fi
    if [ -z "$DSH_RUNTIME" ]; then
      if [ "$KIND" = secondmate ]; then
        DSH_RUNTIME=$(FM_DSH_OPERATOR_HOME="$DSH_OPERATOR_HOME" python3 "$SCRIPT_DIR/fm-dsh.py" prepare-primary "$STATE_REAL" "$ID" "$SPAWN_GEN" "$DSH_SOURCE_HOME" "$MODEL" "$EFFORT" "$WT" "$FM_ROOT") || exit 1
      else
        DSH_RUNTIME=$(python3 "$SCRIPT_DIR/fm-dsh.py" prepare "$STATE_REAL" "$ID" "$SPAWN_GEN" "$DSH_SOURCE_HOME" "$MODEL" "$EFFORT" "$WT" ${DSH_SKILL_ARGS[@]+"${DSH_SKILL_ARGS[@]}"}) || exit 1
      fi
    fi
    # shellcheck disable=SC2034 # Read by bin/fm-spawn.sh dsh_wait_for_start.
    DSH_START_POSITION=$(python3 "$SCRIPT_DIR/fm-dsh.py" position "$STATE_REAL" "$ID") || exit 1
    LAUNCH=${LAUNCH//__DSHHOME__/"$(shell_quote "$DSH_RUNTIME/home")"}
    LAUNCH=${LAUNCH//__DSHCONFIG__/"$(shell_quote "$DSH_RUNTIME/dsh")"}
    LAUNCH=${LAUNCH//__DSHSOURCE__/"$(shell_quote "$DSH_SOURCE_HOME")"}
    LAUNCH=${LAUNCH//__DSHOPERATOR__/"$(shell_quote "$DSH_OPERATOR_HOME")"}
    LAUNCH=${LAUNCH//__DSHPATCH__/"$(shell_quote "$DSH_RUNTIME/launch.yml")"}
    LAUNCH=${LAUNCH//__DSHPATH__/"$(shell_quote "$PATH")"}
    LAUNCH=${LAUNCH//__DSHBIN__/"$(shell_quote "$DSH_BIN")"}
    ;;
  pi | pi-signed) LAUNCH=${LAUNCH//__PIBIN__/"$(shell_quote "$PI_BIN")"} ;;
  cursor) LAUNCH=${LAUNCH//__CURSORBIN__/"$(shell_quote "$CURSOR_BIN")"} ;;
  gemini) LAUNCH=${LAUNCH//__GEMINISETTINGS__/"$(shell_quote "$STATE_REAL/$ID.gemini-settings.json")"} ;;
  omp)
    LAUNCH=${LAUNCH//__OMPBIN__/"$(shell_quote "$OMP_BIN")"}
    if [ "$RAW_LAUNCH" = 0 ]; then
      if [ "${ZERO_CONTEXT_SKILLS:-0}" = 1 ]; then
        mkdir -p "$guard_data/skill-picker" || exit 1
        LAUNCH="FM_HOME=$(shell_quote "$FM_HOME") FM_CONFIG_OVERRIDE=$(shell_quote "$guard_config") FM_SKILL_STATE_DIR=$(shell_quote "$guard_data/skill-picker") FM_SKILL_PICKER_SESSION_ID=$(shell_quote "$ID") FM_SKILL_WORKSPACE=$(shell_quote "$WT") $LAUNCH"
      fi
      if [ "${FM_OMP_CODEX_ATTEMPT_CAPTURE:-0}" = 1 ] && [ "$KIND" != secondmate ]; then
        LAUNCH="FM_OMP_CODEX_ATTEMPT_JOURNAL=$(shell_quote "$TASK_TMP/omp-codex-attempts.$SPAWN_GEN.jsonl") $LAUNCH"
      else
        # The pane shell can outlive a task or inherit another capture path.
        LAUNCH="env -u FM_OMP_CODEX_ATTEMPT_JOURNAL $LAUNCH"
      fi
    fi
    ;;
  devin)
    LAUNCH=${LAUNCH//__DEVINBIN__/"$(shell_quote "$DEVIN_BIN")"}
    LAUNCH=${LAUNCH//__DEVINCONFIG__/"$(shell_quote "$STATE_REAL/$ID.devin-config.json")"}
    ;;
  agy) LAUNCH=${LAUNCH//__AGYBIN__/"$(shell_quote "$AGY_BIN")"} ;;
  esac
  LAUNCH=${LAUNCH//__WORKTREE__/$sq_worktree}
  # A record-backed launch brief is published into the state dir of the pane
  # receiving it, which for a secondmate is its own home, not this primary's.
  case "$LAUNCH" in
  *__BRIEFDOORBELL__*)
    case "$KIND" in
      secondmate) brief_opstate="$PROJ_ABS/state" ;;
      *) brief_opstate=$STATE ;;
    esac
    brief_doorbell=$(FM_TASK_ID="$ID" FM_STATE_OVERRIDE="$brief_opstate" "$FM_ROOT/bin/fm-operational-input.sh" record launch-brief <"$BRIEF") || {
      # shellcheck disable=SC2034 # Read by bin/fm-spawn.sh exit cleanup.
      SPAWN_BRIEF_FAILURE_REASON="could not publish the launch brief as an operational-inbox record"
      echo "error: could not publish the launch brief for $ID as an operational-inbox record under $brief_opstate; $HARNESS strips the typed operational marker, so the worker was not launched" >&2
      exit 1
    }
    if [ -n "$inbox_doorbells" ]; then
      brief_doorbell+=$'\n'"$inbox_doorbells"
    fi
    LAUNCH=${LAUNCH//__BRIEFDOORBELL__/"$(shell_quote "$brief_doorbell")"}
    ;;
  esac
  case "$LAUNCH" in
  *__CLAUDEADDDIRS__*)
    CLAUDE_ADD_DIRS=$(claude_add_dirs_flag "$KIND" "$STATE" "$DATA" "$FM_ROOT" "$ID") || {
      echo "error: could not resolve the task-channel directories for $ID's claude --add-dir grant" >&2
      exit 1
    }
    LAUNCH=${LAUNCH//__CLAUDEADDDIRS__/$CLAUDE_ADD_DIRS}
    ;;
  esac
  if [ "$RAW_LAUNCH" = 1 ] && [ "$CLAUDE_LAUNCH_BIN" != claude ]; then
    LAUNCH="$CLAUDE_LAUNCH_BIN --exec /bin/sh -c $(shell_quote "$LAUNCH")"
  elif [ "$RAW_LAUNCH" = 1 ] && [ "$HARNESS" = claude ] && [ "$WRITE_CONFINEMENT" = seatbelt-v1 ]; then
    # A confined compound raw claude command can start with a shell keyword env
    # cannot run, such as `[[`, and it needs the unset below applied to the whole
    # command; this host shell keeps that on every command inside the seatbelt.
    # Only the confined route takes it: an unconfined launch keeps exactly the
    # command its caller wrote, so Bash-only text such as a process substitution
    # still runs under the pane's own shell instead of this host's /bin/sh.
    LAUNCH="/bin/sh -c $(shell_quote "$LAUNCH")"
  fi
  # Herdr's native restore has typed a bare `claude --resume` into Firstmate
  # Claude panes after a reboot, bypassing the TeamClaude launch boundary; the
  # registration path, possibly Herdr's Claude integration, is not yet proven.
  # Unset HERDR_ENV only in this child, intended to stop that registration (not
  # yet proven on installed Herdr); keep the pane identity and
  # Firstmate's own busy hooks, and do not alter other panes or session settings.
  if [ "$HARNESS" = claude ]; then
    if [ "$BACKEND" = herdr ]; then
      LAUNCH="env -u HERDR_ENV FM_HERDR_RUNTIME=1 $LAUNCH"
    else
      LAUNCH="env -u HERDR_ENV -u FM_HERDR_RUNTIME $LAUNCH"
    fi
  fi
  case "$HARNESS" in
  claude | codex | opencode | pi | pi-signed | grok | kimi | gemini | muse | rovo | agy | devin)
    LAUNCH="env -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI $LAUNCH"
    ;;
  esac
  if [ "$HARNESS" = claude ] && { [ "$ALLOW_API_KEY" -eq 0 ] || [ -n "$WORKER_ACCOUNT" ]; }; then
    LAUNCH="/bin/sh -c $(shell_quote "$LAUNCH")"
  fi
  # Crewmate panes are created by a long-lived tmux/herdr daemon that does not
  # inherit firstmate's current environment, so a bare `claude` in the pane falls
  # back to the default ~/.claude store even when firstmate itself runs under a
  # different CLAUDE_CONFIG_DIR (for example a work-vs-personal subscription split).
  # Forward firstmate's own resolved store onto the claude launch so the crewmate
  # uses the same credential/config firstmate is authenticated with. Only when set;
  # an unset value is the single-store default and needs no prefix.
  # A home's worker account pin replaces that forwarding: the launch names the
  # pinned root (or unsets the variable for the ordinary Claude account) and
  # sheds the environment credentials Claude ranks above the root's login.
  if [ -n "$WORKER_ACCOUNT" ]; then
    case "$HARNESS" in
    claude)
      if [ -n "$WORKER_ACCOUNT_ROOT" ]; then
        LAUNCH="$(fm_worker_account_claude_shed) CLAUDE_CONFIG_DIR=$(shell_quote "$WORKER_ACCOUNT_ROOT") $LAUNCH"
      else
        LAUNCH="$(fm_worker_account_claude_shed) -u CLAUDE_CONFIG_DIR $LAUNCH"
      fi
      ;;
    pi | pi-signed)
      LAUNCH="PI_CODING_AGENT_DIR=$(shell_quote "$WORKER_ACCOUNT_ROOT") $LAUNCH"
      ;;
    esac
  elif [ "$HARNESS" = claude ] && [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    LAUNCH="CLAUDE_CONFIG_DIR=$(shell_quote "$CLAUDE_CONFIG_DIR") $LAUNCH"
  fi
  # A pre-existing pane may have captured credentials absent from the spawning
  # process and tmux server. Shed both variables for a non-opt-in Claude worker;
  # a worker-account pin already applies the same shed to its launch command.
  if [ "$HARNESS" = claude ] && [ "$ALLOW_API_KEY" -eq 0 ] && [ -z "$WORKER_ACCOUNT" ]; then
    LAUNCH="env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN $LAUNCH"
  fi
  # The pane's environment comes from the tmux/herdr daemon, not this process, so
  # a TeamClaude launch hands its wrapper the configuration its --check above
  # validated, under names only the wrapper's teamclaude calls read.
  if [ "$CLAUDE_LAUNCH_BIN" != claude ]; then
    tc_env='env -u FM_TC_XDG_CONFIG_HOME -u FM_TC_TEAMCLAUDE_CONFIG FM_TC_CONFIG_SNAPSHOT=1'
    for tc_var in XDG_CONFIG_HOME TEAMCLAUDE_CONFIG; do
      [ "${!tc_var+x}" != x ] || tc_env="$tc_env FM_TC_$tc_var=$(shell_quote "${!tc_var}")"
    done
    LAUNCH="$tc_env $LAUNCH"
  fi
  if [ "$KIND" = secondmate ]; then
    [ "$HARNESS" != omp ] || rm -f "$PROJ_ABS/state/.omp-live-model"
    sq_home=$(shell_quote "$PROJ_ABS")
    sq_primary_home=$(shell_quote "$FM_HOME")
    # Keep this in step with fm_supervision_model (bin/fm-wake-lib.sh).
    # docs/turnend-guard.md owns the model-aware verdict's hand-offs.
    # Pi and pi-signed secondmates receive extension to match
    # fm_supervision_model's own table, so their model-aware consumers treat the
    # extension hand-off exactly as a Pi primary's do.
    case "$HARNESS" in
    claude | cursor | agy) supervision_model=autoarm ;;
    pi | pi-signed | omp) supervision_model=extension ;;
    *) supervision_model=persistent ;;
    esac
    # Deliver the primary's EFFECTIVE trace-context decision as a normalized on/off
    # literal (never the raw FM_TRACE_CONTEXT string) so a FM_TRACE_CONTEXT override
    # on the primary reaches the secondmate's OWN workers, not just the copied
    # config/trace-context file: otherwise off would not disable them and on would
    # not enable them across the launch boundary (bin/fm-trace-context-lib.sh header).
    # Reuse the single frozen decision from the carrier resolution above so the
    # injected carrier and this on/off snapshot are guaranteed to agree.
    LAUNCH="FM_ROOT_OVERRIDE= FM_STATE_OVERRIDE= FM_DATA_OVERRIDE= FM_PROJECTS_OVERRIDE= FM_CONFIG_OVERRIDE= FM_PUBLIC_FOLLOWUP_PRIMARY_HOME=$sq_primary_home FM_HOME=$sq_home FM_TRACE_CONTEXT=$SPAWN_TRACE_EFFECTIVE FM_SUPERVISION_MODEL=$supervision_model $LAUNCH"
  fi
}
