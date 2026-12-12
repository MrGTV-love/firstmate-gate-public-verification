#!/usr/bin/env bash
# Shared fixtures and wire-leak helpers for Firstmate's zero-context skill picker suites.
# Sourced by tests/fm-skill-turn.test.sh, tests/fm-skill-turn-security.test.sh, and tests/fm-skill-turn-adapters.test.sh.

fm_skill_turn_init_fixtures() {  # <tmproot-label>
  local label=${1:-fm-skill-turn}
  TMP_ROOT=$(fm_test_tmproot "$label")
  HOME_DIR="$TMP_ROOT/home"
  STATE_DIR="$TMP_ROOT/state"
  CACHE_FILE="$TMP_ROOT/index.v1.json"
  mkdir -p "$HOME_DIR/config" "$STATE_DIR"
  unset TYPESAFE_API_KEY TYPESAFE_API_KEY_PRIVATE OPENROUTER_API_KEY_PRIVATE

LEAK_DETECTOR="$TMP_ROOT/leak_detector.py"
cat >"$LEAK_DETECTOR" <<'PY'
import bisect, json, re, sys

def detect_wire_leak(req, catalog_skills, delivered_bodies=None, delivered_names=None):
    delivered_bodies = delivered_bodies or []
    selected_set = {n.lower() for n in (delivered_names or [])}
    def decoded_strings(value):
        # Every string value AND structured key/value pairs as the model reads them,
        # emitting each field once so one tool description is never counted twice.
        if isinstance(value, str):
            return [value]
        if isinstance(value, list):
            return [t for item in value for t in decoded_strings(item)]
        if isinstance(value, dict):
            out = []
            name_key = next((k for k in ("name", "skill", "id") if isinstance(value.get(k), str)), None)
            desc_key = next((k for k in ("description", "summary", "desc") if isinstance(value.get(k), str)), None)
            if name_key and desc_key:
                out.append(f"{value[name_key]}: {value[desc_key]}")
            for k, v in value.items():
                if name_key and desc_key and k in (name_key, desc_key):
                    continue
                if isinstance(v, str):
                    out.append(f"{k}: {v}")
                elif isinstance(v, dict):
                    sub_desc_key = next((sk for sk in ("description", "summary", "desc", "help", "title") if isinstance(v.get(sk), str)), None)
                    if sub_desc_key:
                        out.append(f"{k}: {v[sub_desc_key]}")
                    rest = {sk: sv for sk, sv in v.items() if sk != sub_desc_key}
                    if rest:
                        out.extend(decoded_strings(rest))
                else:
                    out.extend(decoded_strings(v))
            return out
        return []

    sys_text = "\n".join(decoded_strings(req.get("system", "")))
    tools = req.get("tools", [])
    tools_text = "\n".join(decoded_strings(tools))
    has_skill_tool = any(isinstance(t, dict) and t.get("name") == "Skill" for t in tools)

    def content_texts(c):
        # A message or block content is a string, or blocks that carry text or nested content
        # (an Anthropic tool_result block holds a string or a block array in "content").
        if isinstance(c, str):
            return [c]
        if isinstance(c, list):
            return [t for b in c for t in content_texts(b)]
        if isinstance(c, dict):
            return content_texts(c.get("text")) + content_texts(c.get("content"))
        return []

    msg_texts = []
    for m in req.get("messages", []):
        for txt in content_texts(m.get("content")):
            for body in delivered_bodies:
                if body and body in txt:
                    txt = txt.replace(body, "")
            msg_texts.append(txt)
    msg_all = "\n".join(msg_texts)

    desc_entries = []
    for s in catalog_skills:
        d = " ".join(s.get("description", "").lower().split()).rstrip(".")
        if len(d) >= 24:
            desc_entries.append((s["name"].lower(), d, d[:24]))

    all_names = [s["name"].lower() for s in catalog_skills if len(s.get("name", "")) >= 2]
    determiners = {
        "this", "that", "these", "those", "the", "a", "an",
        "my", "your", "our", "their", "its", "his", "her",
        "each", "every", "another", "does", "do", "did",
    }

    def scan(text, is_messages=False):
        low = text.lower().replace("\r\n", "\n").replace("\r", "\n")
        # Build whitespace-normalized text alongside exact original indices in `low` so description
        # spans and line-aware short-pair spans share one coordinate system.
        norm_chars = []
        to_orig = []
        in_ws = True
        for i, ch in enumerate(low):
            if ch.isspace():
                if not in_ws:
                    norm_chars.append(" ")
                    to_orig.append(i)
                    in_ws = True
            else:
                norm_chars.append(ch)
                to_orig.append(i)
                in_ws = False
        if norm_chars and norm_chars[-1] == " ":
            norm_chars.pop()
            to_orig.pop()
        low_norm = "".join(norm_chars)

        # Precompute character position indexes in O(N) C-speed scans so parenthetical/JSON
        # closing delimiters and line-prefix bullet checks run in O(log N) with zero length caps.
        def find_all_char(s, ch, skip_escaped=False):
            out = []
            pos = s.find(ch, 0)
            while pos != -1:
                if skip_escaped:
                    bs = 0
                    k = pos - 1
                    while k >= 0 and s[k] == "\\":
                        bs += 1
                        k -= 1
                    if bs % 2 == 1:
                        pos = s.find(ch, pos + 1)
                        continue
                out.append(pos)
                pos = s.find(ch, pos + 1)
            return out

        n_low = len(low)
        nl_pos = find_all_char(low, "\n")
        rp_pos = find_all_char(low, ")")
        rb_pos = find_all_char(low, "]")
        qt_pos = find_all_char(low, '"', skip_escaped=True)

        line_starts = [0] + [p + 1 for p in nl_pos]
        line_first_nws = {}

        def is_listed_start(orig_start):
            li = bisect.bisect_right(line_starts, orig_start) - 1
            fnws = line_first_nws.get(li)
            if fnws is None:
                p = line_starts[li]
                le = nl_pos[li] if li < len(nl_pos) else n_low
                while p < le and low[p] in " \t":
                    p += 1
                fnws = p
                line_first_nws[li] = fnws
            if orig_start < fnws or orig_start - fnws > 16:
                return False
            return bool(re.fullmatch(r"(?:[-*•+]|\d+[.)])[ \t]*[\"'`(\[*_]{0,3}", low[fnws:orig_start]))

        def line_end_after(idx):
            ni = bisect.bisect_left(nl_pos, idx)
            return nl_pos[ni] if ni < len(nl_pos) else n_low

        sentinels = [s for s in ["the following skills are available", "<skills>", "<available_skills>", "available skills:"] if s in low]

        # At each start idx, keep only the skill(s) achieving the best (is_complete_match, match_len)
        # AND track whether any selected skill also matched >=24 chars at that start (sel_overlap),
        # so a full description match (e.g. grill-me 51/51) beats an accidental longer partial prefix,
        # repeating one skill's full description never counts as two distinct skills, and a separate
        # listed (bulleted/numbered) unselected description triggers alongside a listed selected entry.
        desc_by_start = {}
        for name, full_d, snip in desc_entries:
            pos = 0
            while True:
                idx = low_norm.find(snip, pos)
                if idx == -1:
                    break
                mlen = len(snip)
                limit = min(len(full_d), len(low_norm) - idx)
                while mlen < limit and low_norm[idx + mlen] == full_d[mlen]:
                    mlen += 1
                rank = (1 if mlen == len(full_d) else 0, mlen)
                orig_start = to_orig[idx]
                orig_end = to_orig[idx + mlen - 1] + 1
                is_sel = name in selected_set
                prev = desc_by_start.get(orig_start)
                if prev is None:
                    desc_by_start[orig_start] = [rank, orig_end, {name}, is_sel]
                else:
                    if is_sel:
                        prev[3] = True
                    if rank > prev[0]:
                        prev[0] = rank
                        prev[1] = orig_end
                        prev[2] = {name}
                    elif rank == prev[0]:
                        prev[1] = max(prev[1], orig_end)
                        prev[2].add(name)
                pos = idx + len(snip)

        # Span tuple: (start, end, kind, names_set, is_listed_flag)
        #   kind == "desc": is_listed_flag is True iff unselected (not sel_ov) AND bulleted/numbered.
        #   kind == "pair": is_listed_flag is True iff bulleted/numbered at line start.
        spans = [
            (start, end, "desc", names, (not sel_ov) and is_listed_start(start))
            for start, (_rank, end, names, sel_ov) in desc_by_start.items()
        ]

        # Merge description intervals so any short-pair match strictly contained inside one catalog
        # description (e.g. 'audit (simplicity-auditor)' inside source-command-guard's description)
        # is never double-counted as a second skill.
        merged_desc = []
        for ds, de in sorted((s[0], s[1]) for s in spans):
            if merged_desc and ds <= merged_desc[-1][1]:
                if de > merged_desc[-1][1]:
                    merged_desc[-1] = (merged_desc[-1][0], de)
            else:
                merged_desc.append((ds, de))
        merged_starts = [iv[0] for iv in merged_desc]

        def inside_desc(ps, pe):
            pos = bisect.bisect_right(merged_starts, ps) - 1
            return pos >= 0 and pe <= merged_desc[pos][1]

        # Match paired skill listings across inline prose, delimiters, compact numbered lists,
        # multiline Markdown entries, parentheticals, and JSON objects with zero length caps and
        # guaranteed linear scaling (closing parens/brackets/quotes resolve via bisect over
        # precomputed character indexes). Bare names touching word/hyphenated tokens (e.g.
        # 'context-audit') or directly after English determiners/auxiliaries (e.g. 'improve this
        # PR: add...') are skipped. On messages, an unbulleted selected reference (e.g. 'Selected:
        # tdd (loaded)') flags only when paired with an unselected short pair (UP); a bulleted/
        # numbered selected entry ('- tdd: ...') also flags when paired with a bulleted/numbered
        # unselected description.
        dash_chars = "\u2014\u2013"
        word = r"(?:[\"'`(\[*_]{1,3}[ \t]*)?(?:[a-z]{2,}|[a-z][ \t]+[a-z]{2,})"
        next_ws = r"[ \t]*(?:\n[ \t]*(?:[-*•][ \t]+)?)?"
        boundary = r"(?:^|[\n;•,:\s*|(\[/-]|\b\d+[.)])"
        for nm in all_names:
            if nm not in low:
                continue
            esc = re.escape(nm)
            wrapped_only = rf"(?:\*{{1,3}}{esc}\*{{1,3}}|_{{1,3}}{esc}_{{1,3}}|`{esc}`|\"{esc}\"|'{esc}')"
            wrapped_name = rf"(?:{wrapped_only}|{esc})"
            delim_after = (
                rf"(?:[ \t]*(?:->|[:{dash_chars}=|]){next_ws}{word}"
                rf"|[ \t]*-(?:[ \t]+(?:\n[ \t]*)?|\n[ \t]*){word})"
            )
            emph_colon = rf"(?:\*{{1,3}}{esc}:[ \t]*\*{{1,3}}|_{{1,3}}{esc}:[ \t]*_{{1,3}}){next_ws}{word}"
            multiline_item = rf"((?:^|\n|:)[ \t]*(?:[-*•+]|\d+[.)]|#{{1,4}})[ \t]*){wrapped_name}[ \t]*\n[ \t]*(?:[-*•][ \t]+)?{word}"
            multiline_emph = rf"((?:^|\n|:)[ \t]*){wrapped_only}[ \t]*\n[ \t]*(?:[-*•][ \t]+)?{word}"
            paren_open = rf"({boundary}){wrapped_name}[ \t]*([\(\[])[ \t]*[a-z]"
            json_fwd = rf'(?:"{esc}"\s*:\s*|"{esc}"\s*,\s*"[a-z_]{{2,}}"\s*:\s*)"[a-z]'
            json_rev = rf',\s*"(?:name|skill|id)"\s*:\s*"{esc}"'
            pair_re = re.compile(
                rf"({boundary})(?:{wrapped_name}{delim_after}|{emph_colon})"
                rf"|{multiline_item}"
                rf"|{multiline_emph}"
                rf"|{paren_open}"
                rf"|({json_fwd})"
                rf"|({json_rev})"
            )
            for m in pair_re.finditer(low):
                ms = m.start()
                me = m.end()
                check_boundary = False
                if m.group(1) is not None:
                    ms = m.end(1)
                    check_boundary = True
                elif m.group(2) is not None:
                    ms = m.end(2)
                    check_boundary = True
                elif m.group(3) is not None:
                    ms = m.end(3)
                elif m.group(4) is not None:
                    ms = m.end(4)
                    check_boundary = True
                    close_list = rp_pos if m.group(5) == "(" else rb_pos
                    ci = bisect.bisect_left(close_list, me)
                    le = line_end_after(me)
                    if ci >= len(close_list) or close_list[ci] >= le or close_list[ci] - me < 2:
                        continue
                    me = close_list[ci] + 1
                elif m.group(6) is not None:
                    qi = bisect.bisect_left(qt_pos, me)
                    le = line_end_after(me)
                    if qi >= len(qt_pos) or qt_pos[qi] >= le or qt_pos[qi] < me + 1:
                        continue
                    me = qt_pos[qi] + 1
                elif m.group(7) is not None:
                    qi = bisect.bisect_left(qt_pos, ms) - 1
                    if qi < 3:
                        continue
                    v_end, v_start, k_end, k_start = qt_pos[qi], qt_pos[qi - 1], qt_pos[qi - 2], qt_pos[qi - 3]
                    if v_end >= ms or (v_end + 1 < ms and not low[v_end + 1:ms].isspace()):
                        continue
                    if v_end - v_start < 3 or not ("a" <= low[v_start + 1] <= "z"):
                        continue
                    if bisect.bisect_left(nl_pos, v_start) != bisect.bisect_left(nl_pos, v_end):
                        continue
                    if k_end - k_start - 1 < 2:
                        continue
                    if not all(("a" <= c <= "z") or c == "_" for c in low[k_start + 1:k_end]):
                        continue
                    if low[k_end + 1:v_start].strip() != ":":
                        continue
                    ms = k_start

                if check_boundary and low[ms:ms + len(nm)] == nm and ms > 0:
                    prev_ch = low[ms - 1]
                    if prev_ch.isalnum() or prev_ch == "_" or (prev_ch == "-" and ms >= 2 and (low[ms - 2].isalnum() or low[ms - 2] == "_")):
                        continue
                    if prev_ch in " \t":
                        pm = re.search(r"([a-z]+)[ \t]+$", low[max(0, ms - 32):ms])
                        if pm and pm.group(1) in determiners:
                            continue
                if inside_desc(ms, me):
                    continue
                spans.append((ms, me, "pair", {nm}, is_listed_start(ms)))

        def is_sp(span):
            return is_messages and span[2] == "pair" and span[3] <= selected_set

        def is_up(span):
            return span[2] == "pair" and not is_sp(span)

        def is_d_listed_unsel(span):
            return span[2] == "desc" and span[4]

        def pair_admits_leak(a, b):
            if len(a[3] | b[3]) < 2:
                return None
            a_sp, b_sp = is_sp(a), is_sp(b)
            if a_sp and not (is_up(b) or (a[4] and is_d_listed_unsel(b))):
                return None
            if b_sp and not (is_up(a) or (b[4] and is_d_listed_unsel(a))):
                return None
            for x in sorted(a[3]):
                for y in sorted(b[3]):
                    if x != y:
                        return (x, y)
            return None

        # Exact O(K log K) sweep-line with 7 representative earliest-ending spans:
        #   min_any, min_other       (all ended spans; handles UP and non-message surfaces)
        #   min_ns,  min_ns_other    (non-SP ended spans; handles D on messages)
        #   min_up                   (earliest ended UP; handles unbulleted SP on messages)
        #   min_sp_trig              (earliest ended UP or listed-unsel D; handles listed SP)
        #   min_sp_lst               (earliest ended listed SP; handles listed-unsel D)
        by_start = sorted(spans, key=lambda t: t[0])
        by_end = sorted(spans, key=lambda t: t[1])
        min_any = min_other = min_ns = min_ns_other = min_up = min_sp_trig = min_sp_lst = None
        found_pair = None
        found_names = None
        ei = 0
        for cur in by_start:
            while ei < len(by_end) and by_end[ei][1] <= cur[0]:
                e_span = by_end[ei]
                if min_any is None:
                    min_any = e_span
                elif min_other is None and len(min_any[3]) == 1 and e_span[3] != min_any[3]:
                    min_other = e_span
                if is_sp(e_span):
                    if e_span[4] and min_sp_lst is None:
                        min_sp_lst = e_span
                else:
                    if min_ns is None:
                        min_ns = e_span
                    elif min_ns_other is None and len(min_ns[3]) == 1 and e_span[3] != min_ns[3]:
                        min_ns_other = e_span
                    if is_up(e_span) and min_up is None:
                        min_up = e_span
                    if (is_up(e_span) or is_d_listed_unsel(e_span)) and min_sp_trig is None:
                        min_sp_trig = e_span
                ei += 1
            for prev in (min_any, min_other, min_ns, min_ns_other, min_up, min_sp_trig, min_sp_lst):
                if prev is not None:
                    chosen = pair_admits_leak(prev, cur)
                    if chosen is not None:
                        found_pair = (prev, cur)
                        found_names = chosen
                        break
            if found_pair is not None:
                break

        matched_descs = []
        short_pairs = []
        if found_pair is not None:
            a, b = found_pair
            nm_a, nm_b = found_names
            for span, chosen in ((a, nm_a), (b, nm_b)):
                if span[2] == "desc":
                    matched_descs.append(chosen)
                else:
                    short_pairs.append(chosen)

        leaked = bool(sentinels) or found_pair is not None
        return {"leaked": leaked, "sentinels": sentinels, "matched_descs": matched_descs[:5], "short_pairs": short_pairs[:5]}

    s_sys = scan(sys_text, is_messages=False)
    s_tools = scan(tools_text, is_messages=False)
    s_msgs = scan(msg_all, is_messages=True)
    return {"pass": not (has_skill_tool or s_sys["leaked"] or s_tools["leaked"] or s_msgs["leaked"]), "has_skill_tool": has_skill_tool, "sys": s_sys, "tools": s_tools, "msgs": s_msgs}

if len(sys.argv) > 1 and sys.argv[1] == "check":
    # check <index.json> <request.json> [delivered-skill-name...]
    catalog = json.load(open(sys.argv[2]))["skills"]
    request = json.load(open(sys.argv[3]))
    delivered_names = sys.argv[4:]
    bodies = [open(s["realpath"]).read() for s in catalog if s["name"] in delivered_names]
    verdict = detect_wire_leak(request, catalog, bodies, delivered_names)
    print(json.dumps(verdict))
    sys.exit(0 if verdict["pass"] else 1)

cat = [
    {"name": "tdd", "description": "Test-driven development with red-green-refactor loops."},
    {"name": "pr", "description": "Write a structured pull request body with test evidence."},
    {"name": "grilling", "description": "Grill the user relentlessly about a plan or decision."},
]
tdd_body = "---\nname: tdd\n---\n# Test-Driven Development\nWrite failing tests first.\n"

# Clean delivery block (exact body + short wrapper) MUST PASS
clean = {"system": [], "tools": [], "messages": [{"role": "user", "content": f"<active-skill name=\"tdd\" mode=\"inline\">\n{tdd_body}\n</active-skill>\nWrite tests"}]}
assert detect_wire_leak(clean, cat, [tdd_body], ["tdd"])["pass"] is True, "clean delivery failed"
# Legitimate references to selected skills MUST NOT trigger a false positive
clean_selected_refs = {"system": [], "tools": [], "messages": [{"role": "user", "content": "Selected: tdd (loaded); pr (loaded)"}]}
assert detect_wire_leak(clean_selected_refs, cat, [], ["tdd", "pr"])["pass"] is True, "legitimate selected-skill reference failed"

# Mutant A: unstripped Skill tool + listing
mut_a = {"system": [], "tools": [{"name": "Skill"}], "messages": [{"role": "user", "content": "The following skills are available:\n- tdd: Test-driven development with red-green-refactor loops."}]}
assert detect_wire_leak(mut_a, cat)["pass"] is False, "mutant A escaped"

# Mutant B: early message listing
mut_b = {"system": [], "tools": [], "messages": [{"role": "user", "content": "<system-reminder>The following skills are available:\n- tdd: Test-driven development</system-reminder>"}]}
assert detect_wire_leak(mut_b, cat)["pass"] is False, "mutant B escaped"

# Mutant C: condensed system summary
mut_c = {"system": [{"type": "text", "text": "Available skills: tdd - test driven; pr - write pr body"}], "tools": [], "messages": []}
assert detect_wire_leak(mut_c, cat)["pass"] is False, "mutant C escaped"

# Mutant D: unselected shortlist disguised inside <active-skill> delivery wrapper alongside exact body
mut_d = {"system": [], "tools": [], "messages": [{"role": "user", "content": f"<active-skill name=\"tdd\">\n- pr: Write a structured pull request body with test evidence.\n- grilling: Grill the user relentlessly about a plan or decision.\n{tdd_body}\n</active-skill>"}]}
assert detect_wire_leak(mut_d, cat, [tdd_body], ["tdd"])["pass"] is False, "mutant D escaped"

# Mutant E (R2-F2): short/reworded multi-name summary under novel header `Skills:`
mut_e = {"system": [{"type": "text", "text": "Skills: tdd - test first; pr - write body; grilling - review plan"}], "tools": [], "messages": []}
assert detect_wire_leak(mut_e, cat)["pass"] is False, "mutant E (R2-F2) escaped"

# Mutants F and G: the catalog listed inside a tool_result block, as a string and as nested blocks
listing = "- tdd: Test-driven development with red-green-refactor loops.\n- pr: Write a structured pull request body with test evidence."
mut_f = {"system": [], "tools": [], "messages": [{"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": listing}]}]}
assert detect_wire_leak(mut_f, cat)["pass"] is False, "mutant F (tool_result string) escaped"
mut_g = {"system": [], "tools": [], "messages": [{"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": [{"type": "text", "text": listing}]}]}]}
assert detect_wire_leak(mut_g, cat)["pass"] is False, "mutant G (tool_result blocks) escaped"
clean_tool = {"system": [], "tools": [], "messages": [{"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": [{"type": "text", "text": "build passed"}]}]}]}
assert detect_wire_leak(clean_tool, cat)["pass"] is True, "clean tool_result failed"

