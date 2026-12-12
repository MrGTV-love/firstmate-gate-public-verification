#!/usr/bin/env bash
# bin/fm-composer-lib.sh - the ONE fleet-wide owner of composer classification:
# every shape a verified harness draws, every glyph, every container proof, and
# the empty|pending|pending-unproven|unknown|unknown-draft verdict, shared by every
# session-provider adapter (tmux via bin/fm-tmux-lib.sh, and
# bin/backends/{herdr,orca,cmux,zellij}.sh) and by fm-spawn.sh's kimi
# launch-readiness check.
#
# WHY THIS EXISTS (tasks fm-composer-shellglyph-safety and
# fm-composer-thin-adapter-refactor-r1): the adapters each carried their own
# copy of composer shape knowledge, and every copy drifted. The audited result
# (data/fm-composer-consolidation-audit-s1) was a 5-adapter x 6-harness matrix
# in which no adapter was right about more than five harnesses, no two adapters
# were wrong in the same places, and one harness was unreadable everywhere.
# The consolidation rule that prevents a recurrence: an adapter CAPTURES a
# screen and DESCRIBES its capabilities; it never classifies. A new harness
# shape is taught to fm_composer_classify_screen below, once, and every backend
# that can capture a screen learns it in the same commit.
#
# THE CAPABILITY MODEL: adapters differ in what their capture primitive can
# see, and those differences enter here as DATA (the <caps> argument), never as
# adapter code. Capability differences change how CONFIDENTLY a shape can be
# judged; they never change what the shapes ARE:
#   styled=1    the capture preserves ANSI styling, so ghost/placeholder text
#               is detectable and can be stripped (tmux -e, herdr --format
#               ansi, zellij dump-screen --ansi). With styled=0 (cmux, orca)
#               ghost text is unreadable, so an unpaired bare glyph row or
#               left-bar row carrying trailing non-idle text degrades to
#               `unknown` rather than `pending`: the text may be the harness's
#               own idle suggestion. Proven rule-pair interiors instead use
#               _fm_composer_rule_pair_row_content.
#   cursor=1    a cursor row is supplied (tmux #{cursor_y} only). The cursor
#               anchors shape selection: the shape containing the cursor is the
#               composer. Without it, the bottom-most shape wins.
#   identity=1  a native agent identity/state probe exists (herdr `agent get`;
#               the tmux pi foreground-process probe). Identity is what makes
#               Pi's blank separated composer provable; with identity=0 that
#               shape stays `unknown`.
#   rows=<n>    the capture's bounded row count (informational).
#   dsh-status=<model>\t<effort>\t<cwd>  the launch's own dsh identity; only
#               with it is dsh-tui's pre-usage status row furniture (see
#               _fm_composer_row_is_dsh_fresh_status). Only the dsh launch
#               check supplies it.
#
# THE STRICT BLANK-ROW RULE (captain decision blank-row-injection-posture,
# 2026-08-09): a blank or otherwise unidentified input row with no positive
# container proof is `unknown`; consumers requiring proven emptiness defer.
# This replaced tmux's permissive blank-cursor-row injection rule fleet-wide: a
# blank row under the cursor can be a modal dialog, a dead shell between
# transcript rules, or a mid-redraw pane, and the away-mode injector types
# escalations into whatever it calls empty. Positive container proof means one
# of the shapes in the catalogue below. fm-task-inbox-lib.sh separately owns
# the advisory doorbell pre-check.
#
# THE SHAPE CATALOGUE (all verified against real harnesses; byte-level
# captures in data/fm-composer-consolidation-audit-s1/report.md and
# docs/verification/runtime-backends.md):
#   bordered   - a complete boxed composer: a top border, side-bordered content
#                rows of the same family, and a bottom border (grok, kimi,
#                older claude). The bottom border may carry a TITLE (grok
#                writes its model name there); a titled bottom border that
#                still starts and ends with the family's rule glyph is
#                tolerated, including Grok 1.0.5's three-column title overhang.
#                dsh-tui (observed on 0.16.1) draws a rounded frame whose content rows open
#                with `⌸` and close with `⛶`, holding the `❯` prompt glyph.
#                Its content-width geometry is not comparable to the rule
#                borders because the glyph itself is content, so the sides,
#                the equal-indent borders, and the equal-width top/bottom
#                rules are the proof. Two status rows sit flush under the
#                frame (`<used>/<window> <pct>%`, then a middle-dot row with
#                dsh's `ctx` cell), plus `esc to interrupt` while a turn runs;
#                all three are furniture for the staleness probe. Before any
#                usage sample only `<model> · <effort> · <cwd>` is drawn,
#                without the `ctx` cell; it is furniture only flush under the
#                frame and as the screen's last row apart from that hint.
#   omp-box    - omp's titled `╭── π > ...╮` header, zero or more
#                side-bordered rows, and `╰─ <input> ─╯` input-bearing floor.
#                Unlike ordinary boxes, the floor is content, not just a rule.
#                Rule-only floors and misaligned body rows remain unproven.
#   omp-band   - native omp's `π > model > path > ⑂ branch ▶…%…┃…` status
#                header accepts `📁` ordinary and `🌳` linked-worktree paths.
#                It is one column inset from its `╰─` input row, followed by
#                literal three-space-gutter continuations. The floor and every
#                owned continuation are input; no right closing border exists.
#                Blank-boundary or insufficient-gutter continuations retain
#                draft uncertainty; enclosing bare drafts and Pi separator pairs retain
#                ownership of pasted band-looking rows.
#   bare       - an agent prompt glyph row with no border at all (claude `❯`,
#                codex `›`, muse `⟩`, cursor `→`). The agent glyph is itself the container
#                proof; a bare SHELL glyph (`>` `$` `%` `#`) never is.
#                A bare composer's WRAP region is bounded by blanks, unowned
#                structural edges, and harness furniture (omp's status row and
#                braille-only animation rows). Proven literal continuation rows
#                keep their prompt glyphs and omp-looking frame borders as input.
#                Owned continuations below an empty root still prevent emptiness,
#                including inside separator rules. Blanks end positive ownership:
#                native two-space-gutter prompt rows and complete indented frames
#                across that boundary carry ambiguity, never fresh empty proof or
#                successful empty/truncated extraction. Independent margin prompts
#                and standalone boxes retain their own boundaries.
#   omp status box - omp's `composer.shape: box` where the rounded top border is
#                not the exact `╭── π > ` omp-box header: a top border carrying
#                omp's status line (`╭─ 󰵗 · … ─╮`), optional `│ … │` rows,
#                and a folded last row that IS the bottom border (`╰─ text ─╯`).
#                Proven only by omp's status identity in the top border (see
#                FM_COMPOSER_OMP_BOX_TOP_RE_DEFAULT); not a bordered box
#                because that rule needs a side-bordered row and an aligned
#                top border.
#   left-bar   - opencode: rows prefixed by a heavy left bar `┃` with no
#                closing border, holding the idle hint, blank rows, and a
#                mode/model footer line.
#   separated  - pi: content rows between two solid horizontal `─` rules, no
#                glyph and no side border. Provable only with a live agent
#                identity reporting an idle/done pi (herdr `agent
#                get`; the tmux foreground-process probe), because a blank
#                region between two transcript rules is otherwise exactly the
#                strict rule's unidentifiable blank row.
#                A separated pair that closes over a bare AGENT-GLYPH row is a
#                different, self-proving thing: real claude 2.x draws exactly
#                that (`─` rule, `❯`+NBSP, `─` rule), so the glyph inside the
#                pair carries the shape and no identity is needed. Once the
#                session has a name, claude writes it into the top rule
#                (`──── <title> ─`); a TITLED rule only opens a pair, never
#                closes one (see _fm_composer_titled_rule_row). Proof requires
#                the glyph row inside, a printable ASCII title, and an opener
#                spanning exactly the closing rule's columns. A glyph-bearing
#                pair rejected by that proof stays ambiguous: classification
#                returns `unknown` or, for identified input risk, `unknown-draft`;
#                extraction refuses, never falling back to a bare prompt inside it.
#   agy pair   - Antigravity CLI (agy 1.3.3): the same two solid `─` rules with a
#                plain SHELL-glyph `>` prompt row inside. The `>` is never proof
#                on its own, so the pair is read only under a live agy identity
#                (herdr `agent get`), whose idle/done status is what proves
#                empty; the `>` row must lead the interior, and any text after
#                it or on a continuation row is pending. A working, blocked, or
#                unreadable agy never reads empty. The native status owns
#                idle versus busy; the busy footer (`esc to cancel`) below
#                the closing rule is read only as a second veto on empty,
#                and the idle footer (`? for shortcuts`) is never proof.
#
# KNOWN LIMIT: pasted omp frames inside drafts have unsafe Enter variants
# tracked by follow-up fm-omp-composer-pasted-frame-variants. The native-band
# and native-continuation regressions cover the currently supported containment
# boundaries, not every possible pasted-frame variant.
#
# KNOWN LIMIT: an idle native omp band drawn below its own `❯ omp` shell launch
# line with no transcript row between them (a fresh start) reads `unknown-draft`.
# The launch line's `❯` roots a bare draft whose indented rows may continue
# across the blank rows, so the band below it cannot prove emptiness. This is a
# false refusal on the safe side; a visible draft never reads `empty`.
#
# THE COMPOSER FOOTER ZONE (task firstmate-doorbell-vals-pending-p1): a
# harness draws its own furniture BELOW the composer - a user statusLine, a
# permission-mode hint - and the cursorless "bottom-most shape wins" rule
# looks exactly there. `→` (U+2192) is Cursor's prompt glyph but ordinary text
# everywhere else, so a statusLine opening with `→` was selected as a bare
# composer, swallowed the hint row under it as wrapped input, and answered
# `pending` on a visibly empty pane; `fm_task_inbox_ring` defers on exactly
# that verdict, so every steer to a claude worker on herdr was skipped
# (measured live 2026-09-20, claude 2.1.236 on herdr, three of five
# panes). The rule is owned once, by the cursorless selection boundary: an
# ENVELOPE that CLOSED over an agent prompt glyph is a proven composer
# container, so a BARE candidate among the contiguous non-blank rows below its
# closing row is that composer's own footer furniture and not a composer. The
# proven envelope is selected instead, retaining its interior; footer-aware
# staleness checks resume past the zone.
#
# THE ASYMMETRY that bounds it: `empty` is the one verdict that authorizes
# fail-closed injection, so this rule may move a verdict only toward
# REFUSING, never toward `empty`. A false refusal costs one undelivered
# message; a false `empty` overwrites a visible draft or types into a working
# agent. So the zone counts only when EVERY row in it is demonstrably furniture
# (_fm_composer_row_is_composer_furniture): one unclaimed activity row
# (`Working on request...`) makes the whole run activity and the envelope above
# it stale, and a row leading with the SAME glyph the envelope was proven by
# (`❯ my typed draft`) is a live composer that keeps winning. Where a shape
# cannot demonstrate which it is, the refusal is the answer. The zone is
# bounded further by a blank row, and an envelope that closed over no glyph row
# (codex's `permissions: YOLO mode` startup banner) proves nothing and demotes
# nothing.
#
# COVERAGE: this is exercised for the bordered box and the pi separator pair,
# the two shapes claude 2.x renders. The opencode left bar is wired in for the
# same treatment but is UNEXERCISED - every left-bar row this repo records
# leads with plain text, and opencode's own prompt character is `>`, a SHELL
# glyph deliberately outside the agent set, so no opencode shape recorded here
# can prove a left-bar envelope and open a zone under it.
#
# THE SAFETY RULE for prompt-bearing shapes: a bare shell glyph (`>` `$` `%` `#`) -
# what a pane shows once its agent has exited to a plain login shell - is a
# genuine empty agent composer ONLY inside a bordered container, or inside the
# `agy pair` above under a live agy identity. On a bare row
# it is a dead-shell prompt and classifies `unknown` (never a safe injection
# target). A `$` followed immediately by a digit is Pi's cost footer, not this
# prompt (`FM_COMPOSER_PI_STATUS_RE_DEFAULT`).
# The AGENT glyphs `❯` (claude), `›` (codex), `⟩` (U+27E9, muse),
# `→` (U+2192, cursor), and `❭` (U+276D, devin) are a genuine empty agent
# composer either way.
# Both glyph sets are declared
# exactly once below; every decision reaches them through the declarations.
#
# GHOST/PLACEHOLDER TEXT (task afk-herdr-false-pending): a harness fills an
# otherwise-empty composer with de-emphasized ghost text - claude's rotating
# prompt suggestion, codex's idle suggestion, grok's placeholder, or cursor's
# idle placeholder - which a
# plain capture cannot tell apart from text a human typed. codex-cli 0.154.0
# draws its `Ask Codex to do anything` placeholder as SGR-2 dim text after the
# bare `›` glyph, which fm_composer_strip_ghost removes.
# fm_composer_strip_ghost is the ONE ANSI-aware extractor of "real typed
# content": it drops every de-emphasized run - dim/faint (SGR 2) AND a
# dark/muted TRUECOLOR foreground - and keeps only normal-intensity,
# normally-coloured text.
# Ghost stripping is a STYLE test, so it cannot see furniture a harness draws
# at normal intensity: codex-cli 0.154.0 animates a braille "starfield" around
# its idle composer in greys on both sides of the ghost luminance ceiling, so
# the brighter cells survive the strip and used to read as typed input. Those
# cells are recognised by SHAPE instead (fm_composer_strip_braille, declared
# next to the idle placeholders below), and only
# where a bare composer's furniture can sit: behind the glyph row's content
# and on the rows that bound its wrap region.
#
# UNICODE WHITESPACE (issue #1988; open PRs #1995/#2047 target the same
# defect and #1995's naming is adopted here so the implementations converge):
# a harness may separate its prompt glyph from composer content with a
# non-ASCII space. Real claude 2.x draws its EMPTY composer as exactly `❯`
# followed by U+00A0 NO-BREAK SPACE. POSIX `[[:space:]]` includes U+00A0 only
# under some locales, so every trim used to be locale-dependent: the same live
# pane read `empty` under a UTF-8 shell and `pending` under LC_ALL=C (a
# daemon, launchd, or ssh context), deferring every away-mode escalation.
# fm_composer_normalize_trim_var is the one fix: it maps every code point
# Unicode gives the property White_Space=Yes outside ASCII onto a plain ASCII
# space before any trim or comparison, byte-exactly, so the verdict cannot
# depend on the ambient locale. Glyph strips use literal byte-exact pattern
# removal for the same reason: `${v#?}` removes one BYTE under LC_ALL=C and
# one CHARACTER under UTF-8, which used to leave partial multibyte residue.
#
# Re-sourcing is a cheap idempotent redefinition, so this file needs no
# include guard (matching bin/fm-tmux-lib.sh).

# fm_composer_strip_ansi: drop every CSI escape sequence, leaving plain text.
# Used for STRUCTURAL row/shape detection, where ghost text must be KEPT so the
# composer box border or bare prompt glyph is still visible; content extraction
# uses fm_composer_strip_ghost instead. Reads the styled text on stdin and prints
# plain text (stdin-only, matching fm_composer_strip_ghost). The character class
# includes ':' so an ITU colon-form SGR (38:2::r:g:b) is stripped whole, not left
# with a dangling tail.
fm_composer_strip_ansi() {
  local esc; esc=$(printf '\033')
  LC_ALL=C sed "s/${esc}\\[[0-9;:?]*[[:alpha:]]//g"
}

# Every code point Unicode gives the property White_Space=Yes that lies OUTSIDE
# ASCII, as UTF-8 byte sequences. Built from octal escapes rather than written
# literally so each entry stays reviewable in source instead of being an
# invisible character:
#   U+0085 NEXT LINE                  U+00A0 NO-BREAK SPACE
#   U+1680 OGHAM SPACE MARK           U+2000..U+200A EN QUAD..HAIR SPACE
#   U+2028 LINE SEPARATOR             U+2029 PARAGRAPH SEPARATOR
#   U+202F NARROW NO-BREAK SPACE      U+205F MEDIUM MATHEMATICAL SPACE
#   U+3000 IDEOGRAPHIC SPACE
# ASCII whitespace is absent because POSIX `[[:space:]]` already covers it.
# U+200B ZERO WIDTH SPACE is deliberately absent: Unicode gives it
# White_Space=No (a format character), so listing it would substitute this
# owner's own guess for the property it claims to follow. The live harness
# guard (bin/fm-test-run.sh, live-harness-optin) is what catches a harness
# that starts drawing its composer with a character outside this property.
FM_COMPOSER_UNICODE_SPACES=()
for _fm_composer_space_octal in \
  '\0302\0205' '\0302\0240' '\0341\0232\0200' \
  '\0342\0200\0200' '\0342\0200\0201' '\0342\0200\0202' '\0342\0200\0203' \
  '\0342\0200\0204' '\0342\0200\0205' '\0342\0200\0206' '\0342\0200\0207' \
  '\0342\0200\0210' '\0342\0200\0211' '\0342\0200\0212' \
  '\0342\0200\0250' '\0342\0200\0251' '\0342\0200\0257' \
  '\0342\0201\0237' '\0343\0200\0200'; do
  printf -v _fm_composer_space_utf8 '%b' "$_fm_composer_space_octal"
  FM_COMPOSER_UNICODE_SPACES+=("$_fm_composer_space_utf8")
done
unset -v _fm_composer_space_octal _fm_composer_space_utf8

# fm_composer_normalize_spaces_var: the ONE Unicode-whitespace mapping.
# Replaces in place through the named variable so no caller needs a subshell.
# Substitution, never deletion: deleting would silently join "foo<NBSP>bar"
# into one token, while a space preserves the separation the harness drew.
fm_composer_normalize_spaces_var() {  # <varname>
  local __fmns_name=$1 __fmns_text=${!1} __fmns_space
  for __fmns_space in "${FM_COMPOSER_UNICODE_SPACES[@]}"; do
    __fmns_text=${__fmns_text//"$__fmns_space"/ }
  done
  printf -v "$__fmns_name" '%s' "$__fmns_text"
}

# fm_composer_normalize_trim_var: the one whitespace-normalizing trim shared by
# this owner and every structural row scan - map Unicode whitespace onto ASCII
# space, then strip leading and trailing whitespace, in place through the named
# variable. Idempotent, locale-independent.
fm_composer_normalize_trim_var() {  # <varname>
  local __fmnt_name=$1 __fmnt_text
  fm_composer_normalize_spaces_var "$__fmnt_name"
  __fmnt_text=${!__fmnt_name}
  __fmnt_text="${__fmnt_text#"${__fmnt_text%%[![:space:]]*}"}"
  __fmnt_text="${__fmnt_text%"${__fmnt_text##*[![:space:]]}"}"
  printf -v "$__fmnt_name" '%s' "$__fmnt_text"
}

# fm_composer_strip_ghost: the ONE fleet-wide ANSI-aware extractor of "real typed
# content" from a captured, styled composer row. Reads the styled line on stdin
# (from `tmux capture-pane -e`, `herdr pane read --format ansi`, or
# `zellij action dump-screen --ansi`) and prints the
# plain, non-ghost text on stdout, dropping:
#   - dim/faint runs (SGR 2): how claude and codex render ghost/suggestion text.
#     A reset (SGR 0) or normal-intensity (SGR 22) ends a dim run.
#   - dark/muted TRUECOLOR foreground runs (SGR 38;2;r;g;b or the colon form
#     38:2::r:g:b) whose perceived luminance (0.299R + 0.587G + 0.114B) is below
#     FM_COMPOSER_GHOST_LUMA_MAX (default 128): how grok renders its placeholder
#     and hint text. A reset (SGR 0), a default-foreground (SGR 39), any base
#     foreground colour (30-37 / 90-97), or a lighter 38;2 foreground ends the
#     dark-foreground run. The default assumes a DARK terminal theme with
#     bright typed input; backend exceptions are owned by their adapters
#     (Herdr: docs/herdr-backend.md "Claude composer proof").
#     The SGR-2 signal above stays theme-independent. A 256-colour
#     foreground (38;5;n) is NOT luminance-tested - it is palette-dependent and
#     no fleet harness uses it for ghost text, so it is kept (real text wins:
#     under-stripping merely defers, which the max-defer alarm surfaces, while
#     over-stripping would inject over real input).
# Raising FM_COMPOSER_GHOST_LUMA_MAX is not free: muse draws its `⟩` prompt glyph
# in truecolor 38;2;90;160;255, luminance ~149.9 (verified, muse 0.1.0-R708.1),
# the tightest margin over the 128 default in the fleet. Above ~150 that glyph is
# stripped as ghost text, which is why the bare-glyph fallback below must also
# recognise every agent glyph from the UNSTRIPPED plain row.
# The dim/faint and dark-foreground states are tracked together as "de-emphasis";
# codes are processed left to right within a sequence, so "ESC[0;2m" reads as dim.
# LC_ALL=C makes awk walk bytes, so multibyte glyphs (e.g. ❯) and de-emphasised
# runs alike pass through or drop intact without locale-dependent classes.
fm_composer_strip_ghost() {
  LC_ALL=C awk -v lumamax="${FM_COMPOSER_GHOST_LUMA_MAX:-128}" '
    function sgr_code(v, b) {
      b = v
      sub(/:.*/, "", b)
      if (b == "") b = "0"
      return b
    }
    function skip_color_payload(a, p, k, mode, code) {
      if (index(a[p], ":") > 0) return p
      if (p >= k) return p
      mode = a[p + 1]
      code = sgr_code(mode)
      if (index(mode, ":") > 0) return p + 1
      if (code == "5") return p + 2
      if (code == "2") return p + 4
      return p + 1
    }
    # fg38_is_dark: 1 when the SGR 38 foreground starting at param p is a
    # TRUECOLOR (38;2 / 38:2) whose luminance is below lumamax; 0 otherwise
    # (a 38;5 palette colour, a bright truecolor, or a malformed run).
    function fg38_is_dark(a, p, k, lumamax,   spec, nf, f, r, g, b) {
      spec = a[p]
      if (index(spec, ":") > 0) {           # colon form: whole colour in a[p]
        nf = split(spec, f, ":")
        if (f[2] != "2" || nf < 5) return 0
        r = f[nf - 2] + 0; g = f[nf - 1] + 0; b = f[nf] + 0
        return ((299*r + 587*g + 114*b) / 1000 < lumamax) ? 1 : 0
      }
      if (p + 1 > k || a[p + 1] != "2" || p + 4 > k) return 0
      r = a[p + 2] + 0; g = a[p + 3] + 0; b = a[p + 4] + 0
      return ((299*r + 587*g + 114*b) / 1000 < lumamax) ? 1 : 0
    }
    {
      line = $0; out = ""; dim = 0; darkfg = 0; n = length(line); i = 1
      while (i <= n) {
        c = substr(line, i, 1)
        if (c == "\033") {            # ESC: consume a CSI ... final-byte sequence
          j = i + 1
          if (substr(line, j, 1) == "[") {
            j++; params = ""
            while (j <= n) {
              cc = substr(line, j, 1)
              if (cc ~ /[@-~]/) break
              params = params cc; j++
            }
            if (j <= n && substr(line, j, 1) == "m") {   # SGR: update de-emphasis
              if (params == "") params = "0"
              k = split(params, a, ";")
              for (p = 1; p <= k; p++) {
                v = a[p]; code = sgr_code(v)
                if (code == "38") {
                  darkfg = fg38_is_dark(a, p, k, lumamax)
                  p = skip_color_payload(a, p, k)
                } else if (code == "48" || code == "58") {
                  p = skip_color_payload(a, p, k)
                } else if (code == "2") dim = 1
                else if (code == "0") { dim = 0; darkfg = 0 }
                else if (code == "22") dim = 0
                else if (code == "39") darkfg = 0
                else if (code + 0 >= 30 && code + 0 <= 37) darkfg = 0
                else if (code + 0 >= 90 && code + 0 <= 97) darkfg = 0
              }
            }
            if (j <= n) { i = j + 1; continue }
          }
          i = i + 1; continue          # lone/other ESC: drop the ESC byte only
        }
        if (dim == 0 && darkfg == 0) out = out c   # keep only non-de-emphasised bytes
        i++
      }
      print out
    }
  '
}


# --- Delivery-only rendered busy footers (backend-agnostic) -------------------
#
# These live here, in the ONE shared composer/delivery owner, rather than in any
# single backend adapter, because every backend needs them for the SAME job:
# proving a submitted Enter actually landed. Keeping them in bin/fm-tmux-lib.sh
# made cursor's signature reachable only from tmux, even though herdr, zellij,
# cmux, and orca run the same harnesses and face the same acknowledgement
# problem.
#
# This is a DELIVERY guard, deliberately NOT a worker-state source. The semantic
# busy contract - what firstmate records and supervises on - is owned by
# bin/fm-busy-lib.sh, which forbids classifying a harness from rendered text.
# Matching a footer to confirm a keystroke landed is a different question from
# asking what a worker is doing, and the two must not be conflated.
# Delivery-only rendered busy footers per harness. claude/codex: "esc to
# interrupt"; opencode: "esc interrupt"; pi: "Working..."; omp: "Working…"; grok: "Ctrl+c:cancel"; agy: "esc to cancel";
# devin: "esc twice to interrupt" and its "❭ Guide Devin while it works" working composer.
# Claude's current spinner has a rotating glyph and word, but every active-turn
# line has an ellipsis followed by a parenthesized elapsed duration. Keep this
# signature separate from the shared default because that shape is not generic
# enough to classify arbitrary harness output safely.
# Kimi's anchored moon-phase spinner is separate because bare moon glyphs in
# ordinary output must not classify another harness as busy. Leading whitespace is
# OPTIONAL; whitespace on both sides of the separator is REQUIRED because every
# captured spinner row had it. A zero-whitespace form has NEVER been observed and
# is deliberately not matched. The line end is intentionally unanchored because
# rotating tip text follows and is not required to be present. The idle status
# bar's lowercase `thinking` label and independently rotating tip text are not
# busy signals on their own.
# The full moon-phase set remains locale- and emoji-font-sensitive because Kimi
# exposes no stable ASCII busy token.
# The harness-less default is the UNION of the per-harness tokens below, used
# when a caller has no recorded harness for the pane (the submit cores read the
# baseline and the post-Enter transition this way). cursor's `ctrl+c to stop` is
# part of that union for the same reason the others are: without it a cursor
# submit could never be acknowledged, because cursor parks its terminal cursor
# outside its composer and the composer verdict is therefore always `unknown`.
# agy's `esc to cancel` is part of the union for the same reason: an explicit
# tmux agy endpoint reaches the submit core with no recorded harness, and its
# bare `>` composer verdict is `unknown`, so the busy footer is the only
# turn-started acknowledgement that path can read.
FM_DELIVERY_CLAUDE_BUSY_REGEX_DEFAULT='esc to interrupt|…[[:space:]]+\([0-9]+[smh]'
# Devin 3000.11.1: the working composer and interrupt hint are independent
# delivery signals. Neither is used as semantic worker-state evidence.
FM_DELIVERY_DEVIN_BUSY_REGEX_DEFAULT='esc twice to interrupt|^[[:space:]]*❭ Guide Devin while it works$'
FM_DELIVERY_CODEX_BUSY_REGEX_DEFAULT='esc to interrupt'
FM_DELIVERY_OPENCODE_BUSY_REGEX_DEFAULT='esc interrupt'
FM_DELIVERY_PI_BUSY_REGEX_DEFAULT='Working\.\.\.'
# omp (Oh My Pi) renders its TUI busy line as `Working…` with U+2026 HORIZONTAL
# ELLIPSIS, not Pi's three ASCII dots (verified byte-level on omp 18.1.2,
# re-verified live on 18.1.11 through the Herdr backend). Only the TUI form is
# accepted: every supervised omp pane is the TUI, and the three-dot spelling its
# headless -p mode writes to stderr never reaches a pane. The status row's
# leading braille spinner plus elapsed cell (`⠧ 11s`) is the second, independent
# busy signal, so no single vendor string is load-bearing; its idle form is a
# static identity glyph with no elapsed time.
# The spinner is an alternation of omp 18.1.11's unicode-preset frames (its
# `status` set ⣾⣽⣻⢿⡿⣟⣯⣷ and `activity` set ⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏, read from the
# build that rendered the live `⠧`), declared once for the busy regex and the
# status-row furniture rule below. It is deliberately NOT a bracket range over
# the braille block: GNU grep rejects a range between multibyte endpoints
# ("Invalid collation character"), so `[⠁-⣿]` compiled on macOS and failed
# every omp busy and furniture read on Linux CI.
FM_OMP_SPINNER_FRAMES_RE='(⠋|⠙|⠹|⠸|⠼|⠴|⠦|⠧|⠇|⠏|⣾|⣽|⣻|⢿|⡿|⣟|⣯|⣷)'
FM_DELIVERY_OMP_BUSY_REGEX_DEFAULT='Working…|^[[:space:]]*'"$FM_OMP_SPINNER_FRAMES_RE"'[[:space:]]+[0-9]+[smh]|^[[:space:]]*╭(─)+[[:space:]]+'"$FM_OMP_SPINNER_FRAMES_RE"'[[:space:]]+([0-9]+[smh])+[[:space:]]+(>|·)[[:space:]]|^[[:space:]]*⎋[[:space:]]+Waiting([[:space:]]|$)'
FM_DELIVERY_GROK_BUSY_REGEX_DEFAULT='Ctrl\+c:cancel'
# cursor-agent's busy footer. The TOKEN is matched, not the spinner verb: the
# same version rendered both `Working` and `Running` beside its braille spinner
# in two consecutive turns, while `ctrl+c to stop` was present for the whole
# turn and absent the instant it ended (verified live, 2026.08.11-e8db854).
# This is a DELIVERY guard only - it acknowledges a submit and gates away-mode
# injection. Cursor's recorded worker state comes from its transcript fold in
# bin/fm-busy-lib.sh, never from this row.
FM_DELIVERY_CURSOR_BUSY_REGEX_DEFAULT='ctrl\+c to stop'
# agy (Antigravity CLI) renders a pinned status row while a turn runs: the
# `esc to cancel` token on the left and the model cell on the right (verified
# live, agy 1.2.0; the idle row shows `? for shortcuts` instead). The
# `Generating...` spinner word beside it is a free-floating output line and is
# deliberately not matched, so echoed worker output cannot fake an
# acknowledgement. Delivery guard only; recorded worker state comes from the
# agy-regex fold in bin/fm-busy-lib.sh.
FM_DELIVERY_AGY_BUSY_REGEX_DEFAULT='esc[[:space:]]+to[[:space:]]+cancel'
FM_DELIVERY_KIMI_BUSY_REGEX_DEFAULT='^[[:space:]]*(🌑|🌒|🌓|🌔|🌕|🌖|🌗|🌘)[[:space:]]+·[[:space:]]+'
FM_DELIVERY_BUSY_REGEX_DEFAULT='esc (to )?interrupt|Working(\.\.\.|…)|Ctrl\+c:cancel|ctrl\+c to stop|esc[[:space:]]+to[[:space:]]+cancel|esc twice to interrupt|^[[:space:]]*❭ Guide Devin while it works$'

fm_busy_lines_match() {  # [harness]
  local harness=${1:-} lines regex
  IFS= read -r -d '' lines || true
  if [ -n "${FM_BUSY_REGEX:-}" ]; then
    regex=$FM_BUSY_REGEX
  else
    case "$harness" in
      claude) regex=$FM_DELIVERY_CLAUDE_BUSY_REGEX_DEFAULT ;;
      devin) regex=$FM_DELIVERY_DEVIN_BUSY_REGEX_DEFAULT ;;
      codex) regex=$FM_DELIVERY_CODEX_BUSY_REGEX_DEFAULT ;;
      opencode) regex=$FM_DELIVERY_OPENCODE_BUSY_REGEX_DEFAULT ;;
      pi|pi-signed) regex=$FM_DELIVERY_PI_BUSY_REGEX_DEFAULT ;;
      omp) regex=$FM_DELIVERY_OMP_BUSY_REGEX_DEFAULT ;;
      dsh) regex=$FM_DELIVERY_CODEX_BUSY_REGEX_DEFAULT ;;
      grok) regex=$FM_DELIVERY_GROK_BUSY_REGEX_DEFAULT ;;
      agy) regex=$FM_DELIVERY_AGY_BUSY_REGEX_DEFAULT ;;
      kimi) regex=$FM_DELIVERY_KIMI_BUSY_REGEX_DEFAULT ;;
      cursor) regex=$FM_DELIVERY_CURSOR_BUSY_REGEX_DEFAULT ;;
      legacy-tmux) regex=$FM_DELIVERY_BUSY_REGEX_DEFAULT ;;
      '') regex="$FM_DELIVERY_BUSY_REGEX_DEFAULT|$FM_DELIVERY_OMP_BUSY_REGEX_DEFAULT" ;;
      *)
        # A supplied harness must never borrow another harness's signature.
        # Register its verified signature explicitly before classifying it busy.
        regex=
        ;;
    esac
  fi
  [ -n "$regex" ] && printf '%s' "$lines" | grep -qiE "$regex"
}

# The prompt glyphs for prompt-bearing shapes, each declared exactly once.
# See THE SAFETY RULE above; omp's glyphless box does not consume these lists.
# Newline-separated and
# consumed by `read` rather than word splitting, so `$`, `%`, and `#` stay
# literal and no entry is ever exposed to pathname expansion.
FM_COMPOSER_AGENT_PROMPT_GLYPHS=$(printf '%s\n' '❯' '›' '⟩' '→' '❭')
FM_COMPOSER_SHELL_PROMPT_GLYPHS=$(printf '%s\n' '>' '$' '%' '#')

# The ONE fleet-wide idle-placeholder set: composer text a harness renders in
# an EMPTY composer that a plain capture cannot tell from typed text. Grok's
# bordered placeholder and opencode's left-bar hint (which uses either three
# ASCII periods or U+2026 and continues with a rotating quoted suggestion,
# hence the unanchored tail). cursor-agent renders
# two, both anchored: `Plan, search, build anything` in a fresh session and
# `Add a follow-up` once a turn has completed (verified live on cursor-agent
# 2026.08.11-e8db854). Devin renders the anchored `Ask Devin to build features,
# fix bugs, or work on your code` as dim text after its `❭` glyph (verified
# live, devin 3000.11.1).
# FM_COMPOSER_IDLE_RE overrides for an unverified harness; matching is
# case-insensitive.
FM_COMPOSER_IDLE_RE_DEFAULT='^Type a message\.\.\.$|^Ask anything(\.\.\.|…)|^Plan, search, build anything$|^Add a follow-up$|^Ask Devin to build features, fix bugs, or work on your code$'

# Opencode draws a mode/model footer line INSIDE its left-bar composer
# ("Build · GPT-5.5 Fast OpenAI · high"). It is composer furniture, not typed
# text, and only the run's LAST row is ever matched against it.
FM_COMPOSER_LEFTBAR_FOOTER_RE_DEFAULT='^(Build|Plan)[[:space:]]+·[[:space:]]+'
# Claude draws its permission-mode hint on its own row directly below the
# composer (` ⏵⏵ bypass permissions on (shift+tab to cycle)`, ` ⏵⏵ accept edits
# on`, ` ⏸ plan mode on`; verified live through Herdr on claude 2.1.236). The
# leading mode marker is the whole test - the trailing wording is free text and
# is deliberately not matched - and the marker is quantifier-free so the same
# bytes match under LC_ALL=C as under a UTF-8 locale.
FM_COMPOSER_MODE_HINT_RE_DEFAULT='^[[:space:]]*(⏵|⏸)'
# omp (Oh My Pi) draws a one-row status line directly BELOW its borderless
# composer: an identity or spinner cell, then middle-dot separated model, path,
# git, and context cells. Verified live through Herdr on omp 18.1.11:
# ` π  · ◔ GPT-6-Astra · 🌳 …-workspace · ⑂ detached · ◫ 15.4%/272K ⟲ · (sub)`
# idle under the unicode preset, ` 󰵗  ·  qwen3:8b ·  … ·  36.7%/41K` under
# nerd, and ` ⠧ 11s  · …` while busy. Without this rule the bare composer's
# wrap region walks straight into that row and an idle omp pane reads
# `pending`, the false verdict that skipped the doorbell on the first live omp
# worker. A row is omp status furniture when it opens with omp's identity cell
# then a middle dot (`π` under the unicode preset, `󰵗` under nerd: the
# `icon.omp` of those omp 18.1.11 presets, never an arbitrary short token, so
# a wrapped typed row such as `fix · tests` stays composer input; the ascii
# preset's `pi` is deliberately absent because that preset's `sep.dot` is
# ` - `, so its status row never carries a middle dot and a `pi ·` alternative
# could only ever match typed text), when it opens with one of omp's spinner
# frames then an elapsed cell, or when it carries the context-usage cell after
# a middle dot. This is a furniture candidate, not authority to discard proven
# literal input: owned frame headers, bodies, and floors keep status-shaped text.
# Only unowned rows bound continuation selection; the root glyph row is exempt.
# tests/fm-composer-native-continuation.test.sh covers complete draft retention.
FM_COMPOSER_OMP_STATUS_RE_DEFAULT='^[[:space:]]*(π|󰵗)[[:space:]]+·[[:space:]]|^[[:space:]]*'"$FM_OMP_SPINNER_FRAMES_RE"'[[:space:]]+[0-9]+[smh]([[:space:]]|$)|[[:space:]]·[[:space:]].*[0-9]+(\.[0-9]+)?%/[0-9]+K'
# omp's `box` composer shape carries its status line IN the top border and
# folds the editor's last row into the bottom border (verified live through
# Herdr on omp 18.6.3; docs/verification/runtime-backends.md):
#   ╭── π > ◒ GPT-6.1-Sol 🙈 > 🌳 path > ⑂ branch > … ──╮
#   ╰─ typed text                                       ─╯
# The status opens with the same identity cell as the borderless status row,
# then a `>` (or `·`) separator. That identity is the whole proof that a
# rounded top border belongs to an omp composer; any other titled border stays
# an ambiguous box. While a turn runs, omp swaps the identity cell for one of
# its spinner frames plus the elapsed cell (`╭── ⠏ 14s > ◔ GPT-6-Astra …`,
# verified live through Herdr on omp 18.6.3, empty and typed composers alike),
# the same two-cell busy signal the status-row rule above accepts. Reading that
# border as `unknown` hid a typed line that never submitted from every busy
# caller, which is how an injected doorbell stayed in a working lane's
# composer unnoticed. The ascii preset's `pi` is left out on purpose: an
# unverified shape must read `unknown`, never `empty`.
FM_COMPOSER_OMP_BOX_TOP_RE_DEFAULT='^(π|󰵗)[[:space:]]+(>|·)[[:space:]]|^'"$FM_OMP_SPINNER_FRAMES_RE"'[[:space:]]+([0-9]+[smh])+[[:space:]]+(>|·)[[:space:]]'
# omp draws this hint, right-aligned, in the box or band's EMPTY input floor
# until a turn has completed. Its key glyphs are bright and its words dim, so a
# styled read keeps `⇧⇥` and a plain read cannot tell the whole hint from typed
# text. It is consulted only on an omp input floor, never as a fleet-wide idle
# placeholder.
FM_COMPOSER_OMP_BOX_HINT_RE_DEFAULT='^⇧⇥ to change thinking effort$'
# Pi's footer stats row opens at column 0 with the session cost when every
# token counter is zero (`$0.000 (sub) 5.4%/272k (auto)` on Pi).
# That leading `$` is a cost cell, not a dead-shell prompt, only when a digit
# follows it immediately; `$` then whitespace stays a prompt.
# Consulted only as the dead-shell exception below, never as composer content,
# so the same string typed between the separator pair still reads pending.
FM_COMPOSER_PI_STATUS_RE_DEFAULT='^\$[0-9]+(\.[0-9]+)?([[:space:]]|$)'
# Braille-pattern cells (U+2800..U+28FF) are animation furniture: codex-cli
# 0.154.0 draws an idle "starfield" of them on the row above its `›` prompt
# row, on the `›` row itself after the dim `Ask Codex to do anything`
# placeholder, and on the row below it (verified live through Herdr on
# codex-cli 0.154.0, gpt-6-astra, fast mode). The cells are truecolor greys
# whose luminance straddles FM_COMPOSER_GHOST_LUMA_MAX, so the brighter ones
# survive ghost stripping. The rule, applied by shape rather than style:
#   - an unowned row whose non-whitespace content is entirely braille cells is
#     screen furniture and bounds a bare composer's wrap region; proven literal
#     continuations retain those cells as input, like status-shaped draft rows;
#   - braille cells behind the glyph row's content are stripped before that
#     row's emptiness decision when NOTHING else follows the glyph;
#   - a row that mixes braille with any other non-whitespace text stays typed
#     content, because a human can type a braille character.
# fm_composer_strip_braille is the ONE byte-exact remover: under LC_ALL=C awk
# walks bytes and drops every UTF-8 sequence E2 A0..A3 80..BF. It is
# deliberately not a grep bracket range over the block, for the reason
# FM_OMP_SPINNER_FRAMES_RE records (GNU grep rejects a range between multibyte
# endpoints). Reads stdin, prints the line with its braille cells removed.
fm_composer_strip_braille() {
  LC_ALL=C awk '
    {
      line = $0; out = ""; n = length(line); i = 1
      while (i <= n) {
        c = substr(line, i, 1)
        if (c == "\342" && i + 2 <= n) {
          c2 = substr(line, i + 1, 1); c3 = substr(line, i + 2, 1)
          if (c2 >= "\240" && c2 <= "\243" && c3 >= "\200" && c3 <= "\277") {
            i += 3; continue
          }
        }
        out = out c; i++
      }
      print out
    }
  '
}

# The bounded row window for adapters that use tail-capture composer reads and
# for the shared inbox confirmation read. One shared policy (previously three
# per-backend variables that had drifted to 20/20/200) keeps stale scrollback
# (startup banners, old transcript boxes) out of those candidate sets. tmux
# and Herdr adapter composer reads use their visible viewports instead; Herdr
# also uses this value as the minimum Ctrl+U clear budget after a refused proof.
FM_COMPOSER_CAPTURE_LINES=${FM_COMPOSER_CAPTURE_LINES:-20}

# Pi allows a multi-line composer between its horizontal separators. Bound the
# structural candidate so two unrelated transcript rules with an arbitrarily
# large region between them can never be promoted into a composer.
FM_COMPOSER_PI_MAX_LINES=${FM_COMPOSER_PI_MAX_LINES:-8}

# Column overhang of Grok 1.0.5's titled bottom border over its aligned top
# and content rows, captured live in issue #3436's 2026-09-14 idle repro
# (see docs/verification/runtime-backends.md). Not re-verified against a live
# Grok install since; may need to change if a future Grok release renders a
# different overhang or scales it with title/model-name length.
FM_COMPOSER_GROK_TITLE_OVERHANG=3

# 0 when <content> is exactly one glyph drawn from <glyph-list>.
_fm_composer_is_prompt_glyph() {  # <content> <glyph-list>
  local content=$1 glyph
  while IFS= read -r glyph; do
    [ -n "$glyph" ] || continue
    [ "$content" = "$glyph" ] && return 0
  done <<EOF
$2
EOF
  return 1
}

# fm_composer_leading_prompt_glyph_var: set <out-varname> to the ONE prompt
# glyph <content> begins with once its leading whitespace is ignored, or to the
# empty string (returning 1) when it begins with none. Both glyph lists are
# reached here, so no caller can respell them and drift. Returning the matched
# glyph as a LITERAL string lets every caller remove it byte-exactly with
# `${v#"$glyph"}`, which is correct in every locale.
fm_composer_leading_prompt_glyph_var() {  # <out-varname> <content>
  local __fmpg_out=$1 __fmpg_text=$2 __fmpg_glyph
  __fmpg_text="${__fmpg_text#"${__fmpg_text%%[![:space:]]*}"}"
  while IFS= read -r __fmpg_glyph; do
    [ -n "$__fmpg_glyph" ] || continue
    case "$__fmpg_text" in
      "$__fmpg_glyph"*) printf -v "$__fmpg_out" '%s' "$__fmpg_glyph"; return 0 ;;
    esac
  done <<EOF
$FM_COMPOSER_AGENT_PROMPT_GLYPHS
$FM_COMPOSER_SHELL_PROMPT_GLYPHS
EOF
  printf -v "$__fmpg_out" '%s' ''
  return 1
}