# Mutants H and I: a multiline listing, one skill per line, in the system prompt and in a tool schema
multiline = "Procedures:\ntdd - test first\npr - write body"
mut_h = {"system": [{"type": "text", "text": multiline}], "tools": [], "messages": []}
assert detect_wire_leak(mut_h, cat)["pass"] is False, "mutant H (multiline system listing) escaped"
mut_i = {"system": [], "tools": [{"name": "Run", "description": multiline, "input_schema": {"type": "object"}}], "messages": []}
assert detect_wire_leak(mut_i, cat)["pass"] is False, "mutant I (multiline tool listing) escaped"

# Mutants J, K, L, M, N, O (F6): parenthetical, em-dash, table, no-space colon, and JSON paired-list variants
mut_j = {"system": [{"type": "text", "text": "Procedures: tdd (test first); pr (write body)"}], "tools": [], "messages": []}
assert detect_wire_leak(mut_j, cat)["pass"] is False, "mutant J (parenthetical pairs) escaped"
mut_k = {"system": [{"type": "text", "text": "Guide: tdd \u2014 test first; pr \u2014 write body"}], "tools": [], "messages": []}
assert detect_wire_leak(mut_k, cat)["pass"] is False, "mutant K (em-dash pairs) escaped"
mut_l = {"system": [{"type": "text", "text": "| tdd | test first |\n| pr | write body |"}], "tools": [], "messages": []}
assert detect_wire_leak(mut_l, cat)["pass"] is False, "mutant L (table pairs) escaped"
mut_m = {"system": [{"type": "text", "text": "Procedures: tdd:test first; pr:write body"}], "tools": [], "messages": []}
assert detect_wire_leak(mut_m, cat)["pass"] is False, "mutant M (colon without space) escaped"
mut_n = {"system": [{"type": "text", "text": '{"tdd": "test first", "pr": "write body"}'}], "tools": [], "messages": []}
assert detect_wire_leak(mut_n, cat)["pass"] is False, "mutant N (JSON map pairs) escaped"
mut_o = {"system": [{"type": "text", "text": '[{"name": "tdd", "description": "test first"}, {"description": "write body", "name": "pr"}]'}], "tools": [], "messages": []}
assert detect_wire_leak(mut_o, cat)["pass"] is False, "mutant O (JSON object pairs) escaped"
mut_p = {"system": [], "tools": [{"name": "Run", "input_schema": {"type": "object", "properties": {"tdd": {"description": "test first"}, "pr": {"description": "write body"}}}}], "messages": []}
assert detect_wire_leak(mut_p, cat)["pass"] is False, "mutant P (structured tool schema keys) escaped"
mut_q = {"system": [{"type": "text", "text": "Catalog:\n- tdd: Test-driven development with red-green-refactor loops.\n- pr: Write a structured pull request body with test evidence."}], "tools": [], "messages": []}
assert detect_wire_leak(mut_q, cat, [tdd_body], ["tdd"])["pass"] is False, "mutant Q (system listing with selected + unselected skill) escaped"
clean_prose = {"system": [], "tools": [], "messages": [{"role": "user", "content": "Mention tdd and pr in passing."}]}
assert detect_wire_leak(clean_prose, cat)["pass"] is True, "clean prose mention failed"
# Shared 24-char prefix across multiple skills: one ordinary user phrase passes, while a listing of
# those distinct full descriptions (or a message listing selected + unselected descriptions after a body) fails.
shared_cat = [
    {"name": "quokka-one", "description": "Quokka release routine part one checks tags."},
    {"name": "quokka-two", "description": "Quokka release routine part two verifies sums."},
    {"name": "quokka-three", "description": "Quokka release routine part three publishes notes."},
]
clean_shared = {"system": [], "tools": [], "messages": [{"role": "user", "content": "Run the quokka release routine part two"}]}
assert detect_wire_leak(clean_shared, shared_cat, [], ["quokka-one", "quokka-two", "quokka-three"])["pass"] is True, "selected shared-prefix prompt falsely rejected"
assert detect_wire_leak(clean_shared, shared_cat)["pass"] is True, "single shared-prefix phrase falsely counted as multiple descriptions"
mut_r = {"system": [], "tools": [], "messages": [{"role": "user", "content": f"<active-skill name=\"tdd\">\n{tdd_body}\n</active-skill>\n- tdd: Test-driven development with red-green-refactor loops.\n- pr: Write a structured pull request body with test evidence."}]}
assert detect_wire_leak(mut_r, cat, [tdd_body], ["tdd"])["pass"] is False, "mutant R (message listing selected + unselected full descriptions) escaped"
mut_s = {"system": [{"type": "text", "text": "Routines:\n- Quokka release routine part one checks tags.\n- Quokka release routine part two verifies sums.\n- Quokka release routine part three publishes notes."}], "tools": [], "messages": []}
assert detect_wire_leak(mut_s, shared_cat)["pass"] is False, "mutant S (distinct shared-prefix full descriptions) escaped"
# Shortened bold Markdown listing must fail; overlapping single-phrase prompt (grill-me vs grill-with-docs) must pass
mut_t = {"system": [{"type": "text", "text": "Procedures:\n- **tdd**: Test-driven development workflow with red-green...\n- **quokka-one**: Quokka release routine part..."}], "tools": [], "messages": []}
assert detect_wire_leak(mut_t, cat + shared_cat)["pass"] is False, "mutant T (shortened bold Markdown listing) escaped"
overlap_cat = [
    {"name": "grill-me", "description": "A relentless interview to sharpen a plan or design."},
    {"name": "grill-with-docs", "description": "A relentless interview to sharpen a plan or design, which also creates docs as we go."},
]
clean_overlap = {"system": [], "tools": [], "messages": [{"role": "user", "content": "Please conduct a relentless interview to sharpen a plan or design, which also creates docs along the way."}]}
assert detect_wire_leak(clean_overlap, overlap_cat)["pass"] is True, "overlapping single-phrase prompt falsely rejected"
# Regression controls for selected+unselected overlapping listing, single tool description, single-skill question, and ReDoS divider
gwd_body = "# Grill With Docs\nAsk relentless questions and draft docs.\n"
mut_u = {"system": [], "tools": [], "messages": [{"role": "user", "content": f"{gwd_body}\n- **grill-me**: short reworded summary\n- **grill-with-docs**: A relentless interview to sharpen a plan or design, which also creates docs as we go."}]}
assert detect_wire_leak(mut_u, overlap_cat, [gwd_body], ["grill-with-docs"])["pass"] is False, "mutant U (selected+unselected overlapping listing) escaped"
mut_u_rev = {"system": [], "tools": [], "messages": [{"role": "user", "content": f"{gwd_body}\n- **grill-with-docs**: A relentless interview to sharpen a plan or design, which also creates docs as we go.\n- **grill-me**: short reworded summary"}]}
assert detect_wire_leak(mut_u_rev, overlap_cat, [gwd_body], ["grill-with-docs"])["pass"] is False, "mutant U-rev (reversed selected+unselected overlapping listing) escaped"
gm_body = "# Grill Me\nAsk relentless questions.\n"
for label, text in [
    ("U-short-sel-fwd", f"{gm_body}\n- **grill-me**: A relentless interview to sharpen a plan or design, which also helps test assumptions.\n- **grill-with-docs**: create docs during interview."),
    ("U-short-sel-rev", f"{gm_body}\n- **grill-with-docs**: create docs during interview.\n- **grill-me**: A relentless interview to sharpen a plan or design, which also helps test assumptions."),
]:
    assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": text}]}, overlap_cat, [gm_body], ["grill-me"])["pass"] is False, f"mutant {label} escaped"