# fm_composer_leading_agent_glyph_var: like the above but AGENT glyphs only.
# The bare-row shape must never be anchored by a shell glyph (dead-shell rule).
fm_composer_leading_agent_glyph_var() {  # <out-varname> <content>
  local __fmag_out=$1 __fmag_text=$2 __fmag_glyph
  __fmag_text="${__fmag_text#"${__fmag_text%%[![:space:]]*}"}"
  while IFS= read -r __fmag_glyph; do
    [ -n "$__fmag_glyph" ] || continue
    case "$__fmag_text" in
      "$__fmag_glyph"*) printf -v "$__fmag_out" '%s' "$__fmag_glyph"; return 0 ;;
    esac
  done <<EOF
$FM_COMPOSER_AGENT_PROMPT_GLYPHS
EOF
  printf -v "$__fmag_out" '%s' ''
  return 1
}

fm_composer_leading_shell_glyph_var() {  # <out-varname> <content>
  local __fmsg_out=$1 __fmsg_text=$2 __fmsg_glyph
  __fmsg_text="${__fmsg_text#"${__fmsg_text%%[![:space:]]*}"}"
  while IFS= read -r __fmsg_glyph; do
    [ -n "$__fmsg_glyph" ] || continue
    case "$__fmsg_text" in
      "$__fmsg_glyph"*) printf -v "$__fmsg_out" '%s' "$__fmsg_glyph"; return 0 ;;
    esac
  done <<EOF
$FM_COMPOSER_SHELL_PROMPT_GLYPHS
EOF
  printf -v "$__fmsg_out" '%s' ''
  return 1
}

fm_composer_idle_matches() {
  local content=$1 idle_re=$2 idle_case=$3
  [ -n "$idle_re" ] || return 1
  case "$idle_case" in
    insensitive) printf '%s' "$content" | grep -qiE "$idle_re" ;;
    *) printf '%s' "$content" | grep -qE "$idle_re" ;;
  esac
}

# fm_composer_classify_content: the single shared composer-content verdict.
#   <bordered> 1 when <content> came from a genuine agent-composer container (a
#              bordered composer box, an identity-proven separated composer, or
#              a structurally-identified left-bar row); 0 for a bare
#              agent-glyph row, where only the agent glyph itself is proof.
#   <content>  the candidate composer content, border-stripped by the caller.
#   [idle_re]  optional idle-placeholder regex; empty means no idle matching.
#              The screen classifier below passes the resolved fleet-wide idle
#              set; this parameter stays pure so a direct caller's semantics
#              cannot shift underneath it.
#   [idle_case] `sensitive` (default) or `insensitive`.
#   [plain_content] the UNSTRIPPED plain row, consulted when ghost stripping
#              emptied an unbordered row: muse's `⟩` sits at luminance ~150,
#              close enough to the ghost threshold that a raised threshold
#              strips it, and the plain row is what keeps that pane readable.
# Content and plain_content are normalized and re-trimmed on entry, so the
# verdict never depends on which whitespace alphabet the calling adapter
# trimmed with.
fm_composer_classify_content() {  # <bordered> <content> [idle_re] [idle_case] [plain_content] [placeholder-position] [styled]
  local bordered=$1 idle_re=${3:-} idle_case=${4:-sensitive} content plain_content glyph=''
  local placeholder_position=${6:-0} styled=${7:-1} idle_collision=0
  content=$2
  fm_composer_normalize_trim_var content
  plain_content=${5:-$2}
  fm_composer_normalize_trim_var plain_content
  if [ "$bordered" != 1 ] && [ -z "$content" ] && [ -n "$plain_content" ]; then
    if _fm_composer_is_prompt_glyph "$plain_content" "$FM_COMPOSER_AGENT_PROMPT_GLYPHS"; then
      printf 'empty'; return 0
    fi
    printf 'unknown'; return 0
  fi
  if _fm_composer_is_prompt_glyph "$content" "$FM_COMPOSER_AGENT_PROMPT_GLYPHS"; then
    printf 'empty'; return 0
  fi
  if _fm_composer_is_prompt_glyph "$content" "$FM_COMPOSER_SHELL_PROMPT_GLYPHS"; then
    if [ "$bordered" = 1 ]; then printf 'empty'; else printf 'unknown'; fi
    return 0
  fi
  [ -n "$content" ] || { printf 'empty'; return 0; }
  fm_composer_idle_matches "$content" "$idle_re" "$idle_case" && idle_collision=1
  if fm_composer_leading_prompt_glyph_var glyph "$content"; then
    content=${content#*"$glyph"}
  fi
  fm_composer_normalize_trim_var content
  [ -n "$content" ] || { printf 'empty'; return 0; }
  fm_composer_idle_matches "$content" "$idle_re" "$idle_case" && idle_collision=1
  # Ghost stripping can leave a REMNANT of an idle placeholder rather than
  # emptying it, because a terminal draws the cell under its cursor in reverse
  # video (SGR 7) - neither dim/faint nor a dark foreground, so that one
  # character survives a stripper built for the other two. cursor-agent renders
  # exactly this shape: a dim `Plan, search, build anything` whose first
  # character is reverse-video, leaving a lone `P` (verified live on
  # cursor-agent 2026.08.11-e8db854). Judging that remnant on its own reads
  # `pending` on a genuinely idle pane.
  # The plain row is the styling-independent signal, so consult it here. This
  # stays safe in the false-EMPTY direction because it demands the remnant be a
  # PROPER, strictly shorter substring of a plain row that matches a full
  # anchored placeholder: real typed text is uniformly bright, so stripping
  # leaves it EQUAL to the plain row and it falls through to `pending` below.
  # Typing a strict substring of a placeholder is equally safe - the plain row
  # is then that substring, which the anchored placeholder pattern cannot match.
  if [ "$idle_collision" != 1 ] && [ "$styled" = 1 ] && [ -n "$plain_content" ]; then
    local plain_body=$plain_content plain_glyph=''
    if fm_composer_leading_prompt_glyph_var plain_glyph "$plain_body"; then
      plain_body=${plain_body#*"$plain_glyph"}
    fi
    fm_composer_normalize_trim_var plain_body
    if [ "${#content}" -lt "${#plain_body}" ] \
       && fm_composer_idle_matches "$plain_body" "$idle_re" "$idle_case"; then
      case "$plain_body" in
        *"$content"*) printf 'empty'; return 0 ;;
      esac
    fi
  fi
  if [ "$idle_collision" = 1 ]; then
    if [ "$placeholder_position" = 1 ] && [ "$bordered" = 1 ] && [ "$styled" != 1 ]; then
      printf 'empty'; return 0
    fi
    if [ "$styled" != 1 ]; then
      printf 'unknown'; return 0
    fi
  fi
  printf 'pending'; return 0
}

# --- The screen classifier ---------------------------------------------------
#
# fm_composer_classify_screen <caps> <screen> [cursor_row] [identity]
#   <caps>       newline-separated key=value capability facts (see header).
#   <screen>     the captured screen: ANSI-preserving when styled=1, plain
#                otherwise.
#   [cursor_row] zero-based row index of the cursor within <screen>, only
#                meaningful when caps carry cursor=1.
#   [identity]   "<agent>\t<status>" from the backend's native identity probe,
#                or `probe-absent` when the probe found no live identity; only
#                meaningful when caps carry identity=1.
# Prints exactly one verdict: empty | pending | pending-unproven | unknown | unknown-draft,
# or the internal sentinel `need-identity` when caps declare identity=1, no
# identity result was supplied, and the verdict depends on it. Adapters answer
# `need-identity` by running their identity probe once and re-calling with
# either its result or `probe-absent`; the sentinel never escapes an adapter.
# `unknown-draft` refuses positive composer proof while identifying input risk
# in literal continuations or selected ambiguous input. Ordinary `unknown`
# carries no such draft attribution. Neither verdict proves emptiness.
# fm-task-inbox-lib.sh owns their distinct advisory doorbell treatment.
# Identity stays a lazy second pass so the common non-pi read never pays for
# the probe.
#
# Consumers that can overwrite input or confirm delivery must accept only the
# exact positive proof they require (`empty`), so unrecognized future verdicts
# fail safe by default.

# _fm_composer_pi_separator_row: a solid pi separator - nothing but `─`, at
# least 8 columns wide. The width floor is a literal substring test so it is
# byte-exact in every locale.
_fm_composer_pi_separator_row() {  # <trimmed-row>
  local row=$1
  [ -n "$row" ] || return 1
  [ -z "${row//─/}" ] || return 1
  case "$row" in
    *────────*) return 0 ;;
  esac
  return 1
}

# Native omp's default band has no corners. Require its model/path/branch
# structure AND the usage meters before admitting its adjacent input floor.
_fm_composer_omp_band_header() {  # <trimmed-row>
  [[ "$1" =~ ^π\ \>\ .+\ \>\ (📁|🌳)\ .+\ \>\ ⑂\ .+\ ▶(─)*[0-9]+(\.[0-9]+)?%((─)*╎(─)*)?┃(─)*[0-9]+(\.[0-9]+)?[KMGT]?(─)*$ ]]
}

# _fm_composer_titled_rule_row: 0 when the trimmed row is a `─` rule that
# carries a TITLE, the shape claude 2.x draws as its composer's top border once
# the session has a name (`--name`, `/rename`, a hook-supplied or generated
# session title): `──────── <title> ─`. The rule must open with a solid run of
# at least 8 `─`, close with a `─` run, and hold its title set apart by spaces
# with no structural edge glyph inside. A row that is not exactly that shape
# stays an ordinary row; accepting an opener alone does not prove a composer.
_fm_composer_titled_rule_row() {  # <trimmed-row>
  local row=$1 inner lead=0
  # Literal prefix/suffix removal only: `${v#?}` and bracket classes cut single
  # BYTES under LC_ALL=C, so a multibyte title character could be mistaken for
  # part of the rule.
  inner=$row
  while :; do
    case "$inner" in
      ─*) inner=${inner#─}; lead=$((lead + 1)) ;;
      *) break ;;
    esac
  done
  [ "$lead" -ge 8 ] || return 1
  case "$inner" in
    *─) ;;
    *) return 1 ;;
  esac
  while :; do
    case "$inner" in
      *─) inner=${inner%─} ;;
      *) break ;;
    esac
  done
  case "$inner" in
    ' '*[![:space:]]*' ') ;;
    *) return 1 ;;
  esac
  case "$inner" in
    *│*|*┃*|*║*|*╭*|*╮*|*┌*|*┐*|*╔*|*╗*|*┏*|*┓*|*╰*|*╯*|*└*|*┘*|*╚*|*╝*|*┗*|*┛*|*═*|*━*) return 1 ;;
  esac
  return 0
}

# Row-scan results are returned through FM_COMPOSER_SCAN_* globals (bash 3.2
# has no nameref); they are internal to this owner.
_fm_composer_scan_screen() {  # <plain-screen> <cursor-or-empty> [extract-wrap]
  local pane=$1 cy=${2:-}
  _FM_COMPOSER_ROWS_LOADED=0
  local line indent left_stripped trimmed kind family side_family
  local top_inner top_spaces='' geometry_check=0 geometry_ambiguous=0
  local content_inner content_spaces bottom_inner bottom_spaces glyph
  local current_indent='' current_family='' row=0 top=-1 valid=0 content_rows=0
  local top_omp=0 omp_indent_ok=1
  # Complete-box results: the box containing the cursor (cursor mode) or the
  # bottom-most complete box (no cursor).
  FM_COMPOSER_SCAN_BOX_TOP=-1
  FM_COMPOSER_SCAN_BOX_BOTTOM=-1
  FM_COMPOSER_SCAN_BOX_AMBIG=0
  FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM=-1
  FM_COMPOSER_SCAN_OMPBOX_TOP=-1
  FM_COMPOSER_SCAN_OMPBOX_BOTTOM=-1
  FM_COMPOSER_SCAN_UNSAFE=0
  FM_COMPOSER_SCAN_CURSOR_EDGE=0
  FM_COMPOSER_SCAN_BARE_ROW=-1
  FM_COMPOSER_SCAN_SHELL_ROW=-1
  FM_COMPOSER_SCAN_LEFTBAR_START=-1
  FM_COMPOSER_SCAN_LEFTBAR_END=-1
  FM_COMPOSER_SCAN_PI_PAIR_FOUND=0
  FM_COMPOSER_SCAN_PI_PAIR_VALID=0
  FM_COMPOSER_SCAN_PI_PAIR_AMBIG=0
  FM_COMPOSER_SCAN_PI_PAIR_TITLE_ONLY=0
  FM_COMPOSER_SCAN_PI_NATIVE_DRAFT_RISK=0
  FM_COMPOSER_SCAN_PI_CURSOR_AMBIG=0
  FM_COMPOSER_SCAN_PI_OPEN=-1
  FM_COMPOSER_SCAN_PI_CLOSE=-1
  FM_COMPOSER_SCAN_PI_LAST_SEPARATOR=-1
  # The glyph PROOF of each envelope distinguishes a composer container from
  # a decorative banner. Box and left-bar proofs remove container sides;
  # rule-pair proofs inspect trimmed interior rows without stripping literal
  # side characters. Record the first proving row and glyph on this scan so
  # the footer zone never re-reads the screen.
  FM_COMPOSER_SCAN_BOX_GLYPH_ROW=-1
  FM_COMPOSER_SCAN_BOX_GLYPH=
  FM_COMPOSER_SCAN_PI_GLYPH_ROW=-1
  FM_COMPOSER_SCAN_PI_GLYPH=
  FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW=-1
  FM_COMPOSER_SCAN_LEFTBAR_GLYPH=
  local leftbar_start=-1 pi_open=-1 pi_lines=0 pi_max pi_open_titled=0 pi_open_titled_spaces='' pi_open_indent='' pi_ambiguous=0 pi_title_only=0
  local probe row_glyph row_glyph_row
  local box_glyph_row=-1 box_glyph='' pi_glyph_row=-1 pi_glyph=''
  FM_COMPOSER_SCAN_BOX_OMP=0
  FM_COMPOSER_SCAN_BOX_DSH=0
  local box_omp=0 box_dsh=0 pi_native_draft_risk=0
  local band_top=-1 band_floor=-1 band_indent='' band_continuation=0 band_gap=0
  local bare_line bare_indent literal_line literal_indent literal_row literal_rows
  local literal_last literal_gap
  FM_COMPOSER_SCAN_BARE_LITERAL_ROWS='|'
  FM_COMPOSER_SCAN_BARE_AMBIG_FIRST=-1
  FM_COMPOSER_SCAN_BARE_AMBIG_LAST=-1
  local literal_owned=0
  pi_max=$FM_COMPOSER_PI_MAX_LINES
  case "$pi_max" in ''|*[!0-9]*|0) pi_max=8 ;; esac
  while IFS= read -r line; do
    indent=${line%%[![:space:]]*}
    left_stripped="${line#"${line%%[![:space:]]*}"}"
    trimmed=$left_stripped
    fm_composer_normalize_trim_var trimmed
    # Native band continuations have an exact input gutter, not side borders.
    # Keep all their bytes literal, including pasted headers, floors and rules.
    # Recording them in the shared literal set also preserves Pi containment.
    band_continuation=0
    if [ "$band_top" -ge 0 ]; then
      case "$line" in "$band_indent   "*) band_continuation=1 ;; esac
      if [ "$band_continuation" = 1 ]; then
        if [ "$band_gap" = 1 ] \
           && { [ -z "$cy" ] || [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -lt 0 ] \
                || [ "$cy" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
                || [ "$cy" -gt "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; }; then
          FM_COMPOSER_SCAN_BARE_AMBIG_FIRST=$band_floor
          FM_COMPOSER_SCAN_BARE_AMBIG_LAST=$row
        fi
        FM_COMPOSER_SCAN_BARE_LITERAL_ROWS="${FM_COMPOSER_SCAN_BARE_LITERAL_ROWS}${row}|"
        if [ -z "$cy" ] || { [ "$cy" -ge "$band_floor" ] && [ "$cy" -le "$row" ]; }; then
          FM_COMPOSER_SCAN_BOX_TOP=$band_top
          FM_COMPOSER_SCAN_BOX_BOTTOM=$row
          FM_COMPOSER_SCAN_BOX_AMBIG=0
          FM_COMPOSER_SCAN_BOX_GLYPH_ROW=-1
          FM_COMPOSER_SCAN_BOX_GLYPH=
          FM_COMPOSER_SCAN_BOX_OMP=2
        fi
        if [ "$pi_open" -ge 0 ]; then pi_lines=$((pi_lines + 1)); fi
        row=$((row + 1))
        continue
      fi
      if [ -z "$trimmed" ]; then
        band_gap=1
      else
        case "$indent" in
          "$band_indent "*)
            if [ -z "$cy" ] || [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -lt 0 ] \
               || [ "$cy" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
               || [ "$cy" -gt "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; then
              FM_COMPOSER_SCAN_BARE_AMBIG_FIRST=$band_floor
              FM_COMPOSER_SCAN_BARE_AMBIG_LAST=$row
            fi
            ;;
        esac
        band_top=-1
      fi
    fi
    if [ "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" -ge 0 ] \
       && [ "$row" -eq "$((FM_COMPOSER_SCAN_BARE_AMBIG_LAST + 1))" ]; then
      _fm_composer_screen_row_var bare_line "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" "$pane"
      bare_indent=${bare_line%%[![:space:]]*}
      case "${bare_line#"$bare_indent"}" in
        '❯'|'❯ '*)
          case "$indent" in
            "$bare_indent  "*)
              if ! fm_composer_row_has_edge "$trimmed" \
                 && ! _fm_composer_row_is_omp_status "$trimmed" \
                 && ! _fm_composer_row_is_braille_furniture "$trimmed"; then
                FM_COMPOSER_SCAN_BARE_AMBIG_LAST=$row
              fi
              ;;
          esac
          ;;
        '╰─'|'╰─ '*)
          if [ -n "$indent" ] && [ -n "$trimmed" ]; then
            case "$indent" in "$bare_indent"*) FM_COMPOSER_SCAN_BARE_AMBIG_LAST=$row ;; esac
          fi
          ;;
      esac
    fi
    if [ "$FM_COMPOSER_SCAN_BARE_ROW" -ge 0 ] \
       && [ "$row" -gt "$FM_COMPOSER_SCAN_BARE_ROW" ] \
       && { fm_composer_leading_shell_glyph_var glyph "$trimmed" \
            || fm_composer_leading_agent_glyph_var glyph "$trimmed"; }; then
      _fm_composer_screen_row_var bare_line "$FM_COMPOSER_SCAN_BARE_ROW" "$pane"
      bare_indent=${bare_line%%[![:space:]]*}
      case "${bare_line#"$bare_indent"}" in
        '❯'|'❯ '*)
          case "$indent" in
            "$bare_indent  "*)
              if _fm_composer_wrap_region_ok "$pane" "$FM_COMPOSER_SCAN_BARE_ROW" "$((row - 1))"; then
                FM_COMPOSER_SCAN_BARE_LITERAL_ROWS="${FM_COMPOSER_SCAN_BARE_LITERAL_ROWS}${row}|"
              elif _fm_composer_wrap_region_ok "$pane" "$FM_COMPOSER_SCAN_BARE_ROW" "$row" 1; then
                if [ -z "$cy" ] || [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -lt 0 ] \
                   || [ "$cy" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
                   || [ "$cy" -gt "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; then
                  FM_COMPOSER_SCAN_BARE_AMBIG_FIRST=$FM_COMPOSER_SCAN_BARE_ROW
                  FM_COMPOSER_SCAN_BARE_AMBIG_LAST=$row
                fi
              fi
              ;;
            "$bare_indent "*)
              if fm_composer_leading_agent_glyph_var glyph "$trimmed" \
                 && [ "$trimmed" != "$glyph" ] \
                 && _fm_composer_wrap_region_ok "$pane" "$FM_COMPOSER_SCAN_BARE_ROW" "$((row - 1))" 1 \
                 && { [ -z "$cy" ] || [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -lt 0 ] \
                      || [ "$cy" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
                      || [ "$cy" -gt "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; }; then
                FM_COMPOSER_SCAN_BARE_AMBIG_FIRST=$FM_COMPOSER_SCAN_BARE_ROW
                FM_COMPOSER_SCAN_BARE_AMBIG_LAST=$row
              fi
              ;;
          esac
          ;;
      esac
    fi
    kind=
    family=
    case "$trimmed" in
      '╭'*'╮') kind=top; family=rounded ;;
      '┌'*'┐') kind=top; family=light ;;
      '╔'*'╗') kind=top; family=double ;;
      '┏'*'┓') kind=top; family=heavy ;;
      '╰'*'╯') kind=bottom; family=rounded ;;
      '└'*'┘') kind=bottom; family=light ;;
      '╚'*'╝') kind=bottom; family=double ;;
      '┗'*'┛') kind=bottom; family=heavy ;;
      '+'*'+') kind=ascii; family=ascii ;;
    esac
    if [ -z "$kind" ] && _fm_composer_omp_band_header "$trimmed"; then
      kind=top
      family='omp-band'
    fi
    if [ "$current_family" = omp-band ] && [ "$row" -eq "$((top + 1))" ]; then
      case "$trimmed" in '╰─'|'╰─ '*) kind=bottom; family='omp-band' ;; esac
    fi
    if [ "$kind" = top ] && { [ "$family" = omp-band ] || _fm_composer_top_is_omp_box "$trimmed"; } \
       && [ "$FM_COMPOSER_SCAN_BARE_ROW" -ge 0 ]; then
      _fm_composer_screen_row_var bare_line "$FM_COMPOSER_SCAN_BARE_ROW" "$pane"
      bare_indent=${bare_line%%[![:space:]]*}
      literal_owned=0
      if [ "${#indent}" -gt "${#bare_indent}" ]; then
        if _fm_composer_wrap_region_ok "$pane" "$FM_COMPOSER_SCAN_BARE_ROW" "$((row - 1))"; then
          literal_owned=1
        elif _fm_composer_wrap_region_ok "$pane" "$FM_COMPOSER_SCAN_BARE_ROW" "$((row - 1))" 1; then
          literal_owned=2
        fi
      fi
      if [ "$family" = omp-band ] && [ "$literal_owned" -gt 0 ]; then
        case "$indent" in
          "$bare_indent   "*) ;;
          "$bare_indent "*) literal_owned=2 ;;
          *) literal_owned=0 ;;
        esac
      fi
      if [ "$literal_owned" -gt 0 ]; then
        literal_row=$((row + 1))
        literal_rows="${row}|"
        if [ "$family" = omp-band ]; then
          _fm_composer_screen_row_var literal_line "$literal_row" "$pane"
          literal_indent=${literal_line%%[![:space:]]*}
          fm_composer_normalize_trim_var literal_line
          if [ "$indent" = "$literal_indent " ] \
             || { [ "$literal_owned" = 2 ] && [ "$indent" = "$literal_indent" ]; }; then
            case "$literal_line" in
              '╰─'|'╰─ '*)
                literal_rows="${literal_rows}${literal_row}|"
                literal_last=$literal_row
                literal_row=-1
                literal_gap=0
                while IFS= read -r literal_line; do
                  literal_row=$((literal_row + 1))
                  [ "$literal_row" -gt "$literal_last" ] || continue
                  case "$literal_line" in
                    "$literal_indent   "*)
                      literal_rows="${literal_rows}${literal_row}|"
                      literal_last=$literal_row
                      [ "$literal_gap" = 0 ] || literal_owned=2
                      ;;
                    *)
                      probe=$literal_line
                      fm_composer_normalize_trim_var probe
                      if [ -z "$probe" ]; then
                        literal_gap=1
                        continue
                      fi
                      case "$literal_line" in
                        "$literal_indent "*)
                          literal_owned=2
                          literal_last=$literal_row
                          ;;
                        "$literal_indent"*)
                          if [ "$literal_owned" = 2 ] && [ -n "$literal_indent" ]; then
                            literal_last=$literal_row
                          fi
                          ;;
                      esac
                      break
                      ;;
                  esac
                done <<EOF