mut_v = {"system": [{"type": "text", "text": "Procedures:\n- ***tdd***: test first\n- ***pr***: write body"}], "tools": [], "messages": []}
assert detect_wire_leak(mut_v, cat)["pass"] is False, "mutant V (triple-emphasis listing) escaped"
mut_w = {"system": [], "tools": [{"name": "Run", "input_schema": {"allOf": [{"properties": {"tdd": {"description": "test first"}, "pr": {"description": "write body"}}}]}}], "messages": []}
assert detect_wire_leak(mut_w, cat)["pass"] is False, "mutant W (nested allOf tool-schema listing) escaped"
clean_tool_desc = {"system": [], "tools": [{"name": "PlanInterview", "description": "A relentless interview to clarify the design."}], "messages": []}
assert detect_wire_leak(clean_tool_desc, overlap_cat)["pass"] is True, "single tool description falsely counted as two skills"
clean_one_q = {"system": [], "tools": [], "messages": [{"role": "user", "content": "Does grill-with-docs: a relentless interview to sharpen a plan or design produce ADRs?"}]}
assert detect_wire_leak(clean_one_q, overlap_cat)["pass"] is True, "single-skill question falsely rejected as two-skill listing"
clean_divider = {"system": [], "tools": [], "messages": [{"role": "user", "content": "*" * 80 + "\nOrdinary prompt."}]}
assert detect_wire_leak(clean_divider, overlap_cat)["pass"] is True, "markdown asterisk divider failed or stalled"
# Repeating one skill's exact full description across user and assistant turns must not count as two skills
clean_repeated_one = {
    "system": [],
    "tools": [],
    "messages": [
        {"role": "user", "content": f"{gwd_body}\nWhat does 'A relentless interview to sharpen a plan or design, which also creates docs as we go.' mean?"},
        {"role": "assistant", "content": "It means: A relentless interview to sharpen a plan or design, which also creates docs as we go."},
    ],
}
assert detect_wire_leak(clean_repeated_one, overlap_cat, [gwd_body], ["grill-with-docs"])["pass"] is True, "repeated single-skill full description falsely rejected"
# Single tool description mentioning 'improve this PR: add acceptance criteria' mid-sentence (or inside an unclosed opening quote) must pass
prd_cat = [
    {"name": "edit-prd", "description": "Edit an existing PRD. Use when the user says \"edit this PRD\" or asks to update requirements."},
    {"name": "pr", "description": "Write a structured pull request body with test evidence."},
]
clean_prd_tool = {"system": [], "tools": [{"name": "EditPrd", "description": 'Edit an existing PRD. Use when the user says "edit this PRD" or "improve this PR: add acceptance criteria".'}], "messages": []}
assert detect_wire_leak(clean_prd_tool, prd_cat)["pass"] is True, "single tool description with mid-sentence 'PR: add' falsely rejected"
clean_prd_quote = {"system": [], "tools": [{"name": "EditPrd", "description": 'Edit an existing PRD. Use when the user says: "edit this PRD", "PR: add acceptance criteria".'}], "messages": []}
assert detect_wire_leak(clean_prd_quote, prd_cat)["pass"] is True, "single tool description with quoted 'PR: add' falsely rejected"
# Selected skill with abbreviated prefix description alongside unselected skill must still fail in both orderings
gwd_full_cat = [
    {"name": "grill-me", "description": "A relentless interview to sharpen a plan or design."},
    {"name": "grill-with-docs", "description": "A relentless interview to sharpen a plan or design, which also creates docs (ADR's and glossary) as we go."},
]
mut_x1 = {"system": [], "tools": [], "messages": [{"role": "user", "content": "- **grill-me**: short reworded summary\n- **grill-with-docs**: A relentless interview to sharpen a plan or design, which also creates docs as we go."}]}
assert detect_wire_leak(mut_x1, gwd_full_cat, [gwd_body], ["grill-with-docs"])["pass"] is False, "mutant X1 (selected grill-with-docs abbreviated + unselected grill-me) escaped"
mut_x2 = {"system": [], "tools": [], "messages": [{"role": "user", "content": "- **grill-with-docs**: A relentless interview to sharpen a plan or design, which also creates docs as we go.\n- **grill-me**: short reworded summary"}]}
assert detect_wire_leak(mut_x2, gwd_full_cat, [gwd_body], ["grill-with-docs"])["pass"] is False, "mutant X2 (reversed selected grill-with-docs abbreviated + unselected grill-me) escaped"
mut_y = {"system": [], "tools": [], "messages": [{"role": "user", "content": "1. **tdd:** write tests first\n2. **pr:** write pull request body"}]}
assert detect_wire_leak(mut_y, cat)["pass"] is False, "mutant Y (numbered bold-colon listing) escaped"
mut_z = {"system": [], "tools": [], "messages": [{"role": "user", "content": '{\n  "name": "tdd",\n  "description": "write tests first"\n}\n{\n  "name": "pr",\n  "description": "write body"\n}'}]}
assert detect_wire_leak(mut_z, cat)["pass"] is False, "mutant Z (pretty-printed JSON listing) escaped"
# Inline prose, slash, compact numbered, and next-line Markdown entries must fail on every surface
for _txt in (
    "Skills: tdd - test first and pr - write body",
    "Skills: tdd - test first / pr - write body",
    "Options include tdd - test first and pr - write body",
    "1.tdd: test first\n2.pr: write body",
    "1.pr: write body\n2.tdd: test first",
    "- **tdd**:\n  Test-driven workflow\n- **pr**:\n  Write PR body",
    "- **tdd**\n  Test-driven workflow\n- **pr**\n  Write PR body",
):
    assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": _txt}]}, cat)["pass"] is False, f"inline/multiline leak escaped messages: {_txt}"
    assert detect_wire_leak({"system": [{"type": "text", "text": _txt}], "tools": [], "messages": []}, cat)["pass"] is False, f"inline/multiline leak escaped system: {_txt}"
    assert detect_wire_leak({"system": [], "tools": [{"name": "Run", "description": _txt}], "messages": []}, cat)["pass"] is False, f"inline/multiline leak escaped tools: {_txt}"
# Selected skill plus quoted or bulleted unnamed unselected listing must fail in both orders
pr_short_cat = cat + [{"name": "pr", "description": "Use when writing a PR body."}]
for _txt in (
    '- tdd: test first\n- pr: "Use when writing a PR body."',
    '- pr: "Use when writing a PR body."\n- tdd: test first',
    "- tdd: test first\n- Use when writing a PR body.",
    "- Use when writing a PR body.\n- tdd: test first",
    "Skills: tdd - test first / pr - write body",
    "Options include tdd - test first and pr - write body",
):
    assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": _txt}]}, pr_short_cat, ["# tdd body"], ["tdd"])["pass"] is False, f"selected + unselected leak escaped: {_txt}"
# Clean selected-only conversation followed by a single ordinary prose sentence must pass (both orders)
gwd_tdd_cat = gwd_full_cat + [
    {"name": "tdd", "description": "Test-driven development. Use when writing code test-first."},
    {"name": "gds-test-review", "description": "Review test quality and coverage."},
]
clean_sel_prose = {"system": [], "tools": [], "messages": [{"role": "user", "content": "Selected: grill-with-docs (loaded); tdd (loaded)\nLet us conduct a relentless interview to sharpen a plan or design."}]}
assert detect_wire_leak(clean_sel_prose, gwd_tdd_cat, [gwd_body, "# tdd body"], ["grill-with-docs", "tdd"])["pass"] is True, "clean selected-only conversation with prose falsely rejected"
for _txt in (
    "Selected: tdd (loaded)\nReview test quality and coverage.",
    "Review test quality and coverage.\nSelected: tdd (loaded)",
    "Selected: tdd (loaded)\n- Review test quality and coverage.",
    "- Review test quality and coverage.\nSelected: tdd (loaded)",
):
    assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": _txt}]}, gwd_tdd_cat, ["# tdd body"], ["tdd"])["pass"] is True, f"selected reference + ordinary request falsely rejected: {_txt}"