$pane
EOF
                literal_row=$literal_last
                if [ "$literal_owned" = 1 ]; then
                  FM_COMPOSER_SCAN_BARE_LITERAL_ROWS="${FM_COMPOSER_SCAN_BARE_LITERAL_ROWS}${literal_rows}"
                elif [ -z "$cy" ] || [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -lt 0 ] \
                     || [ "$cy" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
                     || [ "$cy" -gt "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; then
                  FM_COMPOSER_SCAN_BARE_AMBIG_FIRST=$FM_COMPOSER_SCAN_BARE_ROW
                  FM_COMPOSER_SCAN_BARE_AMBIG_LAST=$literal_row
                fi
                ;;
            esac
          fi
        else
        while :; do
          _fm_composer_screen_row_var literal_line "$literal_row" "$pane"
          literal_indent=${literal_line%%[![:space:]]*}
          [ "$literal_indent" = "$indent" ] || break
          fm_composer_normalize_trim_var literal_line
          literal_rows="${literal_rows}${literal_row}|"
          case "$literal_line" in
            '│'*'│') literal_row=$((literal_row + 1)) ;;
            '╰─'*'╯')
              _fm_composer_omp_box_last_row "$literal_line" || break
              if [ "$literal_owned" = 1 ]; then
                FM_COMPOSER_SCAN_BARE_LITERAL_ROWS="${FM_COMPOSER_SCAN_BARE_LITERAL_ROWS}${literal_rows}"
              elif [ -z "$cy" ] || [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -lt 0 ] \
                   || [ "$cy" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
                   || [ "$cy" -gt "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; then
                FM_COMPOSER_SCAN_BARE_AMBIG_FIRST=$FM_COMPOSER_SCAN_BARE_ROW
                FM_COMPOSER_SCAN_BARE_AMBIG_LAST=$literal_row
              fi
              break
              ;;
            *) break ;;
          esac
        done
        fi
      fi
    fi
    if _fm_composer_row_is_bare_literal "$row" \
       || { [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -ge 0 ] \
            && [ "$row" -ge "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
            && [ "$row" -le "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; }; then
      if [ "$pi_open" -ge 0 ]; then pi_lines=$((pi_lines + 1)); fi
      row=$((row + 1))
      continue
    fi
    # Box and left-bar glyph proof after removing container sides. Rule pairs
    # use their own unstripped interior-row proof below, so pasted side borders
    # cannot manufacture a prompt glyph. A box border row carries no proof.
    row_glyph=''
    row_glyph_row=-1
    if [ -z "$kind" ]; then
      probe=$trimmed
      case "$probe" in
        '│'*'│') probe=${probe#│}; probe=${probe%│} ;;
        '⌸'*'⛶') probe=${probe#⌸}; probe=${probe%⛶} ;;
        '┃'*'┃') probe=${probe#┃}; probe=${probe%┃} ;;
        '║'*'║') probe=${probe#║}; probe=${probe%║} ;;
        '|'*'|') probe=${probe#|}; probe=${probe%|} ;;
        '┃'*) probe=${probe#┃} ;;
      esac
      fm_composer_normalize_trim_var probe
      if fm_composer_leading_agent_glyph_var glyph "$probe"; then
        row_glyph=$glyph
        row_glyph_row=$row
      fi
    fi
    # Pi separator rows: a solid `─` rule at least 8 columns wide. A separator
    # closes the preceding candidate and immediately opens the next, so an
    # earlier transcript rule can never outrank the live bottom composer pair.
    if _fm_composer_pi_separator_row "$trimmed"; then
      if [ "$indent" != "$pi_open_indent" ] && [ "$pi_glyph_row" -ge 0 ]; then
        pi_ambiguous=1
        if [ -n "$cy" ] && [ "$cy" -ge "$pi_glyph_row" ] && [ "$cy" -le "$row" ]; then
          FM_COMPOSER_SCAN_PI_CURSOR_AMBIG=1
        fi
      fi
      if [ "$pi_glyph_row" -ge 0 ] \
         && [ "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" -ge 0 ] \
         && [ "$pi_glyph" = "$FM_COMPOSER_SCAN_PI_GLYPH" ] \
         && [ "$pi_open" -eq "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
        pi_ambiguous=1
        FM_COMPOSER_SCAN_PI_PAIR_AMBIG=1
        if [ -n "$cy" ] && [ "$cy" -ge "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" ] \
           && [ "$cy" -le "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
          FM_COMPOSER_SCAN_PI_CURSOR_AMBIG=1
        fi
      fi
      FM_COMPOSER_SCAN_PI_LAST_SEPARATOR=$row
      # A pair opened by a TITLED rule (claude draws its session title in the
      # composer's top border) is proven only by the agent glyph row inside it:
      # the title makes the opener look like transcript text, so without that
      # glyph the pair is not recorded and the rule below stays unproven.
      if [ "$pi_open" -ge 0 ] \
         && { [ "$pi_open_titled" = 0 ] || [ "$pi_glyph_row" -ge 0 ]; } \
         && { [ -z "$cy" ] \
              || [ "$FM_COMPOSER_SCAN_PI_OPEN" -ge "$cy" ] \
              || [ "$FM_COMPOSER_SCAN_PI_CLOSE" -le "$cy" ]; }; then
        if [ "$pi_open_titled" = 1 ] && [ "${trimmed//─/ }" != "$pi_open_titled_spaces" ]; then
          [ "$pi_ambiguous" = 1 ] || pi_title_only=1
          pi_ambiguous=1
        fi
        FM_COMPOSER_SCAN_PI_PAIR_FOUND=1
        FM_COMPOSER_SCAN_PI_OPEN=$pi_open
        FM_COMPOSER_SCAN_PI_CLOSE=$row
        FM_COMPOSER_SCAN_PI_PAIR_AMBIG=$pi_ambiguous
        FM_COMPOSER_SCAN_PI_PAIR_TITLE_ONLY=$pi_title_only
        FM_COMPOSER_SCAN_PI_NATIVE_DRAFT_RISK=$pi_native_draft_risk
        if [ "$pi_lines" -le "$pi_max" ]; then
          FM_COMPOSER_SCAN_PI_PAIR_VALID=1
        else
          FM_COMPOSER_SCAN_PI_PAIR_VALID=0
        fi
        FM_COMPOSER_SCAN_PI_GLYPH_ROW=$pi_glyph_row
        FM_COMPOSER_SCAN_PI_GLYPH=$pi_glyph
        if [ "$FM_COMPOSER_SCAN_BOX_OMP" != 0 ] \
           && [ "$pi_open" -lt "$FM_COMPOSER_SCAN_BOX_TOP" ] \
           && [ "$FM_COMPOSER_SCAN_BOX_BOTTOM" -lt "$row" ]; then
          FM_COMPOSER_SCAN_BOX_TOP=-1
          FM_COMPOSER_SCAN_BOX_BOTTOM=-1
          FM_COMPOSER_SCAN_BOX_AMBIG=0
          FM_COMPOSER_SCAN_BOX_GLYPH_ROW=-1
          FM_COMPOSER_SCAN_BOX_GLYPH=
          FM_COMPOSER_SCAN_BOX_OMP=0
        fi
        if [ "$FM_COMPOSER_SCAN_OMPBOX_TOP" -gt "$pi_open" ] \
           && [ "$FM_COMPOSER_SCAN_OMPBOX_BOTTOM" -lt "$row" ]; then
          FM_COMPOSER_SCAN_OMPBOX_TOP=-1
          FM_COMPOSER_SCAN_OMPBOX_BOTTOM=-1
        fi
      fi
      pi_open=$row
      pi_open_indent=$indent
      pi_open_titled=0
      pi_ambiguous=0
      pi_title_only=0
      pi_lines=0
      pi_native_draft_risk=0
      pi_glyph_row=-1
      pi_glyph=''
    elif _fm_composer_titled_rule_row "$trimmed"; then
      pi_ambiguous=0
      pi_title_only=0
      # Carry draft ambiguity, not glyphs after a recorded pair's closer.
      if [ "$pi_glyph_row" -ge 0 ] && [ "$pi_open" -ne "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
        pi_ambiguous=1
        if [ -n "$cy" ] && [ "$cy" -ge "$pi_glyph_row" ] && [ "$cy" -le "$row" ]; then
          FM_COMPOSER_SCAN_PI_CURSOR_AMBIG=1
        fi
      fi
      # A titled rule only OPENS a pair; it never closes one, so a titled
      # transcript row can never end a composer region.
      FM_COMPOSER_SCAN_PI_LAST_SEPARATOR=$row
      pi_open=$row
      pi_open_indent=$indent
      pi_open_titled=1
      # The titled rule proves its composer only when it spans exactly the
      # columns of the rule that closes the pair. Width is compared as
      # canonical space strings, never `${#row}`, which counts characters under
      # UTF-8 and bytes under LC_ALL=C (issue #1988). The title is ASCII
      # printable only: any other glyph leaves residue, so the sentinel never
      # equals a closing rule's spaces and the pair stays unproven.
      pi_open_titled_spaces=${trimmed//─/ }
      pi_open_titled_spaces=$(printf '%s' "$pi_open_titled_spaces" | LC_ALL=C sed 's/[!-~]/ /g')
      case "$pi_open_titled_spaces" in
        *[![:space:]]*) pi_open_titled_spaces='!' ;;
      esac
      pi_lines=0
      pi_native_draft_risk=0
      pi_glyph_row=-1
      pi_glyph=''
    else
      if [ "$pi_open" -ge 0 ]; then
        pi_lines=$((pi_lines + 1))
        if [ "$pi_glyph_row" -lt 0 ] && fm_composer_leading_agent_glyph_var glyph "$trimmed"; then
          pi_glyph_row=$row
          pi_glyph=$glyph
        fi
      fi
    fi
    # Left-bar rows (opencode): a heavy left bar `┃` opening the row with no
    # closing side border. A `┃…┃` row is a bordered box row, not a left bar.
    case "$trimmed" in
      '┃'*'┃') leftbar_start=-1 ;;
      '┃'*)
        if [ "$leftbar_start" -lt 0 ]; then
          leftbar_start=$row
          FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW=-1
          FM_COMPOSER_SCAN_LEFTBAR_GLYPH=
        fi
        FM_COMPOSER_SCAN_LEFTBAR_START=$leftbar_start
        FM_COMPOSER_SCAN_LEFTBAR_END=$row
        if [ "$FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW" -lt 0 ] && [ "$row_glyph_row" -ge 0 ]; then
          FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW=$row_glyph_row
          FM_COMPOSER_SCAN_LEFTBAR_GLYPH=$row_glyph
        fi
        ;;
      *) leftbar_start=-1 ;;
    esac
    # Bare agent-glyph rows: the glyph itself is the container proof. Bare
    # shell glyphs are deliberately not candidates (dead-shell rule). Keep
    # lower shell prompts as staleness evidence for cursorless selection.
    # Pi's cost footer can open with `$0.000`; that is furniture, not a prompt.
    if [ "$top" -lt 0 ] && fm_composer_leading_shell_glyph_var glyph "$trimmed" \
       && ! _fm_composer_row_is_pi_status "$trimmed"; then
      FM_COMPOSER_SCAN_SHELL_ROW=$row
    elif fm_composer_leading_agent_glyph_var glyph "$trimmed"; then
      FM_COMPOSER_SCAN_BARE_ROW=$row
    fi
    if [ -n "$cy" ] && [ "$row" -eq "$cy" ] && fm_composer_row_has_edge "$trimmed"; then
      FM_COMPOSER_SCAN_CURSOR_EDGE=1
    fi
    # Complete-box state machine (all border families, geometry, ambiguity).
    if [ "$kind" = top ] || { [ "$kind" = ascii ] && [ "$top" -lt 0 ]; }; then
      if [ -n "$cy" ] && [ "$top" -ge 0 ] && [ "$top" -lt "$cy" ] && [ "$cy" -le "$row" ]; then
        FM_COMPOSER_SCAN_UNSAFE=1
      fi
      top=$row
      FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM=$row
      current_family=$family
      current_indent=$indent
      valid=1
      content_rows=0
      box_glyph_row=-1
      box_glyph=''
      box_omp=0
      box_dsh=0
      [ "$family" != omp-band ] || box_omp=2
      geometry_ambiguous=0
      geometry_check=1
      top_omp=0
      omp_indent_ok=1
      if [ "$family" = rounded ] && _fm_composer_top_is_omp_box "$trimmed"; then
        top_omp=1
      fi
      top_inner=$trimmed
      case "$family" in
        rounded) top_inner=${top_inner#╭}; top_inner=${top_inner%╮}; top_spaces=${top_inner//─/ } ;;
        light) top_inner=${top_inner#┌}; top_inner=${top_inner%┐}; top_spaces=${top_inner//─/ } ;;
        double) top_inner=${top_inner#╔}; top_inner=${top_inner%╗}; top_spaces=${top_inner//═/ } ;;
        heavy) top_inner=${top_inner#┏}; top_inner=${top_inner%┓}; top_spaces=${top_inner//━/ } ;;
        ascii) top_inner=${top_inner#+}; top_inner=${top_inner%+}; top_spaces=${top_inner//-/ } ;;
        omp-band) top_spaces=; geometry_check=0 ;;
      esac
      if [ "$box_omp" = 0 ]; then
        case "$top_spaces" in
          *[![:space:]]*) geometry_check=0; geometry_ambiguous=1 ;;
        esac
      fi
    elif [ "$top_omp" = 1 ] && [ "$kind" = bottom ] && [ "$top" -ge 0 ] \
         && [ "$family" = rounded ] && [ "$valid" = 1 ] && [ "$omp_indent_ok" = 1 ] \
         && [ "$indent" = "$current_indent" ] && _fm_composer_omp_box_last_row "$trimmed"; then
      # omp's box shape: the status-bearing top border proves the container and
      # the closing `╰─ … ─╯` row IS the editor's last row (never a bare rule),
      # so the box is complete with zero side-bordered rows above it.
      if [ "$pi_open" -ge 0 ] && [ "$top" -gt "$pi_open" ]; then
        pi_native_draft_risk=1
      fi
      if [ -z "$cy" ] || { [ "$top" -lt "$cy" ] && [ "$cy" -le "$row" ]; }; then
        FM_COMPOSER_SCAN_OMPBOX_TOP=$top
        FM_COMPOSER_SCAN_OMPBOX_BOTTOM=$row
      fi
      FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM=-1
      top=-1
      current_family=
      current_indent=
      valid=0
      content_rows=0
      top_omp=0
    elif [ "$kind" = bottom ] || { [ "$kind" = ascii ] && [ "$top" -ge 0 ]; }; then
      if [ "$top" -ge 0 ] && [ "$family" = "$current_family" ] && [ "$top_omp" = 0 ] \
         && [ "$valid" = 1 ] && { [ "$content_rows" -gt 0 ] || [ "$box_omp" != 0 ]; }; then
        if [ "$current_family" = omp-band ]; then
          if [ "$current_indent" != "$indent " ]; then
            geometry_ambiguous=1
            if [ -z "$cy" ] || [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -lt 0 ] \
               || [ "$cy" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
               || [ "$cy" -gt "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; then
              FM_COMPOSER_SCAN_BARE_AMBIG_FIRST=$row
              FM_COMPOSER_SCAN_BARE_AMBIG_LAST=$row
            fi
          else
            band_top=$top
            band_floor=$row
            band_indent=$indent
            band_gap=0
          fi
        else
          [ "$indent" = "$current_indent" ] || geometry_ambiguous=1
        fi
        if [ "$geometry_check" = 1 ]; then
          bottom_inner=$trimmed
          case "$family" in
            rounded) bottom_inner=${bottom_inner#╰}; bottom_inner=${bottom_inner%╯}; bottom_spaces=${bottom_inner//─/ } ;;
            light) bottom_inner=${bottom_inner#└}; bottom_inner=${bottom_inner%┘}; bottom_spaces=${bottom_inner//─/ } ;;
            double) bottom_inner=${bottom_inner#╚}; bottom_inner=${bottom_inner%╝}; bottom_spaces=${bottom_inner//═/ } ;;
            heavy) bottom_inner=${bottom_inner#┗}; bottom_inner=${bottom_inner%┛}; bottom_spaces=${bottom_inner//━/ } ;;
            ascii) bottom_inner=${bottom_inner#+}; bottom_inner=${bottom_inner%+}; bottom_spaces=${bottom_inner//-/ } ;;
          esac
          if [ "$bottom_spaces" != "$top_spaces" ]; then
            # A TITLED bottom border (grok writes its model name there) is
            # tolerated when the inner still starts and ends with the family's
            # own rule glyph: the corners, family, indent, and every content
            # row's geometry were already proven. Anything else is ambiguity.
            if ! _fm_composer_titled_bottom_ok "$family" "$bottom_inner" "$top_spaces"; then
              geometry_ambiguous=1
            fi
          fi
        fi
        if [ "$box_omp" != 0 ] && [ "$pi_open" -ge 0 ] && [ "$top" -gt "$pi_open" ]; then
          pi_native_draft_risk=1
        fi
        if [ -n "$cy" ]; then
          if [ "$top" -lt "$cy" ] && [ "$cy" -le "$row" ]; then
            FM_COMPOSER_SCAN_BOX_TOP=$top
            FM_COMPOSER_SCAN_BOX_BOTTOM=$row
            FM_COMPOSER_SCAN_BOX_AMBIG=$geometry_ambiguous
            FM_COMPOSER_SCAN_BOX_GLYPH_ROW=$box_glyph_row
            FM_COMPOSER_SCAN_BOX_GLYPH=$box_glyph
            FM_COMPOSER_SCAN_BOX_OMP=$box_omp
            FM_COMPOSER_SCAN_BOX_DSH=$box_dsh
          fi
        else
          FM_COMPOSER_SCAN_BOX_TOP=$top
          FM_COMPOSER_SCAN_BOX_BOTTOM=$row
          FM_COMPOSER_SCAN_BOX_AMBIG=$geometry_ambiguous
          FM_COMPOSER_SCAN_BOX_GLYPH_ROW=$box_glyph_row
          FM_COMPOSER_SCAN_BOX_GLYPH=$box_glyph
          FM_COMPOSER_SCAN_BOX_OMP=$box_omp
          FM_COMPOSER_SCAN_BOX_DSH=$box_dsh
        fi
        FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM=-1
      else
        if [ "$FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM" -lt 0 ]; then
          FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM=$row
        fi
        if [ -n "$cy" ]; then
          if { [ "$top" -ge 0 ] && [ "$top" -lt "$cy" ] && [ "$cy" -le "$row" ]; } \
             || [ "$row" -eq "$cy" ]; then
            FM_COMPOSER_SCAN_UNSAFE=1
          fi
        fi
      fi
      top=-1
      current_family=
      current_indent=
      valid=0
      content_rows=0
      top_omp=0
    elif [ "$top" -ge 0 ]; then
      side_family=
      case "$trimmed" in
        '│'*'│') side_family=single ;;
        '⌸'*'⛶') side_family=dsh ;;
        '┃'*'┃') side_family=heavy ;;
        '║'*'║') side_family=double ;;
        '|'*'|') side_family=ascii ;;
      esac
      case "$current_family:$side_family" in
        rounded:single|rounded:dsh|light:single|heavy:heavy|double:double|ascii:ascii)
          content_rows=$((content_rows + 1))
          [ "$side_family" != dsh ] || box_dsh=1
          if [ "$box_glyph_row" -lt 0 ] && [ "$row_glyph_row" -ge 0 ]; then
            box_glyph_row=$row_glyph_row
            box_glyph=$row_glyph
          fi
          [ "$indent" = "$current_indent" ] || geometry_ambiguous=1
          [ "$indent" = "$current_indent" ] || omp_indent_ok=0
          if [ "$geometry_check" = 1 ] && [ "$side_family" != dsh ]; then
            content_inner=$trimmed
            case "$side_family" in
              single) content_inner=${content_inner#│}; content_inner=${content_inner%│} ;;
              heavy) content_inner=${content_inner#┃}; content_inner=${content_inner%┃} ;;
              double) content_inner=${content_inner#║}; content_inner=${content_inner%║} ;;
              ascii) content_inner=${content_inner#|}; content_inner=${content_inner%|} ;;
            esac
            if content_spaces=$(fm_composer_geometry_spaces "$content_inner"); then
              [ "$content_spaces" = "$top_spaces" ] || geometry_ambiguous=1
            else
              geometry_ambiguous=1
            fi
          fi
          ;;
        *) valid=0 ;;
      esac
    fi
    row=$((row + 1))
  done <<EOF
$pane
EOF
  if [ -n "$cy" ] && [ "$top" -ge 0 ] && [ "$top" -lt "$cy" ]; then
    FM_COMPOSER_SCAN_UNSAFE=1
  fi
}