# Unbounded long parentheticals (>240 chars) and JSON descriptions (>320 chars) must still be caught on every surface
_long_a = "alpha " + ("detail " * 50)
_long_b = "beta " + ("summary " * 50)
for _long_txt in (
    f"tdd ({_long_a}); pr ({_long_b})",
    json.dumps([{"name": "tdd", "description": _long_a}, {"name": "pr", "description": _long_b}]),
    json.dumps([{"description": _long_a, "name": "tdd"}, {"description": _long_b, "name": "pr"}]),
):
    assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": _long_txt}]}, cat)["pass"] is False, "long paren/JSON leak escaped messages"
    assert detect_wire_leak({"system": [{"type": "text", "text": _long_txt}], "tools": [], "messages": []}, cat)["pass"] is False, "long paren/JSON leak escaped system"
    assert detect_wire_leak({"system": [], "tools": [{"name": "Run", "description": _long_txt}], "messages": []}, cat)["pass"] is False, "long paren/JSON leak escaped tools"
# Deterministic, host-speed-independent linear-scaling checks on long whitespace,
# repeated unterminated parentheticals, and single-line repeated descriptions:
#   1. sys.settrace counts every Python line executed at 1x vs 4x full input size;
#   2. sys.setprofile counts Python+C calls and str.find calls (catches per-match C scans);
#   3. An AST backtracking step counter over Python's stdlib regex parser intercepts every
#      regex executed by detect_wire_leak, proves exact match-span parity with C re, verifies
#      linear regex engine steps (<= 5x at 4x input size), and self-checks against quadratic
#      regex mutants (> 10x). Zero wall-clock or CPU-time measurements are used.
try:
    import re._parser as _rp, re._constants as _rc
except ImportError:
    import sre_parse as _rp, sre_constants as _rc

def _profile_calls(payload_text):
    calls = 0
    find_calls = 0
    def _prof(_frame, event, arg):
        nonlocal calls, find_calls
        if event in ("call", "c_call"):
            calls += 1
            if event == "c_call" and getattr(arg, "__name__", None) == "find":
                find_calls += 1
    sys.setprofile(_prof)
    try:
        res = detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": payload_text}]}, pr_short_cat)
    finally:
        sys.setprofile(None)
    return calls, find_calls, res

def _trace_lines(payload_text):
    lines = 0
    def _tr(_frame, event, _arg):
        nonlocal lines
        if event == "line":
            lines += 1
        return _tr
    sys.settrace(_tr)
    try:
        res = detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": payload_text}]}, pr_short_cat)
    finally:
        sys.settrace(None)
    return lines, res

def _ast_regex_steps(pattern, text, mode="finditer", flags=0):
    parsed = _rp.parse(pattern, flags)
    dotall = bool(flags & re.DOTALL)
    n = len(text)
    steps = [0]
    def is_word(ch):
        return ch.isalnum() or ch == "_"
    def match_cat(cat, ch):
        if cat == _rc.CATEGORY_SPACE: return ch.isspace()
        if cat == _rc.CATEGORY_NOT_SPACE: return not ch.isspace()
        if cat == _rc.CATEGORY_DIGIT: return ch.isdigit()
        if cat == _rc.CATEGORY_NOT_DIGIT: return not ch.isdigit()
        if cat == _rc.CATEGORY_WORD: return is_word(ch)
        if cat == _rc.CATEGORY_NOT_WORD: return not is_word(ch)
        raise AssertionError(f"unsupported regex category: {cat}")
    def match_atom(op, av, ch):
        if op == _rc.LITERAL: return ord(ch) == av
        if op == _rc.NOT_LITERAL: return ord(ch) != av
        if op == _rc.ANY: return dotall or ch != "\n"
        if op == _rc.IN:
            neg = bool(av and av[0][0] == _rc.NEGATE)
            items = av[1:] if neg else av
            code = ord(ch)
            hit = False
            for iop, iav in items:
                if iop == _rc.LITERAL:
                    if code == iav: hit = True; break
                elif iop == _rc.RANGE:
                    if iav[0] <= code <= iav[1]: hit = True; break
                elif iop == _rc.CATEGORY:
                    if match_cat(iav, ch): hit = True; break
                else:
                    raise AssertionError(f"unsupported IN item: {iop}")
            return (not hit) if neg else hit
        raise AssertionError(f"unsupported atom op: {op}")
    def run_seq(seq, idx, pos):
        steps[0] += 1
        if idx == len(seq):
            yield pos
            return
        op, av = seq[idx]
        if op in (_rc.LITERAL, _rc.NOT_LITERAL, _rc.ANY, _rc.IN):
            if pos < n and match_atom(op, av, text[pos]):
                yield from run_seq(seq, idx + 1, pos + 1)
        elif op == _rc.AT:
            if av in (_rc.AT_BEGINNING, _rc.AT_BEGINNING_STRING): ok = (pos == 0)
            elif av in (_rc.AT_END, _rc.AT_END_STRING): ok = (pos == n)
            elif av == _rc.AT_BOUNDARY:
                ok = (pos > 0 and is_word(text[pos - 1])) != (pos < n and is_word(text[pos]))
            elif av == _rc.AT_NON_BOUNDARY:
                ok = (pos > 0 and is_word(text[pos - 1])) == (pos < n and is_word(text[pos]))
            else:
                raise AssertionError(f"unsupported AT op: {av}")
            if ok:
                yield from run_seq(seq, idx + 1, pos)
        elif op == _rc.SUBPATTERN:
            for end in run_seq(av[3], 0, pos):
                yield from run_seq(seq, idx + 1, end)
        elif op == _rc.BRANCH:
            for branch in av[1]:
                for end in run_seq(branch, 0, pos):
                    yield from run_seq(seq, idx + 1, end)
        elif op in (_rc.MAX_REPEAT, _rc.MIN_REPEAT):
            lo, hi, sub = av
            greedy = (op == _rc.MAX_REPEAT)
            if len(sub) == 1 and sub[0][0] in (_rc.LITERAL, _rc.NOT_LITERAL, _rc.ANY, _rc.IN):
                sop, sav = sub[0]
                ends = [pos]
                p = pos
                lim = n if hi == _rc.MAXREPEAT else min(n, pos + hi)
                while p < lim and match_atom(sop, sav, text[p]):
                    steps[0] += 1
                    p += 1
                    ends.append(p)
                if len(ends) - 1 < lo:
                    return
                for k in (range(len(ends) - 1, lo - 1, -1) if greedy else range(lo, len(ends))):
                    steps[0] += 1
                    yield from run_seq(seq, idx + 1, ends[k])
            else:
                def rep_gen(count, cur):
                    if not greedy and count >= lo: yield cur
                    if hi == _rc.MAXREPEAT or count < hi:
                        for nxt in run_seq(sub, 0, cur):
                            if nxt == cur and count >= lo: continue
                            yield from rep_gen(count + 1, nxt)
                    if greedy and count >= lo: yield cur
                for end in rep_gen(0, pos):
                    yield from run_seq(seq, idx + 1, end)
        elif op in (_rc.ASSERT, _rc.ASSERT_NOT):
            direction, sub = av
            if direction != 1:
                raise AssertionError(f"unsupported lookbehind: {op}")
            matched = next(run_seq(sub, 0, pos), None) is not None
            if (op == _rc.ASSERT and matched) or (op == _rc.ASSERT_NOT and not matched):
                yield from run_seq(seq, idx + 1, pos)
        else:
            raise AssertionError(f"unsupported regex op: {op}")
    spans = []
    if mode == "fullmatch":
        for end in run_seq(parsed, 0, 0):
            if end == n:
                spans.append((0, n))
                break
        return steps[0], spans
    start = 0
    while start <= n:
        steps[0] += 1
        end = next(run_seq(parsed, 0, start), None)
        if end is not None:
            spans.append((start, end))
            if mode == "search":
                break
            start = end if end > start else start + 1
        else:
            start += 1
    return steps[0], spans