# 0 when a mismatched bottom border reads as a legitimate TITLE: the trimmed
# inner (corners already stripped) still starts and ends with the family's own
# rule glyph, so the title is embedded IN the rule rather than replacing it.
_fm_composer_titled_bottom_ok() {  # <family> <bottom-inner> <top-spaces>
  local family=$1 inner=$2 expected=$3 dash spaces title effort model
  fm_composer_normalize_trim_var inner
  case "$family" in
    rounded|light) dash='─' ;;
    double) dash='═' ;;
    heavy) dash='━' ;;
    ascii) dash='-' ;;
    *) return 1 ;;
  esac
  case "$inner" in
    "$dash"*"$dash") ;;
    *) return 1 ;;
  esac
  spaces=${inner//"$dash"/ }
  spaces=$(printf '%s' "$spaces" | LC_ALL=C sed 's/[!-~]/ /g')
  case "$spaces" in
    *[![:space:]]*) return 1 ;;
  esac
  [ "$spaces" = "$expected" ] && return 0

  # Grok 1.0.5 renders its real model title FM_COMPOSER_GROK_TITLE_OVERHANG
  # columns wider than the otherwise aligned top and content rows (issue
  # #3436; see the constant's definition for provenance and caveats). Accept
  # only that exact overhang and only the typed Grok model/effort title
  # shape. This keeps arbitrary malformed bottoms ambiguous while preserving
  # the complete-box proof around a genuinely idle or pending Grok composer.
  local overhang
  overhang=$(printf '%*s' "$FM_COMPOSER_GROK_TITLE_OVERHANG" '')
  [ "$spaces" = "$expected$overhang" ] || return 1
  title=${inner//"$dash"/}
  fm_composer_normalize_trim_var title
  case "$title" in
    'Grok '*\ \(low\)) effort=low ;;
    'Grok '*\ \(medium\)) effort=medium ;;
    'Grok '*\ \(high\)) effort=high ;;
    'Grok '*\ \(xhigh\)) effort=xhigh ;;
    *) return 1 ;;
  esac
  model=${title#Grok }
  model=${model%" ($effort)"}
  [ -n "$model" ] || return 1
  case "$model" in *[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

# fm_composer_row_has_edge: detect box-drawing/edge glyphs at either row end.
# This is only an edge candidate; container and literal ownership decide whether
# it bounds input, since omp floors and pasted frame rows can carry draft text.
# The half-block glyphs are edges too. Herdr draws a composer's top and bottom
# rules with ▄ and ▀ instead of the box-drawing family, so without them a bare
# composer's WRAP region walks straight through its own closing rule and
# swallows the footer below it - which reads as real typed text and turns an
# idle pane into a false `pending`. Measured live on a herdr cursor pane, where
# the wrap region ran from the composer row through the model and path rows.
fm_composer_row_has_edge() {  # <trimmed-row>
  local row=$1
  fm_composer_normalize_trim_var row
  case "$row" in
    '│'*|*'│'|'┃'*|*'┃'|'║'*|*'║'|'╭'*|*'╭'|'╮'*|*'╮'|\
    '┌'*|*'┌'|'┐'*|*'┐'|'╔'*|*'╔'|'╗'*|*'╗'|'┏'*|*'┏'|'┓'*|*'┓'|\
    '╰'*|*'╰'|'╯'*|*'╯'|'└'*|*'└'|'┘'*|*'┘'|'╚'*|*'╚'|'╝'*|*'╝'|\
    '┗'*|*'┗'|'┛'*|*'┛'|'─'*|*'─'|'━'*|*'━'|'═'*|*'═'|'|'*|*'|'|'+'*|*'+'|\
    '▀'*|*'▀'|'▄'*|*'▄'|'▁'*|*'▁'|'▔'*|*'▔')
      return 0
      ;;
  esac
  return 1
}

# fm_composer_geometry_spaces: prove a box content row blank to the same width
# as its border. One leading prompt glyph is blanked (every prompt glyph
# occupies one column), the content is normalized so a Unicode space cannot
# defeat the blankness proof, then every remaining ASCII-printable is mapped to
# a space; any other residue fails the proof.
fm_composer_geometry_spaces() {  # <content-inner> -> spaces
  local content=$1 glyph
  fm_composer_normalize_spaces_var content
  if fm_composer_leading_prompt_glyph_var glyph "$content"; then
    content=${content/"$glyph"/ }
  fi
  content=$(printf '%s' "$content" | LC_ALL=C sed 's/[!-~]/ /g')
  case "$content" in
    *[![:space:]]*) return 1 ;;
  esac
  printf '%s' "$content"
}

# _fm_composer_screen_row: print row <n> (zero-based) of <screen>.
_fm_composer_screen_row() {  # <n> <screen>
  printf '%s\n' "$2" | sed -n "$(($1 + 1))p"
}

# Rows of the scanned screen and their content-only furniture classes are read
# once per scan, so continuation walks below a root never re-read the screen.
_fm_composer_rows_load() {  # <screen>
  local __fmrl_line __fmrl_i=0
  if [ "${_FM_COMPOSER_ROWS_LOADED:-0}" = 1 ] && [ "$_FM_COMPOSER_ROWS_SRC" = "$1" ]; then
    return 0
  fi
  _FM_COMPOSER_ROWS=()
  _FM_COMPOSER_ROW_CLASS=()
  while IFS= read -r __fmrl_line; do
    _FM_COMPOSER_ROWS[__fmrl_i]=$__fmrl_line
    __fmrl_i=$((__fmrl_i + 1))
  done <<EOF
$1
EOF
  _FM_COMPOSER_ROWS_SRC=$1
  _FM_COMPOSER_ROWS_LOADED=1
}

_fm_composer_screen_row_var() {  # <out-varname> <n> <screen>
  _fm_composer_rows_load "$3"
  if [ "$2" -ge 0 ] && [ "$2" -lt "${#_FM_COMPOSER_ROWS[@]}" ]; then
    printf -v "$1" '%s' "${_FM_COMPOSER_ROWS[$2]}"
  else
    printf -v "$1" '%s' ''
  fi
}

# Class letters: 0 blank; otherwise 1 plus e (edge), f (omp status or braille
# furniture), s (shell glyph) and a (agent glyph).
_fm_composer_row_class_var() {  # <out-varname> <n> <screen>
  local __fmrc_line __fmrc_class __fmrc_glyph
  _fm_composer_rows_load "$3"
  __fmrc_class=${_FM_COMPOSER_ROW_CLASS[$2]-}
  if [ -z "$__fmrc_class" ]; then
    __fmrc_line=${_FM_COMPOSER_ROWS[$2]-}
    fm_composer_normalize_trim_var __fmrc_line
    if [ -z "$__fmrc_line" ]; then
      __fmrc_class=0
    else
      __fmrc_class=1
      if fm_composer_row_has_edge "$__fmrc_line"; then __fmrc_class="${__fmrc_class}e"; fi
      if _fm_composer_row_is_omp_status "$__fmrc_line" \
         || _fm_composer_row_is_braille_furniture "$__fmrc_line"; then
        __fmrc_class="${__fmrc_class}f"
      fi
      if fm_composer_leading_shell_glyph_var __fmrc_glyph "$__fmrc_line"; then __fmrc_class="${__fmrc_class}s"; fi
      if fm_composer_leading_agent_glyph_var __fmrc_glyph "$__fmrc_line"; then __fmrc_class="${__fmrc_class}a"; fi
    fi
    _FM_COMPOSER_ROW_CLASS[$2]=$__fmrc_class
  fi
  printf -v "$1" '%s' "$__fmrc_class"
}

# Shared row content keeps classification and selected-content extraction in
# agreement. omp's bright effort keys survive ghost stripping; treat that
# remnant as furniture only on a styled bare ❯ row ending in the exact hint,
# when the hint's own ghost-stripped suffix is a nonempty proper substring of
# its full text. Styling elsewhere on the row is not proof. Preserve preceding
# draft text; plain, boxed, and fully bright typed copies gain no hint removal.
# See tests/fm-composer-lib.test.sh's effort-hint regression.
_fm_composer_row_content() {  # <raw-row> <styled> [omp-shape] [literal] -> content
  local raw=$1 styled=$2 omp=${3:-0} literal=${4:-0} stripped plain suffix hint='⇧⇥ to change thinking effort'
  if [ "$styled" = 1 ]; then
    stripped=$(printf '%s\n' "$raw" | fm_composer_strip_ghost)
  else
    stripped=$(printf '%s\n' "$raw" | fm_composer_strip_ansi)
  fi
  fm_composer_normalize_trim_var stripped
  if [ "$styled" = 1 ]; then
    plain=$(printf '%s\n' "$raw" | fm_composer_strip_ansi)
    fm_composer_normalize_trim_var plain
    case "$plain" in
      '❯'*"$hint")
        suffix=$(printf '%s\n' "⇧⇥${raw##*⇧⇥}" | fm_composer_strip_ghost)
        fm_composer_normalize_trim_var suffix
        if [ -n "$suffix" ] && [ "${#suffix}" -lt "${#hint}" ]; then
          case "$hint" in
            *"$suffix"*)
              case "$stripped" in
                *"$suffix") stripped=${stripped%"$suffix"} ;;
              esac
              ;;
          esac
        fi
        ;;
    esac
  fi
  if [ "$literal" = 1 ]; then
    printf '%s' "$stripped"
    return 0
  fi
  if [ "$omp" = 2 ]; then
    case "$stripped" in '╰─'|'╰─ '*) stripped=${stripped#╰─} ;; esac
    fm_composer_normalize_trim_var stripped
    if [ "$styled" = 1 ] && [ "$stripped" = '⇧⇥' ]; then
      plain=${plain#╰─}
      fm_composer_normalize_trim_var plain
      if fm_composer_idle_matches "$plain" "$FM_COMPOSER_OMP_BOX_HINT_RE_DEFAULT" sensitive; then
        stripped=
      fi
    fi
    printf '%s' "$stripped"
    return 0
  fi
  case "$stripped" in
    '│'*'│') stripped=${stripped#│}; stripped=${stripped%│} ;;
    '⌸'*'⛶') stripped=${stripped#⌸}; stripped=${stripped%⛶} ;;
    '┃'*'┃') stripped=${stripped#┃}; stripped=${stripped%┃} ;;
    '║'*'║') stripped=${stripped#║}; stripped=${stripped%║} ;;
    '|'*'|') stripped=${stripped#|}; stripped=${stripped%|} ;;
  esac
  fm_composer_normalize_trim_var stripped
  printf '%s' "$stripped"
}

# A proven rule pair owns its whole interior, so nested container edges and
# Codex Braille animation patterns are literal draft content here. Apart from
# whitespace normalization, only the capture's ghost policy and the single
# proving prompt glyph are removed. Native Pi classification passes
# prompt_row=-1 because its glyph-like text is user input.
_fm_composer_rule_pair_row_content() {
  local raw=$1 styled=$2 row=$3 prompt_row=${4:-$FM_COMPOSER_SCAN_PI_GLYPH_ROW} content glyph
  if [ "$styled" = 1 ]; then
    content=$(printf '%s\n' "$raw" | fm_composer_strip_ghost)
  else
    content=$(printf '%s\n' "$raw" | fm_composer_strip_ansi)
  fi
  fm_composer_normalize_trim_var content
  if [ "$row" -eq "$prompt_row" ] \
     && fm_composer_leading_agent_glyph_var glyph "$content"; then
    content=${content#*"$glyph"}
  fi
  printf '%s' "$content"
}

# _fm_composer_classify_rows: shared multi-row container verdict for the box
# and separated shapes: pending beats empty, an unreadable row is unknown, and
# geometry ambiguity turns pending into pending-unproven and empty into
# unknown (an ambiguous container is not positive proof).
# Native omp band input is literal after floor stripping, not an idle-placeholder match,
# except that an unstyled floor reading exactly omp's idle hint is unknown.
_fm_composer_classify_rows() {  # <screen> <styled> <ambiguous> <first-row> <last-row> [omp-band]
  local screen=$1 styled=$2 ambiguous=$3 first=$4 last=$5 literal=${6:-0}
  local row raw content plain state unknown_seen=0
  row=$first
  while [ "$row" -le "$last" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    if [ "$literal" = 2 ] && [ "$row" -gt "$first" ]; then
      content=$(_fm_composer_row_content "$raw" "$styled" 0 1)
      plain=$(_fm_composer_row_content "$raw" 0 0 1)
    else
      content=$(_fm_composer_row_content "$raw" "$styled" "$literal")
      plain=$(_fm_composer_row_content "$raw" 0 "$literal")
    fi
    if [ "$literal" != 0 ]; then
      if [ -z "$content" ]; then
        state=empty
      elif [ "$literal" = 2 ] && [ "$row" -eq "$first" ] && [ "$styled" != 1 ] \
           && fm_composer_idle_matches "$plain" "$FM_COMPOSER_OMP_BOX_HINT_RE_DEFAULT" sensitive; then
        state=unknown
      else
        state=pending
      fi
    else
      state=$(fm_composer_classify_content 1 "$content" \
        "${FM_COMPOSER_IDLE_RE:-$FM_COMPOSER_IDLE_RE_DEFAULT}" insensitive "$plain" 1 "$styled")
    fi
    case "$state" in
      pending)
        if [ "$ambiguous" = 1 ]; then printf 'pending-unproven'; else printf 'pending'; fi
        return 0
        ;;
      unknown) unknown_seen=1 ;;
    esac
    row=$((row + 1))
  done
  if [ "$unknown_seen" = 1 ] || [ "$ambiguous" = 1 ]; then
    printf 'unknown'
  else
    printf 'empty'
  fi
}

# _fm_composer_classify_bare_row: the bare agent-glyph row verdict, including
# the styled=0 degradation: without styling, trailing text after the glyph may
# be the harness's own idle suggestion (claude's rotating dim hint, codex's
# `Use /skills ...`), so it must read `unknown` rather than a false `pending`.
_fm_composer_classify_bare_row() {  # <screen> <styled> <row>
  local screen=$1 styled=$2 row=$3 raw content plain state
  raw=$(_fm_composer_screen_row "$row" "$screen")
  content=$(_fm_composer_row_content "$raw" "$styled" 0 1)
  plain=$(_fm_composer_row_content "$raw" 0 0 1)
  _fm_composer_bare_row_strip_furniture_var content
  _fm_composer_bare_row_strip_furniture_var plain
  state=$(fm_composer_classify_content 0 "$content" \
    "${FM_COMPOSER_IDLE_RE:-$FM_COMPOSER_IDLE_RE_DEFAULT}" insensitive "$plain" 0 "$styled")
  if [ "$styled" != 1 ] && [ "$state" = pending ]; then
    printf 'unknown'
    return 0
  fi
  printf '%s' "$state"
}

# _fm_composer_row_is_omp_status: 0 when the trimmed row is omp's status line
# (FM_COMPOSER_OMP_STATUS_RE_DEFAULT above) - composer furniture that sits
# below a bare composer and must bound its wrap region exactly as an edge does.
_fm_composer_row_is_omp_status() {  # <trimmed-row>
  fm_composer_idle_matches "$1" "${FM_COMPOSER_OMP_STATUS_RE:-$FM_COMPOSER_OMP_STATUS_RE_DEFAULT}" sensitive
}

# dsh-tui draws its context meter and its model/cost/context cell row directly
# below the composer frame, with no blank separator (observed on dsh-tui
# 0.16.1): first `<used>/<window>   <percent>%`, then a middle-dot separated row
# carrying `ctx <percent>% (<used>/<window>)`. Both are composer furniture; a
# typed draft never begins with the meter shape, and the model row is only
# furniture when it carries dsh's own ctx cell.
FM_COMPOSER_DSH_METER_RE_DEFAULT='^[0-9]+(\.[0-9]+)?[kKmMgG]?/[0-9]+(\.[0-9]+)?[kKmMgG]?[[:space:]]+[0-9]+(\.[0-9]+)?%$'
FM_COMPOSER_DSH_STATUS_RE_DEFAULT='[[:space:]]·[[:space:]].*[[:space:]]·[[:space:]].*ctx[[:space:]]+[0-9]+(\.[0-9]+)?%[[:space:]]+\([0-9]+(\.[0-9]+)?[kKmMgG]?/[0-9]+(\.[0-9]+)?[kKmMgG]?\)$'

# _fm_composer_row_is_dsh_status: 0 when the trimmed row is one of dsh's two
# composer status rows (the constants above), which bound a dsh box's
# staleness probe exactly as an edge does.
_fm_composer_row_is_dsh_status() {  # <trimmed-row>
  local row=$1
  fm_composer_idle_matches "$row" "$FM_COMPOSER_DSH_METER_RE_DEFAULT" sensitive && return 0
  fm_composer_idle_matches "$row" "$FM_COMPOSER_DSH_STATUS_RE_DEFAULT" sensitive
}

# Before dsh-tui has any usage sample it draws neither the meter nor the ctx
# cell (observed on dsh-tui 0.16.1; StatusLine.js gates the bar and the ctx
# field on context occupancy, which a turn that ends before any usage, such as
# one the API rejects, never supplies). With a launch's default status-bar
# fields the compact row is then `<model> · <effort> · <cwd basename>`,
# observed fresh and during and after a launch's first turn:
# `deepseek-v4.1-flash-1017 · high · fmcapwt`; each cell truncates with `…` on
# a narrow pane (`deepseek-v4.1-flash-10… · hi…  · gitd…`). StatusLine.js
# omits the effort cell while the channel holds no reasoning effort; a launch
# with no effort was observed to render the route's default (`high`) anyway.
# dsh applies a configured effort the route lacks as the nearest LOWER level
# (model-actions.js applyPreferredEffort): `xhigh` rendered `high`.
# The row is forgeable by any shell prompt, so it is furniture only when the
# caller supplies the launch's own identity in its caps as
# `dsh-status=<model>\t<effort-or-empty>\t<cwd basename>` (the binding
# bin/fm-dsh.py prepare recorded); without it the row stays unrecognized.
# These are dsh's PROVIDER_REASONING_LEVELS, weakest first.
FM_COMPOSER_DSH_EFFORT_LABELS='off minimal low medium high xhigh max'

# _fm_composer_dsh_cell_is: 0 when the rendered cell is <expected>, or a
# non-empty proper prefix of it cut by dsh's own `…` truncation.
_fm_composer_dsh_cell_is() {  # <cell> <expected>
  local cell=$1 expected=$2 stem
  [ -n "$expected" ] || return 1
  [ "$cell" = "$expected" ] && return 0
  stem=${cell%…}
  [ "$stem" != "$cell" ] && [ -n "$stem" ] || return 1
  case "$expected" in "$stem"?*) return 0 ;; esac
  return 1
}

# _fm_composer_dsh_effort_cell: 0 when the cell renders a dsh effort level at
# or below the configured one (any level when none was configured).
_fm_composer_dsh_effort_cell() {  # <cell> <configured-or-empty>
  local cell=$1 configured=$2 label
  for label in $FM_COMPOSER_DSH_EFFORT_LABELS; do
    _fm_composer_dsh_cell_is "$cell" "$label" && return 0
    [ "$label" != "$configured" ] || return 1
  done
  return 1
}

# _fm_composer_row_is_dsh_fresh_status: 0 when the trimmed row is the launch's
# own pre-usage status row: its model, an effort cell, and its cwd basename,
# joined by ` · `. A configured effort requires the effort cell; with none the
# cell may be absent. The cwd is compared literally, as dsh-tui renders the
# basename (spaces, Unicode and middle dots included), whole or cut by `…`.
# The identity comes only from the caller's caps, held in the classifier entry
# point's local _fm_composer_dsh_expect.
_fm_composer_row_is_dsh_fresh_status() {  # <trimmed-row>
  local row=$1 rest model effort cwd label known=0 head tail cell2 cwd_cell
  [ -n "${_fm_composer_dsh_expect:-}" ] || return 1
  # Split by hand: tab is IFS whitespace, so `read` would collapse an empty
  # effort field into the cwd.
  case "$_fm_composer_dsh_expect" in *$'\t'*$'\t'*) ;; *) return 1 ;; esac
  model=${_fm_composer_dsh_expect%%$'\t'*}
  rest=${_fm_composer_dsh_expect#*$'\t'}
  effort=${rest%%$'\t'*}
  cwd=${rest#*$'\t'}
  [[ $model =~ ^[A-Za-z0-9][A-Za-z0-9._:+-]*$ ]] || return 1
  case "$cwd" in '' | *$'\t'* | *$'\n'*) return 1 ;; esac
  fm_composer_normalize_trim_var cwd
  [ -n "$cwd" ] || return 1
  if [ -n "$effort" ]; then
    for label in $FM_COMPOSER_DSH_EFFORT_LABELS; do [ "$label" != "$effort" ] || known=1; done
    [ "$known" = 1 ] || return 1
  fi
  case "$row" in *' · '*) ;; *) return 1 ;; esac
  head=${row%% · *}
  tail=${row#* · }
  fm_composer_normalize_trim_var head
  case "$head" in '' | *'·'*) return 1 ;; esac
  _fm_composer_dsh_cell_is "$head" "$model" || return 1
  # Without a configured effort the rest may be the cwd alone.
  cwd_cell=$tail
  fm_composer_normalize_trim_var cwd_cell
  if [ -z "$effort" ] && _fm_composer_dsh_cwd_cell_is "$cwd_cell" "$cwd"; then
    return 0
  fi
  case "$tail" in *' · '*) ;; *) return 1 ;; esac
  cell2=${tail%% · *}
  cwd_cell=${tail#* · }
  fm_composer_normalize_trim_var cell2
  fm_composer_normalize_trim_var cwd_cell
  case "$cell2" in '' | *'·'*) return 1 ;; esac
  _fm_composer_dsh_effort_cell "$cell2" "$effort" || return 1
  _fm_composer_dsh_cwd_cell_is "$cwd_cell" "$cwd"
}

# _fm_composer_dsh_cwd_cell_is: 0 when the rendered cwd cell is exactly the
# bound basename, or a non-empty prefix of it ending in dsh's `…`.
_fm_composer_dsh_cwd_cell_is() {  # <cell> <basename>
  local cell=$1 cwd=$2 stem
  [ "$cell" = "$cwd" ] && return 0
  stem=${cell%…}
  [ "$stem" != "$cell" ] || return 1
  fm_composer_normalize_trim_var stem
  [ -n "$stem" ] && [ "$stem" != "$cwd" ] || return 1
  case "$cwd" in "$stem"?*) return 0 ;; esac
  return 1
}

# _fm_composer_dsh_fresh_tail: 0 when every row below dsh's pre-usage status
# row (flush under the box's bottom border) is blank or exactly dsh's busy hint
# row (`esc to interrupt`, i18n statusline-hint-working), so the row is the
# screen's last furniture rather than one line of some lower live surface.
_fm_composer_dsh_fresh_tail() {  # <plain-screen> <bottom-border-row>
  local row=$(($2 + 2)) line
  _fm_composer_rows_load "$1"
  while [ "$row" -lt "${#_FM_COMPOSER_ROWS[@]}" ]; do
    line=${_FM_COMPOSER_ROWS[$row]}
    fm_composer_normalize_trim_var line
    # dsh's own busy hint constant, never the FM_BUSY_REGEX override, and
    # only as the whole row.
    [ -z "$line" ] || fm_composer_idle_matches "$line" "^($FM_DELIVERY_CODEX_BUSY_REGEX_DEFAULT)\$" sensitive || return 1
    row=$((row + 1))
  done
  return 0
}

# omp's whole status row: the identity cell first and the context-usage cell
# last. Rows that only open or only close like one are not this shape.
FM_COMPOSER_OMP_BAND_STATUS_RE_DEFAULT='^(π|󰵗)[[:space:]]+·[[:space:]].*[[:space:]]·[[:space:]]+(◫[[:space:]]+)?[0-9]+(\.[0-9]+)?%/[0-9]+(\.[0-9]+)?[KM]$'

# _fm_composer_text_below_band: 0 when any row below a native omp band's last
# input row holds text other than omp's whole status row. The band has no closing
# border, so that text may be draft input however many blank rows precede it.
_fm_composer_text_below_band() {  # <plain-screen> <last-band-row>
  local row=$(($2 + 1)) line
  _fm_composer_rows_load "$1"
  while [ "$row" -lt "${#_FM_COMPOSER_ROWS[@]}" ]; do
    line=${_FM_COMPOSER_ROWS[$row]}
    fm_composer_normalize_trim_var line
    if [ -n "$line" ] \
       && ! fm_composer_idle_matches "$line" "$FM_COMPOSER_OMP_BAND_STATUS_RE_DEFAULT" sensitive; then return 0; fi
    row=$((row + 1))
  done
  return 1
}

# _fm_composer_top_is_omp_box: 0 when the trimmed rounded top border carries
# omp's status identity (FM_COMPOSER_OMP_BOX_TOP_RE_DEFAULT above), which is
# the proof that the box below it is omp's own composer.
_fm_composer_top_is_omp_box() {  # <trimmed-top-row>
  local inner=$1
  inner=${inner#╭}
  inner=${inner%╮}
  while [ "${inner#─}" != "$inner" ]; do inner=${inner#─}; done
  fm_composer_normalize_trim_var inner
  fm_composer_idle_matches "$inner" "$FM_COMPOSER_OMP_BOX_TOP_RE_DEFAULT" sensitive
}

# _fm_composer_omp_box_last_row: 0 when the trimmed row is an omp box's folded
# last row: `╰─` then the editor's last row then `╯`. A bare rule (nothing
# between the corners but `─`) is the separate bottom border omp draws only
# around an unfinished IME composition; it carries no proof of an empty row, so
# it never qualifies.
_fm_composer_omp_box_last_row() {  # <trimmed-row>
  local row=$1 rest
  case "$row" in
    '╰─'*'╯') ;;
    *) return 1 ;;
  esac
  rest=${row#╰}
  rest=${rest%╯}
  [ -n "${rest//─/}" ]
}

# _fm_composer_ompbox_row_content: the editor text of one row of an omp box.
# A side-bordered row is read like any other box row. The folded last row has
# exactly one `─` after its `╰` and one before its `╯` (omp's own geometry), so
# a typed leading or trailing `─` survives.
_fm_composer_ompbox_row_content() {  # <raw-row> <styled> <last-row-flag> -> content on stdout
  local raw=$1 styled=$2 last=$3 stripped
  if [ "$last" != 1 ]; then
    _fm_composer_row_content "$raw" "$styled"
    return 0
  fi
  if [ "$styled" = 1 ]; then
    stripped=$(printf '%s\n' "$raw" | fm_composer_strip_ghost)
  else
    stripped=$(printf '%s\n' "$raw" | fm_composer_strip_ansi)
  fi
  fm_composer_normalize_trim_var stripped
  case "$stripped" in '╰─'*) stripped=${stripped#╰─} ;; esac
  stripped=${stripped%╯}
  fm_composer_normalize_trim_var stripped
  case "$stripped" in *'─') stripped=${stripped%─} ;; esac
  fm_composer_normalize_trim_var stripped
  printf '%s' "$stripped"
}

# _fm_composer_classify_ompbox: omp's box composer (rows <first-row> through
# <last-row>, the last being the folded `╰─ … ─╯` row). Any editor text is
# pending, never read through the shared prompt-glyph rules because omp's box
# draws no prompt glyph, so a typed `>` or `❯` is text.
_fm_composer_classify_ompbox() {  # <screen> <styled> <first-row> <last-row>
  local screen=$1 styled=$2 first=$3 last=$4 row raw content plain is_last hint
  row=$first
  while [ "$row" -le "$last" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    is_last=0
    [ "$row" -ne "$last" ] || is_last=1
    content=$(_fm_composer_ompbox_row_content "$raw" "$styled" "$is_last")
    plain=$(_fm_composer_ompbox_row_content "$raw" 0 "$is_last")
    if [ -n "$content" ]; then
      hint=0
      if [ "$is_last" = 1 ] && fm_composer_idle_matches "$plain" "$FM_COMPOSER_OMP_BOX_HINT_RE_DEFAULT" sensitive; then
        if [ "$styled" = 1 ]; then
          if [ "${#content}" -lt "${#plain}" ]; then
            case "$plain" in
              *"$content"*)
                if [ "$content" = '⇧⇥' ]; then
                  hint=1
                else
                  printf 'unknown'
                  return 0
                fi
                ;;
            esac
          fi
        else
          printf 'unknown'
          return 0
        fi
      fi
      if [ "$hint" != 1 ]; then
        printf 'pending'
        return 0
      fi
    fi
    row=$((row + 1))
  done
  printf 'empty'
}

# _fm_composer_row_is_pi_status: 0 when the trimmed row is Pi's dollar-first
# footer stats row (FM_COMPOSER_PI_STATUS_RE_DEFAULT above). Furniture below
# the separated pair; a `$` cost cell must not count as a dead-shell prompt.
_fm_composer_row_is_pi_status() {  # <trimmed-row>
  fm_composer_idle_matches "$1" "$FM_COMPOSER_PI_STATUS_RE_DEFAULT" sensitive
}

# _fm_composer_row_is_braille_furniture: 0 when the row is non-blank and its
# non-whitespace content is entirely braille cells (fm_composer_strip_braille
# above). It is a furniture candidate at unowned bare-wrap and footer boundaries,
# not inside literal continuations or a proven rule pair. A blank row is not
# furniture (the blank-row rules own it), nor is a row mixing braille with other text.
_fm_composer_row_is_braille_furniture() {  # <row>
  local row=$1 rest
  fm_composer_normalize_trim_var row
  [ -n "$row" ] || return 1
  rest=$(printf '%s\n' "$row" | fm_composer_strip_braille)
  fm_composer_normalize_trim_var rest
  [ -z "$rest" ]
}

# _fm_composer_bare_row_strip_furniture_var: on a bare agent-glyph row, reduce
# the row to its glyph when everything behind the glyph is braille furniture,
# in place through the named variable; a row whose tail carries anything else,
# and a row with no agent glyph, are left untouched. This is the glyph-row half
# of the braille rule: codex 0.154's starfield cells behind its (stripped)
# placeholder must not stand in for typed input.
_fm_composer_bare_row_strip_furniture_var() {  # <varname>
  local __fmbf_name=$1 __fmbf_text=${!1} __fmbf_glyph='' __fmbf_body
  fm_composer_leading_agent_glyph_var __fmbf_glyph "$__fmbf_text" || return 0
  __fmbf_body=${__fmbf_text#*"$__fmbf_glyph"}
  if _fm_composer_row_is_braille_furniture "$__fmbf_body"; then
    printf -v "$__fmbf_name" '%s' "$__fmbf_glyph"
  fi
}

_fm_composer_row_is_bare_literal() {  # <row>
  case "${FM_COMPOSER_SCAN_BARE_LITERAL_ROWS:-|}" in
    *"|$1|"*) return 0 ;;
  esac
  return 1
}

# _fm_composer_wrap_region_ok: contiguity proof below the root glyph, excluding
# unowned edges, shell prompts, and harness furniture. allow-blank is only a
# possible-continuation probe for conservative ambiguity; its success must never
# establish ownership or authorize empty classification across a blank.
_fm_composer_wrap_region_ok() {  # <plain-screen> <glyph-row> <last-row> [allow-blank]
  local plain=$1 g=$2 cy=$3 allow_blank=${4:-0} row line class ambiguous=0 blocked=0
  local root root_indent indent
  if [ "$allow_blank" = 1 ]; then
    _fm_composer_screen_row_var root "$g" "$plain"
    root_indent=${root%%[![:space:]]*}
  fi
  row=$((g + 1))
  while [ "$row" -le "$cy" ]; do
    if _fm_composer_row_is_bare_literal "$row"; then
      row=$((row + 1))
      continue
    fi
    _fm_composer_row_class_var class "$row" "$plain"
    if [ "$class" = 0 ]; then
      [ "$allow_blank" = 1 ] || return 1
      row=$((row + 1))
      continue
    fi
    ambiguous=0
    if [ "$allow_blank" = 1 ] && [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -ge 0 ] \
       && [ "$row" -ge "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
       && [ "$row" -le "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; then ambiguous=1; fi
    blocked=0
    case "$class" in *f*|*s*) blocked=1 ;; esac
    case "$class" in *e*) [ "$ambiguous" = 1 ] || blocked=1 ;; esac
    case "$class" in *a*) [ "$allow_blank" = 0 ] || blocked=1 ;; esac
    if [ "$blocked" = 1 ] || { [ "$allow_blank" = 1 ] && [ "$ambiguous" = 0 ]; }; then
      [ "$allow_blank" = 1 ] || return 1
      if [ "$blocked" = 1 ]; then
        case "${root#"$root_indent"}" in '❯'|'❯ '*) ;; *) return 1 ;; esac
      fi
      _fm_composer_screen_row_var line "$row" "$plain"
      indent=${line%%[![:space:]]*}
      case "$indent" in "$root_indent  "*) ;; *) return 1 ;; esac
    fi
    row=$((row + 1))
  done
  return 0
}

# _fm_composer_classify_bare_wrap: the bare composer plus its wrap region.
# Content is the glyph row (glyph stripped) plus every continuation row down
# to the cursor. Ghost-stripped-to-nothing rows are an empty composer whose
# suggestion happened to wrap; surviving text requires styling for positive
# pending proof, while unstyled literal continuations retain draft uncertainty.
_fm_composer_classify_bare_wrap() {  # <screen> <styled> <first-row> <last-row>
  local screen=$1 styled=$2 g=$3 cy=$4 row raw content glyph='' text_seen=0 literal_seen=0
  row=$g
  while [ "$row" -le "$cy" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    content=$(_fm_composer_row_content "$raw" "$styled" 0 1)
    if [ "$row" -eq "$g" ]; then
      _fm_composer_bare_row_strip_furniture_var content
      if fm_composer_leading_agent_glyph_var glyph "$content"; then
        content=${content#*"$glyph"}
      fi
    fi
    fm_composer_normalize_trim_var content
    if [ -n "$content" ]; then
      text_seen=1
      if [ "$row" -gt "$g" ] && _fm_composer_row_is_bare_literal "$row"; then literal_seen=1; fi
      if [ "$styled" = 1 ] || [ "$literal_seen" = 1 ]; then break; fi
    fi
    row=$((row + 1))
  done
  if [ "$text_seen" = 0 ]; then
    printf 'empty'
    return 0
  fi
  if [ "$styled" = 1 ]; then printf 'pending'
  elif [ "$literal_seen" = 1 ]; then printf 'unknown-draft'
  else printf 'unknown'; fi
}

# _fm_composer_classify_leftbar: opencode's left-bar composer. Blank rows and
# the idle hint read empty; the run's LAST row may be the mode/model footer
# (composer furniture, never typed text). Real content is pending when styling
# can prove it real, unknown otherwise.
_fm_composer_classify_leftbar() {  # <screen> <styled> <first-row> <last-row>
  local screen=$1 styled=$2 first=$3 last=$4
  local row raw content pending_seen=0 footer_re leading_blank=1 placeholder_position=0
  footer_re=${FM_COMPOSER_LEFTBAR_FOOTER_RE:-$FM_COMPOSER_LEFTBAR_FOOTER_RE_DEFAULT}
  row=$first
  while [ "$row" -le "$last" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    content=$(_fm_composer_row_content "$raw" "$styled")
    case "$content" in
      '┃'*) content=${content#┃} ;;
    esac
    fm_composer_normalize_trim_var content
    if [ -z "$content" ]; then row=$((row + 1)); continue; fi
    if [ "$leading_blank" = 1 ] && [ "$row" -gt "$first" ]; then
      placeholder_position=1
    else
      placeholder_position=0
    fi
    leading_blank=0
    if [ "$placeholder_position" = 1 ] \
       && fm_composer_idle_matches "$content" "${FM_COMPOSER_IDLE_RE:-$FM_COMPOSER_IDLE_RE_DEFAULT}" insensitive; then
      row=$((row + 1)); continue
    fi
    if [ "$row" -eq "$last" ] \
       && fm_composer_idle_matches "$content" "$footer_re" sensitive; then
      row=$((row + 1)); continue
    fi
    pending_seen=1
    row=$((row + 1))
  done
  if [ "$pending_seen" = 1 ]; then
    if [ "$styled" = 1 ]; then printf 'pending'; else printf 'unknown'; fi
  else
    printf 'empty'
  fi
}

_fm_composer_leftbar_floor_row() {  # <trimmed-row>
  local row=$1 blocks
  case "$row" in
    '╹▀'*) blocks=${row#╹} ;;
    *) return 1 ;;
  esac
  [ -z "${blocks//▀/}" ]
}

# _fm_composer_row_is_composer_furniture: 0 when <trimmed-row> is DEMONSTRABLY
# a harness's own furniture drawn below its composer, given <proof-glyph> - the
# agent glyph that proved the envelope above it. Exactly four things qualify,
# every one of them already owned elsewhere in this file:
#   - omp's status row and braille-only animation rows, the two furniture rows
#     that already bound a bare composer's wrap region;
#   - claude's permission-mode hint row (FM_COMPOSER_MODE_HINT_RE_DEFAULT);
#   - a row leading with an agent glyph OTHER than the one that proved the
#     envelope. One pane runs one harness, so a foreign prompt glyph is never
#     that harness's second composer - this is the `→` statusLine that started
#     the whole task, `→` being Cursor's glyph on a claude pane.
# Everything else - unclaimed activity (`Working on request...`), and above all
# a row leading with the SAME glyph the envelope was proven by (`❯ my typed
# draft`, which is a live composer) - is NOT furniture, so the envelope above
# it stays stale and the verdict stays a refusal.
_fm_composer_row_is_composer_furniture() {  # <trimmed-row> <proof-glyph>
  local row=$1 proof=$2 glyph=''
  [ -n "$row" ] || return 1
  _fm_composer_row_is_omp_status "$row" && return 0
  _fm_composer_row_is_braille_furniture "$row" && return 0
  fm_composer_idle_matches "$row" \
    "${FM_COMPOSER_MODE_HINT_RE:-$FM_COMPOSER_MODE_HINT_RE_DEFAULT}" sensitive && return 0
  fm_composer_leading_agent_glyph_var glyph "$row" || return 1
  [ -n "$proof" ] && [ "$glyph" != "$proof" ]
}

# _fm_composer_locate_footer_zone: THE composer footer zone of <plain> (see THE
# COMPOSER FOOTER ZONE in this file's header). Records the bottom-most
# glyph-PROVEN envelope in FM_COMPOSER_FOOTER_AFTER (its closing row, including
# the opencode left bar's half-block floor), FM_COMPOSER_FOOTER_GLYPH (the
# proving row) and FM_COMPOSER_FOOTER_LAST (the contiguous non-blank run below
# the closing row). The proof itself is read from the row scan, which already
# recorded it on its single pass.
#
# The zone is furniture only if EVERY row in it is: one non-furniture row makes
# the whole run unclaimed activity, the envelope above it stale, and this
# function return 1. That is the asymmetry this rule is held to - it may only
# ever move a verdict toward refusing, never toward `empty`, because `empty` is
# the one verdict that authorizes fail-closed injection. Returns 1 too
# when no envelope is glyph-proven, when a blank row sits directly beneath it,
# or when the run holds no bare candidate at all (nothing to demote).
_fm_composer_locate_footer_zone() {  # <plain>
  local plain=$1 close next trimmed proof=''
  FM_COMPOSER_FOOTER_AFTER=-1
  FM_COMPOSER_FOOTER_GLYPH=-1
  FM_COMPOSER_FOOTER_LAST=-1
  if [ "$FM_COMPOSER_SCAN_BOX_BOTTOM" -gt "$FM_COMPOSER_FOOTER_AFTER" ] \
     && [ "$FM_COMPOSER_SCAN_BOX_GLYPH_ROW" -ge 0 ]; then
    FM_COMPOSER_FOOTER_AFTER=$FM_COMPOSER_SCAN_BOX_BOTTOM
    FM_COMPOSER_FOOTER_GLYPH=$FM_COMPOSER_SCAN_BOX_GLYPH_ROW
    proof=$FM_COMPOSER_SCAN_BOX_GLYPH
  fi
  if [ "$FM_COMPOSER_SCAN_LEFTBAR_END" -ge 0 ] \
     && [ "$FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW" -ge 0 ]; then
    close=$FM_COMPOSER_SCAN_LEFTBAR_END
    next=$((close + 1))
    trimmed=$(_fm_composer_screen_row "$next" "$plain")
    fm_composer_normalize_trim_var trimmed
    if _fm_composer_leftbar_floor_row "$trimmed"; then close=$next; fi
    if [ "$close" -gt "$FM_COMPOSER_FOOTER_AFTER" ]; then
      FM_COMPOSER_FOOTER_AFTER=$close
      FM_COMPOSER_FOOTER_GLYPH=$FM_COMPOSER_SCAN_LEFTBAR_GLYPH_ROW
      proof=$FM_COMPOSER_SCAN_LEFTBAR_GLYPH
    fi
  fi
  if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
     && [ "$FM_COMPOSER_SCAN_PI_CLOSE" -gt "$FM_COMPOSER_FOOTER_AFTER" ] \
     && [ "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" -ge 0 ]; then
    FM_COMPOSER_FOOTER_AFTER=$FM_COMPOSER_SCAN_PI_CLOSE
    FM_COMPOSER_FOOTER_GLYPH=$FM_COMPOSER_SCAN_PI_GLYPH_ROW
    proof=$FM_COMPOSER_SCAN_PI_GLYPH
  fi
  [ "$FM_COMPOSER_FOOTER_AFTER" -ge 0 ] || return 1
  # Nothing below the envelope can be demoted unless a bare candidate sits
  # there, so settle that from the scan's own record before walking any rows.
  [ "$FM_COMPOSER_SCAN_BARE_ROW" -gt "$FM_COMPOSER_FOOTER_AFTER" ] || return 1
  FM_COMPOSER_FOOTER_LAST=$FM_COMPOSER_FOOTER_AFTER
  next=$((FM_COMPOSER_FOOTER_AFTER + 1))
  while :; do
    trimmed=$(_fm_composer_screen_row "$next" "$plain")
    fm_composer_normalize_trim_var trimmed
    [ -n "$trimmed" ] || break
    _fm_composer_row_is_composer_furniture "$trimmed" "$proof" || return 1
    FM_COMPOSER_FOOTER_LAST=$next
    next=$((next + 1))
  done
  [ "$FM_COMPOSER_SCAN_BARE_ROW" -gt "$FM_COMPOSER_FOOTER_AFTER" ] \
    && [ "$FM_COMPOSER_SCAN_BARE_ROW" -le "$FM_COMPOSER_FOOTER_LAST" ]
}

# Claude's slash popup repeats its prompt glyph on the selected menu row.
# Demote only an immediately adjacent, more-indented choice with a padded
# description matching the nonempty slash token inside a proven rule pair.
# An empty parent, a same-glyph draft, or unrelated lower activity gains nothing.
_fm_composer_claude_slash_choice() {  # <plain> <bare-row>
  local plain=$1 bare=$2 parent choice parent_indent choice_indent
  local token_re='^/[^[:space:]]+$' choice_re='^(/[^[:space:]]+)[[:space:]]{2,}[^[:space:]]'
  [ "$FM_COMPOSER_SCAN_PI_PAIR_VALID" = 1 ] \
    && [ "$FM_COMPOSER_SCAN_PI_GLYPH" = '❯' ] \
    && [ "$bare" -eq "$((FM_COMPOSER_SCAN_PI_CLOSE + 1))" ] || return 1
  parent=$(_fm_composer_screen_row "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" "$plain")
  choice=$(_fm_composer_screen_row "$bare" "$plain")
  fm_composer_normalize_spaces_var parent
  fm_composer_normalize_spaces_var choice
  parent_indent=${parent%%[![:space:]]*}
  choice_indent=${choice%%[![:space:]]*}
  [ "${#choice_indent}" -gt "${#parent_indent}" ] || return 1
  fm_composer_normalize_trim_var parent
  fm_composer_normalize_trim_var choice
  case "$parent" in '❯'*) parent=${parent#❯} ;; *) return 1 ;; esac
  case "$choice" in '❯'*) choice=${choice#❯} ;; *) return 1 ;; esac
  fm_composer_normalize_trim_var parent
  fm_composer_normalize_trim_var choice
  [[ "$parent" =~ $token_re ]] && [[ "$choice" =~ $choice_re ]] || return 1
  case "${BASH_REMATCH[1]}" in "$parent"*) return 0 ;; *) return 1 ;; esac
}