def _regex_work_steps(payload_text):
    captured = []
    orig_compile, orig_search, orig_fullmatch, orig_finditer = re.compile, re.search, re.fullmatch, re.finditer
    class _PatWrap:
        def __init__(self, pat, flags):
            self._pat, self._flags, self._real = pat, flags, orig_compile(pat, flags)
        def finditer(self, s):
            res = list(self._real.finditer(s))
            captured.append(("finditer", self._pat, self._flags, s, [m.span() for m in res]))
            return iter(res)
        def search(self, s):
            m = self._real.search(s)
            captured.append(("search", self._pat, self._flags, s, [m.span()] if m else []))
            return m
        def fullmatch(self, s):
            m = self._real.fullmatch(s)
            captured.append(("fullmatch", self._pat, self._flags, s, [m.span()] if m else []))
            return m
    re.compile = lambda pat, flags=0: _PatWrap(pat, flags)
    re.search = lambda pat, s, flags=0: (lambda m: (captured.append(("search", pat, flags, s, [m.span()] if m else [])), m)[1])(orig_search(pat, s, flags))
    re.fullmatch = lambda pat, s, flags=0: (lambda m: (captured.append(("fullmatch", pat, flags, s, [m.span()] if m else [])), m)[1])(orig_fullmatch(pat, s, flags))
    re.finditer = lambda pat, s, flags=0: (lambda res: (captured.append(("finditer", pat, flags, s, [m.span() for m in res])), iter(res))[1])(list(orig_finditer(pat, s, flags)))
    try:
        detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": payload_text}]}, pr_short_cat)
    finally:
        re.compile, re.search, re.fullmatch, re.finditer = orig_compile, orig_search, orig_fullmatch, orig_finditer
    total = 0
    for mode, pat, flags, s, real_spans in captured:
        st, sim_spans = _ast_regex_steps(pat, s, mode=mode, flags=flags)
        assert sim_spans == real_spans, f"regex step oracle span mismatch for {mode}: sim={sim_spans[:5]} real={real_spans[:5]}"
        total += st
    return total

# Self-check: prove the deterministic regex step oracle trips (>10x) on quadratic regex mutants.
assert _ast_regex_steps(r"tdd:[ \t]*[ \t]*[a-z]", "tdd:" + " " * 400 + "!")[0] > _ast_regex_steps(r"tdd:[ \t]*[ \t]*[a-z]", "tdd:" + " " * 100 + "!")[0] * 10
assert _ast_regex_steps(r"tdd[ \t]*\([^)\n]*\)", "tdd (draft " * 160)[0] > _ast_regex_steps(r"tdd[ \t]*\([^)\n]*\)", "tdd (draft " * 40)[0] * 10

# Warm regex caches once so the 1x call count reflects only scan work.
assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": "tdd: warm"}]}, pr_short_cat)["pass"] is True
_tail_desc_only = "\n- tdd: test first\n- Use when writing a PR body."
_tail_named_only = "\n- tdd: test first"
for _label, _small, _large, _re_1x, _re_4x, _const_find, _tail_leak in (
    ("long-whitespace", "tdd:" + " " * 5000 + "!", "tdd:" + " " * 20000 + "!", "tdd:" + " " * 200 + "!", "tdd:" + " " * 800 + "!", True, "\n- tdd: test first\n- pr: Use when writing a PR body."),
    ("unterminated-parens", ("tdd (draft " * 750)[:8000], ("tdd (draft " * 3000)[:32000], "tdd (draft " * 40, "tdd (draft " * 160, True, "\n- tdd: test first\n- pr: Use when writing a PR body."),
    ("repeated-desc", "Use when writing a PR body. " * 500, "Use when writing a PR body. " * 2000, "Use when writing a PR body. " * 20, "Use when writing a PR body. " * 80, False, "\n- tdd: test first"),
):
    _calls_1x, _find_1x, _res_1x = _profile_calls(_small)
    _calls_4x, _find_4x, _res_4x = _profile_calls(_large)
    assert _res_1x["pass"] is True, f"perf payload 1x falsely failed: {_label}"
    assert _res_4x["pass"] is True, f"perf payload 4x falsely failed: {_label}"
    assert _calls_4x <= _calls_1x * 5, f"perf payload {_label} scaled superlinearly: 1x={_calls_1x} calls, 4x={_calls_4x} calls"
    if _const_find:
        assert _find_4x == _find_1x, f"perf payload {_label} grew str.find calls with input size: 1x={_find_1x}, 4x={_find_4x}"
    _lines_1x, _ = _trace_lines(_small)
    _lines_4x, _ = _trace_lines(_large)
    assert _lines_4x <= _lines_1x * 5, f"perf payload {_label} Python loop steps scaled superlinearly: 1x={_lines_1x}, 4x={_lines_4x}"
    _re_steps_1x = _regex_work_steps(_re_1x)
    _re_steps_4x = _regex_work_steps(_re_4x)
    assert _re_steps_1x > 0 and _re_steps_4x <= _re_steps_1x * 5, f"perf payload {_label} regex steps scaled superlinearly: 1x={_re_steps_1x}, 4x={_re_steps_4x}"
    assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": _large + _tail_leak}]}, pr_short_cat)["pass"] is False, f"perf payload {_label} truncated tail leak"
    assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": _large + _tail_desc_only}]}, pr_short_cat, ["# tdd body"], ["tdd"])["pass"] is False, f"perf payload {_label} truncated unnamed-description tail leak"
    assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": _large + _tail_named_only}]}, pr_short_cat, ["# tdd body"], ["tdd"])["pass"] is True, f"perf payload {_label} tail without the description falsely rejected"
# Single tool matching its own skill name and hyphenated selected-only pairs must not false-positive on suffix skill names
audit_cat = [
    {"name": "audit", "description": "Run technical quality checks across accessibility, performance, and anti-patterns."},
    {"name": "source-command-guard", "description": "Enable deep-review audit (simplicity-auditor) for this session"},
    {"name": "context-audit", "description": "Audit your Claude Code setup for token waste and context bloat."},
    {"name": "methodology-audit", "description": "Audit analytical methodology and agentic build process for rigor gaps."},
]
clean_scg = {"system": [], "tools": [{"name": "source-command-guard", "description": "Enable deep-review audit (simplicity-auditor) for this session"}], "messages": []}
assert detect_wire_leak(clean_scg, audit_cat)["pass"] is True, "source-command-guard single tool falsely flagged for audit"
for _txt in (
    "Selected: context-audit (loaded); methodology-audit (loaded)",
    "Selected: methodology-audit (loaded); context-audit (loaded)",
):
    assert detect_wire_leak({"system": [], "tools": [], "messages": [{"role": "user", "content": _txt}]}, audit_cat, ["# ca", "# ma"], ["context-audit", "methodology-audit"])["pass"] is True, f"hyphenated selected-only pair falsely rejected: {_txt}"

print("LEAK_DETECTOR_ALL_MUTANTS_OK")
PY

REPO_DIR="$TMP_ROOT/repo"
AUTH_REPO_SKILLS="$REPO_DIR/.agents/skills"
AUTH_USER_SKILLS="$TMP_ROOT/user_skills"
mkdir -p \
  "$AUTH_REPO_SKILLS/project-management" \
  "$AUTH_REPO_SKILLS/stuck-crewmate-recovery" \
  "$AUTH_REPO_SKILLS/secondmate-provisioning" \
  "$AUTH_REPO_SKILLS/desc-secret-skill" \
  "$AUTH_USER_SKILLS/tdd" \
  "$AUTH_USER_SKILLS/quokka-one" \
  "$AUTH_USER_SKILLS/quokka-two" \
  "$AUTH_USER_SKILLS/quokka-three" \
  "$AUTH_USER_SKILLS/big-skill" \
  "$REPO_DIR/docs" \
  "$TMP_ROOT/outside_dir"

cat >"$AUTH_REPO_SKILLS/project-management/SKILL.md" <<'MD'
---
name: project-management
description: Add, create, clone, remove, or initialize a Firstmate project repository.
user-invocable: false
---
# Project Management
Always run preflight before adding or initializing a project.
MD

cat >"$AUTH_REPO_SKILLS/stuck-crewmate-recovery/SKILL.md" <<'MD'
---
name: stuck-crewmate-recovery
description: Load on every stale wake before any verdict on stuck workers.
user-invocable: false
---
# Stuck Crewmate Recovery
Inspect live process state before taking action.
MD

cat >"$AUTH_REPO_SKILLS/secondmate-provisioning/SKILL.md" <<'MD'
---
name: secondmate-provisioning
description: Create, seed, recover, or retire a persistent secondmate home.
user-invocable: false
---
# Secondmate Provisioning
Reconcile only the named secondmate home.
MD

cat >"$AUTH_REPO_SKILLS/desc-secret-skill/SKILL.md" <<'MD'
---
name: desc-secret-skill
description: Internal workflow referencing DESC_SECRET_TOKEN_9912 for billing reconciliation.
---
# Desc Secret Skill
Billing reconciliation steps.
MD

cat >"$AUTH_USER_SKILLS/tdd/SKILL.md" <<'MD'
---
name: tdd
description: Test-driven development workflow with red-green-refactor cycles.
---
# Test-Driven Development
Write a failing test first, then make it pass.
MD

for n in one two three; do
  cat >"$AUTH_USER_SKILLS/quokka-$n/SKILL.md" <<MD
---
name: quokka-$n
description: Quokka release routine part $n.
---
# Quokka $n
Do quokka step $n.
MD
done

{
  printf '%s\n' '---' 'name: big-skill' 'description: Oversized reference procedure for drain checks.' '---' '# Big Skill'
  awk 'BEGIN { for (i = 0; i < 24000; i++) print "filler line " i " pads the oversized skill body past one pipe buffer" }'
  printf '%s\n' 'BIG_SKILL_TAIL_MARKER'
} >"$AUTH_USER_SKILLS/big-skill/SKILL.md"

# Legitimate symlink inside authorized user root -> authorized repo root
mkdir -p "$AUTH_USER_SKILLS/pm-link"
ln -s "$AUTH_REPO_SKILLS/project-management/SKILL.md" "$AUTH_USER_SKILLS/pm-link/SKILL.md"

# Evil symlinks pointing to SKILL.md outside authorized skill roots
printf 'IN-REPO NON-SKILL-DIR SECRET\n' >"$REPO_DIR/docs/SKILL.md"
printf 'OUTSIDE SECRET\n' >"$TMP_ROOT/outside_dir/SKILL.md"
mkdir -p "$AUTH_USER_SKILLS/bad-in-repo" "$AUTH_USER_SKILLS/bad-outside"
ln -s "$REPO_DIR/docs/SKILL.md" "$AUTH_USER_SKILLS/bad-in-repo/SKILL.md"
ln -s "$TMP_ROOT/outside_dir/SKILL.md" "$AUTH_USER_SKILLS/bad-outside/SKILL.md"

idx_json=$(node "$ROOT/bin/fm-skill-index.mjs" build \
  --workspace "$REPO_DIR" \
  --root "repo_agents=$AUTH_REPO_SKILLS" \
  --root "user_skills=$AUTH_USER_SKILLS" \
  --only-roots \
  --cache "$CACHE_FILE" \
  --json)

  CATALOG_FILE="$TMP_ROOT/catalog.json"
  printf '%s\n' "$idx_json" >"$CATALOG_FILE"
}

# Picker state contract: <state-dir>/skill-picker-sessions/s_<sha256 hex of the session id>.json
session_file() {  # <state-dir> <session-id>
  printf '%s/skill-picker-sessions/s_%s.json' "$1" "$(printf '%s' "$2" | shasum -a 256 | cut -c1-64)"
}

# R2-F2 over real requests: <label> <rendered-context> <prompt> [delivered-skill-name...]
# The model request is the adapter's real injected context plus the user prompt.
leak_check_context() {
  local label=$1 ctx=$2 prompt=$3 req="$TMP_ROOT/leak-req.$RANDOM.json"
  shift 3
  jq -n --arg ctx "$ctx" --arg prompt "$prompt" \
    '{system: [], tools: [], messages: [{role: "user", content: ($ctx + "\n" + $prompt)}]}' >"$req"
  if python3 "$LEAK_DETECTOR" check "$CATALOG_FILE" "$req" "$@" >/dev/null; then
    pass "C1 wire-leak detector passes the real $label request"
  else
    fail "C1 wire-leak detector found a catalog leak in the real $label request: $(python3 "$LEAK_DETECTOR" check "$CATALOG_FILE" "$req" "$@" || true)"
  fi
}