_fm_composer_select_cursorless() {
  local plain=$1 generic=-1 next boundary raw trimmed glyph bare footer=0 dsh_whole=0
  FM_COMPOSER_SELECTED_KIND=
  FM_COMPOSER_SELECTED_FIRST=-1
  FM_COMPOSER_SELECTED_LAST=-1
  FM_COMPOSER_SELECTED_AMBIG=0
  if _fm_composer_locate_footer_zone "$plain"; then footer=1; fi
  if [ "$FM_COMPOSER_SCAN_BOX_BOTTOM" -ge 0 ]; then
    generic=$FM_COMPOSER_SCAN_BOX_BOTTOM
    FM_COMPOSER_SELECTED_KIND=box
    FM_COMPOSER_SELECTED_FIRST=$((FM_COMPOSER_SCAN_BOX_TOP + 1))
    FM_COMPOSER_SELECTED_LAST=$((FM_COMPOSER_SCAN_BOX_BOTTOM - 1))
    [ "$FM_COMPOSER_SCAN_BOX_OMP" = 0 ] || FM_COMPOSER_SELECTED_LAST=$FM_COMPOSER_SCAN_BOX_BOTTOM
    FM_COMPOSER_SELECTED_AMBIG=$FM_COMPOSER_SCAN_BOX_AMBIG
  fi
  if [ "$FM_COMPOSER_SCAN_OMPBOX_BOTTOM" -gt "$generic" ]; then
    generic=$FM_COMPOSER_SCAN_OMPBOX_BOTTOM
    FM_COMPOSER_SELECTED_KIND=ompbox
    FM_COMPOSER_SELECTED_FIRST=$((FM_COMPOSER_SCAN_OMPBOX_TOP + 1))
    FM_COMPOSER_SELECTED_LAST=$FM_COMPOSER_SCAN_OMPBOX_BOTTOM
  fi
  # A bare candidate in a proven envelope's footer zone is harness furniture,
  # not a composer. Move its ranking anchor to the borderless proving row, or
  # remove it when the envelope has container sides. The rule-pair selection
  # below retains the entire enclosing interior, not just that anchor row.
  bare=$FM_COMPOSER_SCAN_BARE_ROW
  if [ "$footer" = 1 ]; then
    trimmed=$(_fm_composer_screen_row "$FM_COMPOSER_FOOTER_GLYPH" "$plain")
    fm_composer_normalize_trim_var trimmed
    if fm_composer_leading_agent_glyph_var glyph "$trimmed"; then
      bare=$FM_COMPOSER_FOOTER_GLYPH
    else
      bare=-1
    fi
  elif _fm_composer_claude_slash_choice "$plain" "$bare"; then
    bare=$FM_COMPOSER_SCAN_PI_GLYPH_ROW
  fi
  if [ "$bare" -gt "$generic" ]; then
    generic=$bare
    FM_COMPOSER_SELECTED_KIND=bare
    FM_COMPOSER_SELECTED_FIRST=$bare
    FM_COMPOSER_SELECTED_LAST=$bare
  fi
  if [ "$FM_COMPOSER_SCAN_LEFTBAR_END" -gt "$generic" ]; then
    generic=$FM_COMPOSER_SCAN_LEFTBAR_END
    FM_COMPOSER_SELECTED_KIND=leftbar
    FM_COMPOSER_SELECTED_FIRST=$FM_COMPOSER_SCAN_LEFTBAR_START
    FM_COMPOSER_SELECTED_LAST=$FM_COMPOSER_SCAN_LEFTBAR_END
  fi
  if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
     && [ "$FM_COMPOSER_SCAN_PI_CLOSE" -gt "$generic" ] \
     && { [ "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" -ge 0 ] \
          || [ "$generic" -lt "$FM_COMPOSER_SCAN_PI_OPEN" ]; }; then
    if [ "$FM_COMPOSER_SCAN_PI_PAIR_AMBIG" != 0 ]; then
      # A titled opener that only mismatches the closing rule's columns is a
      # rejected pair, not an observed pasted rule, so it carries no draft risk.
      [ "$FM_COMPOSER_SCAN_PI_PAIR_TITLE_ONLY" = 1 ] && return 1
      return 2
    fi
    generic=$FM_COMPOSER_SCAN_PI_CLOSE
    FM_COMPOSER_SELECTED_KIND=pi
    FM_COMPOSER_SELECTED_FIRST=$((FM_COMPOSER_SCAN_PI_OPEN + 1))
    FM_COMPOSER_SELECTED_LAST=$((FM_COMPOSER_SCAN_PI_CLOSE - 1))
  fi
  if [ "$FM_COMPOSER_SELECTED_KIND" = box ] \
     && [ "$FM_COMPOSER_SCAN_BOX_OMP" = 2 ] \
     && [ "$FM_COMPOSER_SELECTED_AMBIG" = 1 ]; then
    FM_COMPOSER_SELECTED_KIND=
    if [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -ge 0 ] \
       && [ "$FM_COMPOSER_SELECTED_FIRST" -le "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ] \
       && [ "$FM_COMPOSER_SELECTED_LAST" -ge "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ]; then return 2; fi
    return 1
  fi
  if [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -ge 0 ] \
     && [ "$FM_COMPOSER_SELECTED_FIRST" -le "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ] \
     && [ "$FM_COMPOSER_SELECTED_LAST" -ge "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ]; then
    if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
       && [ "$FM_COMPOSER_SCAN_PI_OPEN" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
       && [ "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
      generic=$FM_COMPOSER_SCAN_PI_CLOSE
      FM_COMPOSER_SELECTED_KIND=pi
      FM_COMPOSER_SELECTED_FIRST=$((FM_COMPOSER_SCAN_PI_OPEN + 1))
      FM_COMPOSER_SELECTED_LAST=$((FM_COMPOSER_SCAN_PI_CLOSE - 1))
    else
      FM_COMPOSER_SELECTED_KIND=
      return 2
    fi
  fi
  if [ "$FM_COMPOSER_SCAN_INCOMPLETE_BOX_FROM" -gt "$generic" ]; then
    FM_COMPOSER_SELECTED_KIND=
    return 1
  fi
  if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 0 ] \
     && [ "$FM_COMPOSER_SCAN_PI_LAST_SEPARATOR" -gt "$generic" ]; then
    FM_COMPOSER_SELECTED_KIND=
    return 1
  fi
  if [ "$FM_COMPOSER_SCAN_SHELL_ROW" -gt "$generic" ]; then
    FM_COMPOSER_SELECTED_KIND=
    return 1
  fi
  if [ "$FM_COMPOSER_SELECTED_KIND" = bare ]; then
    next=$((FM_COMPOSER_SELECTED_LAST + 1))
    while :; do
      _fm_composer_screen_row_var raw "$next" "$plain"
      trimmed=$raw
      fm_composer_normalize_trim_var trimmed
      [ -n "$trimmed" ] || _fm_composer_row_is_bare_literal "$next" || break
      if ! _fm_composer_row_is_bare_literal "$next" && fm_composer_row_has_edge "$trimmed"; then break; fi
      if ! _fm_composer_row_is_bare_literal "$next" && _fm_composer_row_is_omp_status "$trimmed"; then break; fi
      if ! _fm_composer_row_is_bare_literal "$next" && _fm_composer_row_is_braille_furniture "$trimmed"; then break; fi
      FM_COMPOSER_SELECTED_LAST=$next
      next=$((next + 1))
    done
  fi
  if [ "$FM_COMPOSER_SELECTED_KIND" = box ] \
     || [ "$FM_COMPOSER_SELECTED_KIND" = ompbox ] \
     || [ "$FM_COMPOSER_SELECTED_KIND" = leftbar ]; then
    boundary=$FM_COMPOSER_SELECTED_LAST
    if [ "$FM_COMPOSER_SELECTED_KIND" = box ]; then
      boundary=$FM_COMPOSER_SCAN_BOX_BOTTOM
    elif [ "$FM_COMPOSER_SELECTED_KIND" = ompbox ]; then
      boundary=$FM_COMPOSER_SCAN_OMPBOX_BOTTOM
    else
      next=$((boundary + 1))
      raw=$(_fm_composer_screen_row "$next" "$plain")
      trimmed=$raw
      fm_composer_normalize_trim_var trimmed
      if _fm_composer_leftbar_floor_row "$trimmed"; then
        boundary=$next
      fi
    fi
    if [ "$FM_COMPOSER_SELECTED_KIND" = box ] && [ "$FM_COMPOSER_SCAN_BOX_OMP" = 2 ]; then
      if _fm_composer_text_below_band "$plain" "$boundary"; then
        FM_COMPOSER_SELECTED_KIND=
        return 2
      fi
      return 0
    fi
    # The same footer zone, read from the other side: rows this envelope's own
    # glyph proved to be its furniture are not the lower live shape that makes
    # the envelope stale, so the staleness probe resumes past them.
    next=$((boundary + 1))
    if [ "$FM_COMPOSER_SELECTED_KIND" = box ] && [ "$FM_COMPOSER_SCAN_BOX_OMP" != 0 ]; then
      raw=$(_fm_composer_screen_row "$next" "$plain")
      trimmed=$raw
      fm_composer_normalize_trim_var trimmed
      if _fm_composer_row_is_omp_status "$trimmed"; then next=$((next + 1)); fi
    fi
    if [ "$footer" = 1 ] && [ "$FM_COMPOSER_FOOTER_AFTER" = "$boundary" ]; then
      next=$((FM_COMPOSER_FOOTER_LAST + 1))
    fi
    # dsh keeps its own status rows flush under the frame with no blank
    # separator, and adds `esc to interrupt` while a turn runs. They are
    # furniture, not the lower live shape that would make this box stale.
    # The pre-usage status row is accepted only flush under the border and
    # only as the screen's last furniture, which consumes the rest of it. When
    # its tail fails, the row is not furniture to the loop below either, so
    # the whole-screen rule after it refuses the frame. Neither reads
    # FM_BUSY_REGEX.
    if [ "$FM_COMPOSER_SELECTED_KIND" = box ] && [ "$FM_COMPOSER_SCAN_BOX_DSH" = 1 ]; then
      if [ "$next" = $((boundary + 1)) ]; then
        raw=$(_fm_composer_screen_row "$next" "$plain")
        trimmed=$raw
        fm_composer_normalize_trim_var trimmed
        if _fm_composer_row_is_dsh_fresh_status "$trimmed" && _fm_composer_dsh_fresh_tail "$plain" "$boundary"; then
          _fm_composer_rows_load "$plain"
          next=${#_FM_COMPOSER_ROWS[@]}
        fi
      fi
      while :; do
        raw=$(_fm_composer_screen_row "$next" "$plain")
        trimmed=$raw
        fm_composer_normalize_trim_var trimmed
        [ -n "$trimmed" ] || break
        # The busy hint is furniture only as dsh's whole row, never a row that
        # merely contains it (a shell prompt typed after a stale hint).
        if _fm_composer_row_is_dsh_status "$trimmed" \
           || fm_composer_idle_matches "$trimmed" "^($FM_DELIVERY_CODEX_BUSY_REGEX_DEFAULT)\$" sensitive; then
          next=$((next + 1))
          continue
        fi
        break
      done
    fi
    # The first row past the envelope's furniture must be blank or an edge.
    # A dsh box is held to its whole screen, and only blank rows count: every
    # real dsh-tui capture leaves nothing else below its furniture, so any
    # other row further down, even after blank rows and even one that only
    # looks like an edge (`+ rm -rf x`), is a lower live surface (a shell under
    # a stale frame). Other harnesses keep the first-row edge rule, because
    # some draw a legitimate footer after a blank row (Grok's `Shift+Tab:mode`).
    _fm_composer_rows_load "$plain"
    dsh_whole=0
    [ "$FM_COMPOSER_SELECTED_KIND" = box ] && [ "$FM_COMPOSER_SCAN_BOX_DSH" = 1 ] && dsh_whole=1
    while [ "$next" -lt "${#_FM_COMPOSER_ROWS[@]}" ]; do
      trimmed=${_FM_COMPOSER_ROWS[$next]}
      fm_composer_normalize_trim_var trimmed
      if [ -n "$trimmed" ] && { [ "$dsh_whole" = 1 ] || ! fm_composer_row_has_edge "$trimmed"; }; then
        FM_COMPOSER_SELECTED_KIND=
        return 1
      fi
      [ "$dsh_whole" = 1 ] || break
      next=$((next + 1))
    done
  fi
  [ -n "$FM_COMPOSER_SELECTED_KIND" ]
}

fm_composer_extract_selected_content() {  # <caps> <screen>
  local caps=$1 screen=$2 styled=0 kv plain row raw content glyph joined='' footer_re prompt_row=-1
  local leading_blank=1 placeholder_position=0 prompt_is_shell=0 omp=0 literal=0 is_last omp_plain pair_prompt_row
  local _fm_composer_dsh_expect=
  footer_re=${FM_COMPOSER_LEFTBAR_FOOTER_RE:-$FM_COMPOSER_LEFTBAR_FOOTER_RE_DEFAULT}
  while IFS= read -r kv; do
    case "$kv" in
      styled=1) styled=1 ;;
      dsh-status=*) _fm_composer_dsh_expect=${kv#dsh-status=} ;;
    esac
  done <<EOF
$caps
EOF
  plain=$(printf '%s\n' "$screen" | fm_composer_strip_ansi)
  _fm_composer_scan_screen "$plain" '' 1
  _fm_composer_select_cursorless "$plain" || return 1
  [ "$FM_COMPOSER_SELECTED_KIND" != box ] || omp=$FM_COMPOSER_SCAN_BOX_OMP
  case "$FM_COMPOSER_SELECTED_KIND" in bare) literal=1 ;; esac
  row=$FM_COMPOSER_SELECTED_FIRST
  while [ "$row" -le "$FM_COMPOSER_SELECTED_LAST" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    if [ "$FM_COMPOSER_SELECTED_KIND" = pi ]; then
      pair_prompt_row=$FM_COMPOSER_SCAN_PI_GLYPH_ROW
      if [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -ge 0 ] \
         && [ "$FM_COMPOSER_SCAN_PI_OPEN" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
         && [ "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
        pair_prompt_row=-1
      fi
      content=$(_fm_composer_rule_pair_row_content "$raw" "$styled" "$row" "$pair_prompt_row")
    elif [ "$omp" = 2 ] && [ "$row" -gt "$FM_COMPOSER_SELECTED_FIRST" ]; then
      content=$(_fm_composer_row_content "$raw" "$styled" 0 1)
    else
      content=$(_fm_composer_row_content "$raw" "$styled" "$omp" "$literal")
    fi
    placeholder_position=0
    case "$FM_COMPOSER_SELECTED_KIND" in
      ompbox)
        is_last=0
        [ "$row" -ne "$FM_COMPOSER_SELECTED_LAST" ] || is_last=1
        content=$(_fm_composer_ompbox_row_content "$raw" "$styled" "$is_last")
        if [ "$is_last" = 1 ] && [ -n "$content" ]; then
          omp_plain=$(_fm_composer_ompbox_row_content "$raw" 0 1)
          if fm_composer_idle_matches "$omp_plain" \
               "$FM_COMPOSER_OMP_BOX_HINT_RE_DEFAULT" sensitive; then
            if [ "$styled" = 1 ] && [ "$content" = '⇧⇥' ] \
               && [ "${#content}" -lt "${#omp_plain}" ]; then
              case "$omp_plain" in *"$content"*) content= ;; esac
            fi
          fi
        fi
        ;;
      bare)
        prompt_row=$FM_COMPOSER_SELECTED_FIRST
        if [ "$row" -eq "$prompt_row" ] \
           && fm_composer_leading_agent_glyph_var glyph "$content"; then
          content=${content#*"$glyph"}
        fi
        ;;
      leftbar)
        case "$content" in '┃'*) content=${content#┃} ;; esac
        fm_composer_normalize_trim_var content
        if [ -z "$content" ]; then
          :
        elif [ "$leading_blank" = 1 ] && [ "$row" -gt "$FM_COMPOSER_SELECTED_FIRST" ]; then
          placeholder_position=1
          leading_blank=0
        else
          leading_blank=0
        fi
        ;;
      box)
        if [ "$FM_COMPOSER_SCAN_BOX_OMP" != 0 ]; then
          :
        elif [ "$prompt_row" -lt 0 ] \
           && fm_composer_leading_prompt_glyph_var glyph "$content"; then
          prompt_row=$row
          placeholder_position=1
          if _fm_composer_is_prompt_glyph "$glyph" "$FM_COMPOSER_SHELL_PROMPT_GLYPHS"; then
            prompt_is_shell=1
          fi
          content=${content#*"$glyph"}
        elif [ "$prompt_row" -lt 0 ]; then
          placeholder_position=1
        fi
        ;;
    esac
    fm_composer_normalize_spaces_var content
    fm_composer_normalize_trim_var content
    # A styled agent-glyph placeholder disappears above when ghost stripping
    # proves it is furniture. If the same placeholder-looking bytes survive
    # styling, they are real user input and must remain in the extracted content
    # (the zellij paste proof depends on observing exactly what was typed).
    # OpenCode's left-bar hint and legacy shell-glyph boxed placeholders have no
    # such styling proof, so their structurally fixed positions remain the two
    # idle-regex exceptions here.
    if [ -z "$content" ] \
       || { { [ "$FM_COMPOSER_SELECTED_KIND" = leftbar ] \
              || { [ "$FM_COMPOSER_SELECTED_KIND" = box ] && [ "$prompt_is_shell" = 1 ]; }; } \
            && [ "$placeholder_position" = 1 ] \
            && fm_composer_idle_matches "$content" "${FM_COMPOSER_IDLE_RE:-$FM_COMPOSER_IDLE_RE_DEFAULT}" insensitive; } \
       || { [ "$FM_COMPOSER_SELECTED_KIND" = leftbar ] \
            && [ "$row" -eq "$FM_COMPOSER_SELECTED_LAST" ] \
            && fm_composer_idle_matches "$content" "$footer_re" sensitive; }; then
      row=$((row + 1))
      continue
    fi
    joined="${joined}${joined:+ }$content"
    row=$((row + 1))
  done
  printf '%s\n' "$joined" | LC_ALL=C awk '{$1=$1; printf "%s", $0}'
}

# fm_composer_blocking_dialog: name a screen whose next Enter would answer it.
# Prints the name and returns 0 only for the recorded structure of one dialog:
# the heading on its own line, then its selected row alone on a row, with the
# recorded footer as the last non-blank row. A heading buried in a sentence,
# or a last line that only starts with the same words, is not that dialog.
# The strings alone are not enough, because a diff, a note, or a test fixture
# on the pane can quote all of them above a normal composer. A miss returns 1
# and prints nothing.
# Recorded 2026-10-05 on Claude Code 2.1.289: /exit while a background shell
# is still running opens this picker, and its selected row is Exit and stop tasks.
# The name is a constant so a caller that answers one dialog compares against
# it instead of copying the string; bin/fm-control.sh answers only this one.
FM_COMPOSER_DIALOG_CLAUDE_EXIT_PICKER='Claude background-task exit picker'

fm_composer_blocking_dialog() {  # <screen> -> dialog name
  local screen=${1-}
  [ -n "$screen" ] || return 1
  if printf '%s\n' "$screen" | fm_composer_strip_ansi | LC_ALL=C awk '
    /^[ \t]*Background work is running[ \t\r]*$/ { heading = 1 }
    heading && /^[ \t]*❯ 1\. Exit and stop tasks[ \t\r]*$/ { selected = 1 }
    /[^ \t\r]/ { last = $0 }
    END { exit !(selected && last ~ /^[ \t]*Enter to confirm · Esc to cancel[ \t\r]*$/) }
  '; then
    printf '%s' "$FM_COMPOSER_DIALOG_CLAUDE_EXIT_PICKER"
    return 0
  fi
  return 1
}

# A command substitution drops a shell variable, and every composer read runs
# inside one. The name is therefore written to FM_COMPOSER_DIALOG_SINK when
# that path is set. The classifier verdict is unchanged. When the sink is
# unset the name would be discarded, so the match is skipped.
fm_composer_note_blocking_dialog() {  # <screen>
  local name=
  [ -n "${FM_COMPOSER_DIALOG_SINK:-}" ] || return 1
  if name=$(fm_composer_blocking_dialog "$1"); then
    printf '%s' "$name" > "$FM_COMPOSER_DIALOG_SINK" || return 1
    return 0
  fi
  : > "$FM_COMPOSER_DIALOG_SINK" || return 1
  return 1
}

# fm_composer_blocking_dialog_noted: print the name the latest classify wrote
# to the sink. Returns 1 when the sink is unset or empty.
fm_composer_blocking_dialog_noted() {
  [ -n "${FM_COMPOSER_DIALOG_SINK:-}" ] || return 1
  [ -s "$FM_COMPOSER_DIALOG_SINK" ] || return 1
  cat "$FM_COMPOSER_DIALOG_SINK"
}

# Empty the sink, creating it when the caller has not. Sets
# FM_COMPOSER_DIALOG_OWNED=1 only for a sink this call created, so a caller
# that shares the path can still read the name after the release.
fm_composer_dialog_sink_prepare() {
  FM_COMPOSER_DIALOG_OWNED=0
  if [ -z "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
    FM_COMPOSER_DIALOG_SINK=$(mktemp "${TMPDIR:-/tmp}/fm-composer-dialog.XXXXXX") || return 1
    FM_COMPOSER_DIALOG_OWNED=1
    return 0
  fi
  : > "$FM_COMPOSER_DIALOG_SINK"
}

fm_composer_dialog_sink_release() {
  if [ "${FM_COMPOSER_DIALOG_OWNED:-}" = 1 ]; then
    rm -f "$FM_COMPOSER_DIALOG_SINK"
    FM_COMPOSER_DIALOG_SINK=
    FM_COMPOSER_DIALOG_OWNED=0
  fi
}

fm_composer_classify_screen() {  # <caps> <screen> [cursor_row] [identity]
  local caps=$1 screen=$2 cy=${3:-} identity=${4:-}
  local styled=0 cursor=0 has_identity=0 kv plain _fm_composer_dsh_expect=
  # Note the dialog before any early return so a pending picker is still named.
  fm_composer_note_blocking_dialog "$screen" || true
  while IFS= read -r kv; do
    case "$kv" in
      styled=1) styled=1 ;;
      cursor=1) cursor=1 ;;
      identity=1) has_identity=1 ;;
      dsh-status=*) _fm_composer_dsh_expect=${kv#dsh-status=} ;;
    esac
  done <<EOF
$caps
EOF
  [ "$cursor" = 1 ] || cy=''
  if [ -n "$cy" ]; then
    case "$cy" in *[!0-9]*) printf 'unknown'; return 0 ;; esac
  fi
  plain=$(printf '%s\n' "$screen" | fm_composer_strip_ansi)
  _fm_composer_scan_screen "$plain" "$cy"
  if [ -n "$cy" ]; then
    # Cursor mode (tmux): the shape CONTAINING the cursor is the composer.
    if [ "$FM_COMPOSER_SCAN_PI_CURSOR_AMBIG" = 1 ]; then
      printf 'unknown-draft'
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_UNSAFE" = 1 ]; then
      if { [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -ge 0 ] \
           && [ "$cy" -ge "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
           && [ "$cy" -le "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; } \
         || { [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
              && [ "$FM_COMPOSER_SCAN_PI_PAIR_AMBIG" = 1 ] \
              && [ "$FM_COMPOSER_SCAN_PI_PAIR_TITLE_ONLY" = 0 ] \
              && [ "$cy" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
              && [ "$cy" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; }; then
        printf 'unknown-draft'
      else printf 'unknown'; fi
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -ge 0 ] \
       && [ "$cy" -ge "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
       && [ "$cy" -le "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" ]; then
      if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
         && [ "$FM_COMPOSER_SCAN_PI_OPEN" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
         && [ "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
        _fm_composer_enclosed_draft_verdict "$screen" "$styled" "$has_identity" "$identity"
      else
        printf 'unknown-draft'
      fi
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
       && [ "$FM_COMPOSER_SCAN_PI_PAIR_AMBIG" = 1 ] \
       && [ "$cy" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
       && [ "$cy" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
      if [ "$FM_COMPOSER_SCAN_PI_PAIR_TITLE_ONLY" = 1 ]; then printf 'unknown'; else printf 'unknown-draft'; fi
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
       && [ "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" -ge 0 ] \
       && [ "$cy" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
       && [ "$cy" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
      _fm_composer_pair_glyph_verdict "$screen" "$styled" "$has_identity" "$identity"
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_BOX_TOP" -ge 0 ]; then
      if [ "$FM_COMPOSER_SCAN_BOX_OMP" = 2 ] && [ "$FM_COMPOSER_SCAN_BOX_AMBIG" = 1 ]; then
        printf 'unknown'; return 0
      fi
      if [ "$FM_COMPOSER_SCAN_BOX_OMP" = 2 ] \
         && _fm_composer_text_below_band "$plain" "$FM_COMPOSER_SCAN_BOX_BOTTOM"; then
        printf 'unknown-draft'; return 0
      fi
      local box_last=$((FM_COMPOSER_SCAN_BOX_BOTTOM - 1))
      [ "$FM_COMPOSER_SCAN_BOX_OMP" = 0 ] || box_last=$FM_COMPOSER_SCAN_BOX_BOTTOM
      _fm_composer_classify_rows "$screen" "$styled" "$FM_COMPOSER_SCAN_BOX_AMBIG" \
        "$((FM_COMPOSER_SCAN_BOX_TOP + 1))" "$box_last" "$FM_COMPOSER_SCAN_BOX_OMP"
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_OMPBOX_TOP" -ge 0 ]; then
      _fm_composer_classify_ompbox "$screen" "$styled" \
        "$((FM_COMPOSER_SCAN_OMPBOX_TOP + 1))" "$FM_COMPOSER_SCAN_OMPBOX_BOTTOM"
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_LEFTBAR_START" -ge 0 ] \
       && [ "$cy" -ge "$FM_COMPOSER_SCAN_LEFTBAR_START" ] \
       && [ "$cy" -le "$FM_COMPOSER_SCAN_LEFTBAR_END" ]; then
      _fm_composer_classify_leftbar "$screen" "$styled" \
        "$FM_COMPOSER_SCAN_LEFTBAR_START" "$FM_COMPOSER_SCAN_LEFTBAR_END"
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_BARE_ROW" -ge 0 ] && [ "$cy" -ge "$FM_COMPOSER_SCAN_BARE_ROW" ] \
       && [ "$FM_COMPOSER_SCAN_BARE_LITERAL_ROWS" != '|' ] \
       && _fm_composer_wrap_region_ok "$plain" "$FM_COMPOSER_SCAN_BARE_ROW" "$cy"; then
      local bare_last=$FM_COMPOSER_SCAN_BARE_ROW next=$((FM_COMPOSER_SCAN_BARE_ROW + 1)) owned=0
      while _fm_composer_wrap_region_ok "$plain" "$((next - 1))" "$next"; do
        bare_last=$next
        if _fm_composer_row_is_bare_literal "$next"; then owned=1; fi
        next=$((next + 1))
      done
      if [ "$owned" = 1 ] && [ "$cy" -le "$bare_last" ]; then
        if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
           && [ "$cy" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
           && [ "$cy" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
          _fm_composer_classify_bare_pi_overlap "$screen" "$styled" "$has_identity" "$identity" \
            "$FM_COMPOSER_SCAN_BARE_ROW" "$bare_last"
        else
          _fm_composer_classify_bare_wrap "$screen" "$styled" "$FM_COMPOSER_SCAN_BARE_ROW" "$bare_last"
        fi
        return 0
      fi
    fi
    if [ "$FM_COMPOSER_SCAN_BARE_ROW" -ge 0 ] && [ "$cy" -eq "$FM_COMPOSER_SCAN_BARE_ROW" ]; then
      _fm_composer_classify_bare_row "$screen" "$styled" "$cy"
      return 0
    fi
    # _fm_composer_wrap_region_ok owns the continuation proof; cursor position
    # alone cannot make a blank or unrelated row safe for injection.
    if [ "$FM_COMPOSER_SCAN_BARE_ROW" -ge 0 ] && [ "$cy" -gt "$FM_COMPOSER_SCAN_BARE_ROW" ] \
       && _fm_composer_wrap_region_ok "$plain" "$FM_COMPOSER_SCAN_BARE_ROW" "$cy"; then
      if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
         && [ "$cy" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
         && [ "$cy" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
        _fm_composer_classify_bare_pi_overlap "$screen" "$styled" "$has_identity" "$identity" \
          "$FM_COMPOSER_SCAN_BARE_ROW" "$cy"
      else
        _fm_composer_classify_bare_wrap "$screen" "$styled" "$FM_COMPOSER_SCAN_BARE_ROW" "$cy"
      fi
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
       && [ "$cy" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
       && [ "$cy" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
      _fm_composer_pi_verdict "$screen" "$styled" "$has_identity" "$identity"
      return 0
    fi
    if [ "$FM_COMPOSER_SCAN_CURSOR_EDGE" = 1 ]; then
      printf 'unknown'; return 0
    fi
    # STRICT: a blank or otherwise unidentified cursor row has no positive
    # container proof. This replaced the permissive blank-cursor-row rule
    # (captain decision blank-row-injection-posture).
    printf 'unknown'
    return 0
  fi
  # Cursorless envelope precedence and ambiguity refusal have one owner:
  # _fm_composer_select_cursorless, shared with content extraction.
  local selection_status=0
  _fm_composer_select_cursorless "$plain" || selection_status=$?
  if [ "$selection_status" -ne 0 ]; then
    if [ "$selection_status" = 2 ]; then printf 'unknown-draft'; else printf 'unknown'; fi
    return 0
  fi
  case "$FM_COMPOSER_SELECTED_KIND" in
    pi)
      if [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -ge 0 ] \
         && [ "$FM_COMPOSER_SCAN_PI_OPEN" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
         && [ "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
        _fm_composer_enclosed_draft_verdict "$screen" "$styled" "$has_identity" "$identity"
      elif [ "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" -ge 0 ]; then
        _fm_composer_pair_glyph_verdict "$screen" "$styled" "$has_identity" "$identity"
      else
        _fm_composer_pi_verdict "$screen" "$styled" "$has_identity" "$identity"
      fi
      ;;
    box)
      _fm_composer_classify_rows "$screen" "$styled" "$FM_COMPOSER_SELECTED_AMBIG" \
        "$FM_COMPOSER_SELECTED_FIRST" "$FM_COMPOSER_SELECTED_LAST" "$FM_COMPOSER_SCAN_BOX_OMP"
      ;;
    bare)
      if [ "$FM_COMPOSER_SCAN_PI_PAIR_FOUND" = 1 ] \
         && [ "$FM_COMPOSER_SELECTED_FIRST" -gt "$FM_COMPOSER_SCAN_PI_OPEN" ] \
         && [ "$FM_COMPOSER_SELECTED_FIRST" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; then
        _fm_composer_classify_bare_pi_overlap "$screen" "$styled" "$has_identity" "$identity" \
          "$FM_COMPOSER_SELECTED_FIRST" "$FM_COMPOSER_SELECTED_LAST"
      elif [ "$FM_COMPOSER_SELECTED_LAST" -gt "$FM_COMPOSER_SELECTED_FIRST" ]; then
        _fm_composer_classify_bare_wrap "$screen" "$styled" \
          "$FM_COMPOSER_SELECTED_FIRST" "$FM_COMPOSER_SELECTED_LAST"
      else
        _fm_composer_classify_bare_row "$screen" "$styled" "$FM_COMPOSER_SELECTED_FIRST"
      fi
      ;;
    ompbox)
      _fm_composer_classify_ompbox "$screen" "$styled" \
        "$FM_COMPOSER_SELECTED_FIRST" "$FM_COMPOSER_SELECTED_LAST"
      ;;
    leftbar)
      _fm_composer_classify_leftbar "$screen" "$styled" \
        "$FM_COMPOSER_SELECTED_FIRST" "$FM_COMPOSER_SELECTED_LAST"
      ;;
  esac
}

# Require the DSH-specific frame and a proven content verdict, not a release
# number or a generic prompt glyph. This is a launch compatibility check; busy
# state remains owned by the durable session log. The optional launch identity
# (`bin/fm-dsh.py status-identity`: model, effort or empty, and cwd basename,
# tab separated) is what lets dsh's pre-usage status row count as furniture.
fm_composer_dsh_screen_check() {  # <styled-screen> [status-identity]
  local proof caps=$'styled=1\ncursor=0\nidentity=0'
  [ -z "${2:-}" ] || caps+=$'\ndsh-status='"$2"
  proof=$(fm_composer_classify_screen "$caps" "$1"
    printf '/%s/%s' "${FM_COMPOSER_SELECTED_KIND:-}" "${FM_COMPOSER_SCAN_BOX_DSH:-0}")
  case "$proof" in
    empty/box/1 | pending/box/1) return 0 ;;
  esac
  echo 'error: dsh-tui screen: could not parse the composer frame or its input content; refusing launch' >&2
  return 1
}

# fm_composer_submit_retry_core: the ONE verify-and-retry-Enter submit loop
# for the cursor-less backends (cmux, orca, zellij), parameterised by the
# adapter's send-key and composer-state functions. The caller has already
# typed the text ONCE (send_literal) and settled; this loop submits with
# Enter, re-reading the composer verdict, and retries Enter ONLY - never
# retypes, because a swallowed Enter leaves the text in the composer and
# retyping would duplicate it. Proven pending (and pending-unproven) retries
# consume the budget; any other verdict returns immediately, so `unknown`
# stays a loud refusal rather than a blind retry into an unreadable pane.
# A retry must recheck pending input: Enter on an editor that cleared since the
# last frame can abort an omp turn with queued messages instead of submitting.
# tmux and herdr keep richer identity-gated delivery cores; no shape knowledge
# lives in any submit loop.
fm_composer_submit_retry_core() {  # <send-key-fn> <state-fn> <target> <retries> <enter-sleep> [expected-label]
  local send_key_fn=$1 state_fn=$2 target=$3 retries=$4 sleep_s=$5 expected_label=${6:-} i=0 state
  while :; do
    "$send_key_fn" "$target" Enter "$expected_label" || true
    sleep "$sleep_s"
    state=$("$state_fn" "$target" "$expected_label")
    # The first Enter can open a picker. A later Enter would confirm it.
    if fm_composer_blocking_dialog_noted >/dev/null; then
      printf 'unknown'
      return 0
    fi
    case "$state" in
      pending|pending-unproven) ;;
      *) printf '%s' "$state"; return 0 ;;
    esac
    i=$((i + 1))
    [ "$i" -lt "$retries" ] || { printf '%s' "$state"; return 0; }
    sleep "$sleep_s"
    state=$("$state_fn" "$target" "$expected_label")
    if fm_composer_blocking_dialog_noted >/dev/null; then
      printf 'unknown'
      return 0
    fi
    case "$state" in
      pending|pending-unproven) ;;
      *) printf '%s' "$state"; return 0 ;;
    esac
  done
}

# Busy work alone cannot prove that Enter accepted retained text.
# Only OpenCode's verified mid-turn queue semantics permit this conversion;
# adapters must supply positive harness identity and a generating busy signal.
# Unproven composer content never receives a queued-delivery acknowledgement.
fm_composer_queued_enter_verdict() {
  local state=$1 busy=${2:-} harness=${3:-}
  [ "$state" = pending ] || { printf '%s' "$state"; return 0; }
  if [ "$busy" = busy ] && [ "$harness" = opencode ]; then
    printf 'empty'
  else
    printf 'pending'
  fi
}

_fm_composer_classify_pi_rows() {  # <screen> <styled>
  local screen=$1 styled=$2 prompt_row=${3:--1} row raw content
  row=$((FM_COMPOSER_SCAN_PI_OPEN + 1))
  while [ "$row" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    content=$(_fm_composer_rule_pair_row_content "$raw" "$styled" "$row" "$prompt_row")
    fm_composer_normalize_trim_var content
    if [ -n "$content" ]; then
      printf 'pending'
      return 0
    fi
    row=$((row + 1))
  done
  printf 'empty'
}

# _fm_composer_pair_glyph_verdict: verdict for a rule pair whose interior holds
# the proving agent-glyph row. Owned native-omp rows under that glyph cannot be
# told from furniture without styling, so an unstyled capture never proves
# them input unless the backend identity is exactly Pi. Owned prompt-led rows
# only keep that uncertainty when no unowned interior row carries the draft.
_fm_composer_pair_glyph_verdict() {  # <screen> <styled> <has-identity> <identity>
  local state row raw line glyph literal=0 text=0
  state=$(_fm_composer_classify_bare_pi_overlap "$1" "$2" "$3" "$4")
  if [ "$2" != 1 ] && [ "$state" = pending ] \
     && [ "${4%%$'\t'*}" != pi ]; then
    row=$((FM_COMPOSER_SCAN_PI_OPEN + 1))
    while [ "$row" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; do
      raw=$(_fm_composer_screen_row "$row" "$1")
      if _fm_composer_row_is_bare_literal "$row"; then
        literal=1
        line=$(printf '%s\n' "$raw" | fm_composer_strip_ansi)
        if ! fm_composer_leading_shell_glyph_var glyph "$line" \
           && ! fm_composer_leading_agent_glyph_var glyph "$line"; then
          state=unknown-draft
          break
        fi
      else
        line=$(_fm_composer_rule_pair_row_content "$raw" "$2" "$row" "$FM_COMPOSER_SCAN_PI_GLYPH_ROW")
        fm_composer_normalize_trim_var line
        [ -z "$line" ] || text=1
      fi
      row=$((row + 1))
    done
    if [ "$literal" = 1 ] && [ "$text" = 0 ]; then state=unknown-draft; fi
  fi
  printf '%s' "$state"
}

# An ambiguous native draft enclosed by a rule pair is Pi containment, so a Pi
# or unidentified screen takes the Pi verdict. A glyph-proven pair under a
# proven non-Pi identity keeps its visible draft pending for the Enter retry.
_fm_composer_enclosed_draft_verdict() {  # <screen> <styled> <has-identity> <identity>
  local state=
  if [ "$3" = 1 ] && [ "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" -ge 0 ]; then
    case "${4%%$'\t'*}" in
      ''|probe-absent|pi) ;;
      *) state=$(_fm_composer_pair_glyph_verdict "$@") ;;
    esac
  fi
  if [ "$state" = pending ]; then
    printf 'pending'
    return 0
  fi
  _fm_composer_pi_verdict "$@"
}

_fm_composer_classify_bare_pi_overlap() {  # <screen> <styled> <has-identity> <identity> [bare-row] [last-row]
  local screen=$1 styled=$2 has_identity=$3 identity=$4 row=${5:-} last=${6:-${5:-}} agent
  if [ "$has_identity" = 1 ]; then
    if [ -z "$identity" ]; then
      printf 'need-identity'
      return 0
    fi
    agent=${identity%%$'\t'*}
    if [ "$agent" = pi ]; then
      _fm_composer_pi_verdict "$screen" "$styled" "$has_identity" "$identity"
      return 0
    fi
  fi
  if [ -n "$row" ]; then
    if [ "$last" -gt "$row" ]; then
      _fm_composer_classify_bare_wrap "$screen" "$styled" "$row" "$last"
    else
      _fm_composer_classify_bare_row "$screen" "$styled" "$row"
    fi
    return 0
  fi
  _fm_composer_classify_pi_rows "$screen" "$styled" "$FM_COMPOSER_SCAN_PI_GLYPH_ROW"
}

# _fm_composer_agy_pair_verdict: the Antigravity CLI composer inside a proven
# rule pair. agy draws a plain `>` prompt row between its two rules, and a shell
# glyph is never container proof, so the caller has already required a live agy
# identity; this reads the interior, plus the footer below the closing rule as
# a busy veto. The FIRST interior row must lead with the `>`, otherwise the
# shape is unproven and the verdict is `unknown`. Text after the glyph, or on
# any later interior row, is a draft and reads `pending` in every agent state;
# ghost styling is deliberately not stripped, because agy 1.3.3 draws no
# placeholder and a dim draft must never be read as empty. Only an idle or done
# agy proves an empty composer: a working agy keeps the empty row drawn while
# its turn runs, and a blocked one is parked on a prompt whose keys would
# answer that prompt instead. The pinned `esc to cancel` footer also vetoes
# empty, so a status that lags the screen cannot let a mid-turn composer
# through.
_fm_composer_agy_pair_verdict() {  # <screen> <agent-status>
  local screen=$1 agent_status=$2 row raw content first=1
  row=$((FM_COMPOSER_SCAN_PI_OPEN + 1))
  while [ "$row" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; do
    raw=$(_fm_composer_screen_row "$row" "$screen")
    content=$(printf '%s\n' "$raw" | fm_composer_strip_ansi)
    fm_composer_normalize_trim_var content
    if [ "$first" = 1 ]; then
      first=0
      case "$content" in
        '>'|'>'[[:space:]]*)
          content=${content#>}
          fm_composer_normalize_trim_var content
          ;;
        *)
          printf 'unknown'
          return 0
          ;;
      esac
    fi
    if [ -n "$content" ]; then
      printf 'pending'
      return 0
    fi
    row=$((row + 1))
  done
  if [ "$first" = 1 ]; then
    printf 'unknown'
    return 0
  fi
  # The native status can lag the screen by a frame, so the pinned busy footer
  # below the closing rule is a second, independent veto on `empty`.
  if printf '%s\n' "$screen" | sed -n "$((FM_COMPOSER_SCAN_PI_CLOSE + 2)),\$p" \
       | fm_composer_strip_ansi | grep -qE "$FM_DELIVERY_AGY_BUSY_REGEX_DEFAULT"; then
    printf 'unknown'
    return 0
  fi
  case "$agent_status" in
    idle|done) printf 'empty' ;;
    *) printf 'unknown' ;;
  esac
}

# The pi separated-shape verdict: identity + structure conjunction (herdr's
# rule, now fleet-wide). Missing identity leaves the shape unproven, preserving
# identified draft risk. An unfetched identity on an identity-capable backend asks
# the adapter to probe (lazily) and re-call. Proven input remains pending for every
# live pi state, while only an idle/done pi proves an empty composer. A blocked
# pi is parked on an interactive prompt waiting for a human keystroke: its menu
# is drawn above the separator pair, so the composer region looks free while the
# keys would answer the prompt instead of composing (issue #2797). Structure
# cannot disprove that, so a blocked pi defers rather than claiming empty.
# An agy identity over a valid pair with no agent-glyph row is handed to
# _fm_composer_agy_pair_verdict instead; every other non-pi identity is denied.
_fm_composer_pi_verdict() {  # <screen> <styled> <has_identity> <identity>
  local screen=$1 styled=$2 has_identity=$3 identity=$4 agent agent_status state denied=unknown
  if [ "$FM_COMPOSER_SCAN_PI_NATIVE_DRAFT_RISK" = 1 ] \
     || { [ "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" -ge 0 ] \
          && [ "$FM_COMPOSER_SCAN_PI_OPEN" -lt "$FM_COMPOSER_SCAN_BARE_AMBIG_FIRST" ] \
          && [ "$FM_COMPOSER_SCAN_BARE_AMBIG_LAST" -lt "$FM_COMPOSER_SCAN_PI_CLOSE" ]; }; then
    denied=unknown-draft
  fi
  if [ "$has_identity" != 1 ]; then
    printf '%s' "$denied"
    return 0
  fi
  if [ -z "$identity" ]; then
    printf 'need-identity'
    return 0
  fi
  if [ "$identity" = probe-absent ]; then
    printf '%s' "$denied"
    return 0
  fi
  agent=${identity%%$'\t'*}
  agent_status=${identity#*$'\t'}
  if [ "$agent" = agy ] && [ "$FM_COMPOSER_SCAN_PI_PAIR_VALID" = 1 ] \
     && [ "$FM_COMPOSER_SCAN_PI_GLYPH_ROW" -lt 0 ]; then
    if [ "$denied" != unknown ]; then
      printf '%s' "$denied"
    else
      _fm_composer_agy_pair_verdict "$screen" "$agent_status"
    fi
    return 0
  fi
  if [ "$agent" != pi ] || [ "$FM_COMPOSER_SCAN_PI_PAIR_VALID" != 1 ]; then
    printf '%s' "$denied"
    return 0
  fi
  state=$(_fm_composer_classify_pi_rows "$screen" "$styled")
  if [ "$state" = pending ]; then
    printf 'pending'
    return 0
  fi
  case "$agent_status" in
    idle|done) printf 'empty' ;;
    *) printf 'unknown' ;;
  esac
}
