#!/usr/bin/env bash
# Contract tests for bin/fm-dep-updates.py, .github/workflows/dependency-updates.yml,
# .github/dependabot.yml, and retired pin-owner absence.
set -u

# shellcheck source=tests/fm-tool-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-tool-helpers.sh"

DEP_UPDATES="$ROOT/bin/fm-dep-updates.py"
WORKFLOW="$ROOT/.github/workflows/dependency-updates.yml"
DEPENDABOT="$ROOT/.github/dependabot.yml"

assert_present "$DEP_UPDATES" "bin/fm-dep-updates.py is missing"
[ -x "$DEP_UPDATES" ] || fail "bin/fm-dep-updates.py must be executable"
assert_present "$WORKFLOW" ".github/workflows/dependency-updates.yml is missing"
assert_present "$DEPENDABOT" ".github/dependabot.yml is missing"

# Write the offline mock GitHub REST API server into <dir>/mock_github.py.
fm_dep_write_mock_server() {
  cat > "$1/mock_github.py" <<'PY'
import http.server
import json
import os
import sys
import urllib.parse

STATE_FILE = sys.argv[1]
REQ_LOG = sys.argv[2]
URL_FILE = sys.argv[3]

with open(STATE_FILE, "r", encoding="utf-8") as fh:
    STATE = json.load(fh)


def save_state():
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(STATE, fh, indent=2, sort_keys=True)
    os.replace(tmp, STATE_FILE)


def log_req(method, path, headers, body):
    rec = {
        "method": method,
        "path": path,
        "authorization": headers.get("Authorization", ""),
        "body": body,
    }
    with open(REQ_LOG, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec, sort_keys=True) + "\n")


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send_json(self, code, payload, extra_headers=None):
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b""
        return json.loads(raw.decode("utf-8")) if raw else {}

    def do_GET(self):
        log_req("GET", self.path, self.headers, None)
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        repo = STATE.get("repo", "MrGTV-love/firstmate")

        if parsed.path == f"/repos/{repo}/git/ref/heads/main":
            sha = STATE.get("main_sha", "a" * 40)
            self._send_json(200, {"ref": "refs/heads/main", "object": {"sha": sha}})
            return

        if parsed.path == f"/repos/{repo}/issues":
            page_num = int(qs.get("page", ["1"])[0])
            page_key = str(page_num)

            fail_cfg = STATE.get("fail_pages", {}).get(page_key)
            if fail_cfg and fail_cfg.get("remaining", 0) > 0:
                fail_cfg["remaining"] -= 1
                save_state()
                self._send_json(fail_cfg.get("status", 500), {"message": "injected failure"})
                return

            if page_key in STATE.get("malformed_pages", []):
                raw = b"{not-valid-json"
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return

            pages = STATE.get("pages")
            if pages is not None:
                idx = page_num - 1
                items = pages[idx] if 0 <= idx < len(pages) else []
                headers = {}
                if page_num < len(pages):
                    next_url = f"http://127.0.0.1:{self.server.server_port}/repos/{repo}/issues?state=open&per_page=100&page={page_num + 1}"
                    headers["Link"] = f'<{next_url}>; rel="next"'
                self._send_json(200, items, headers)
                return

            open_items = [
                it for it in STATE.get("issues", [])
                if it.get("state", "open") == "open"
            ]
            self._send_json(200, open_items)
            return

        self._send_json(404, {"message": f"unexpected GET {self.path}"})

    def do_POST(self):
        payload = self._read_json()
        log_req("POST", self.path, self.headers, payload)
        parsed = urllib.parse.urlparse(self.path)
        repo = STATE.get("repo", "MrGTV-love/firstmate")

        if parsed.path == f"/repos/{repo}/issues":
            num = STATE.get("next_number", 1)
            STATE["next_number"] = num + 1
            issue = {
                "number": num,
                "state": "open",
                "title": payload.get("title", ""),
                "body": payload.get("body", ""),
                "user": {"login": STATE.get("bot_login", "github-actions[bot]")},
            }
            STATE.setdefault("issues", []).append(issue)
            save_state()
            if STATE.get("drop_post_after_commit"):
                self.connection.close()
                return
            self._send_json(201, issue)
            return

        prefix = f"/repos/{repo}/issues/"
        if parsed.path.startswith(prefix) and parsed.path.endswith("/comments"):
            num = int(parsed.path[len(prefix):-len("/comments")])
            comment = {"issue_number": num, "body": payload.get("body", "")}
            STATE.setdefault("comments", []).append(comment)
            save_state()
            self._send_json(201, comment)
            return

        self._send_json(404, {"message": f"unexpected POST {self.path}"})

    def do_PATCH(self):
        payload = self._read_json()
        log_req("PATCH", self.path, self.headers, payload)
        parsed = urllib.parse.urlparse(self.path)
        repo = STATE.get("repo", "MrGTV-love/firstmate")
        prefix = f"/repos/{repo}/issues/"
        if parsed.path.startswith(prefix):
            num = int(parsed.path[len(prefix):])
            found = None
            for issue in STATE.get("issues", []):
                if issue.get("number") == num:
                    found = issue
                    break
            if found is None and STATE.get("pages") is not None:
                for page in STATE["pages"]:
                    for issue in page:
                        if issue.get("number") == num:
                            found = issue
                            break
            if found is None:
                self._send_json(404, {"message": f"issue {num} not found"})
                return
            for key in ("title", "body", "state"):
                if key in payload:
                    found[key] = payload[key]
            save_state()
            self._send_json(200, found)
            return

        self._send_json(404, {"message": f"unexpected PATCH {self.path}"})


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
tmp_url = URL_FILE + ".tmp"
with open(tmp_url, "w", encoding="utf-8") as fh:
    fh.write(f"http://127.0.0.1:{server.server_port}\n")
os.replace(tmp_url, URL_FILE)
server.serve_forever()
PY
}

FM_DEP_SERVER_PID=
FM_DEP_SERVER_URL=
fm_dep_server_start() {
  local dir=$1
  fm_dep_write_mock_server "$dir"
  : > "$dir/requests.jsonl"
  rm -f "$dir/server.url"
  python3 "$dir/mock_github.py" "$dir/state.json" "$dir/requests.jsonl" "$dir/server.url" 2>"$dir/server.err" &
  FM_DEP_SERVER_PID=$!
  fm_test_wait_until --while-alive "$FM_DEP_SERVER_PID" -- test -s "$dir/server.url" \
    || fail "mock GitHub server did not start: $(cat "$dir/server.err")"
  FM_DEP_SERVER_URL=$(cat "$dir/server.url")
}

fm_dep_server_stop() {
  if [ -n "${FM_DEP_SERVER_PID:-}" ]; then
    kill "$FM_DEP_SERVER_PID" 2>/dev/null || true
    wait "$FM_DEP_SERVER_PID" 2>/dev/null || true
    FM_DEP_SERVER_PID=
  fi
}

fm_dep_sync() {
  local url=$1
  shift
  FM_GITHUB_API_URL="$url" FM_DEP_UPDATES_RETRY_BACKOFF=0 GH_TOKEN="fake-gh-token" \
    python3 "$DEP_UPDATES" sync "$@"
}

test_create_behind_all_kinds_and_idempotent_noop() {
  local tmp out writes
  tmp=$(fm_test_tmproot fm-dep-create)
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "main_sha": "1111111111111111111111111111111111111111",
  "next_number": 10,
  "issues": [],
  "comments": []
}
JSON
  cat > "$tmp/latest.tsv" <<'TSV'
shellcheck	exact	0.11.0	0.12.0	behind	koalaman/shellcheck	https://github.com/koalaman/shellcheck/releases/tag/v0.12.0
actionlint	exact	1.7.12	2.0.0	behind	rhysd/actionlint	https://github.com/rhysd/actionlint/releases/tag/v2.0.0
pi-coding-agent	npm	0.67.68	0.68.0	behind	@earendil-works/pi-coding-agent	https://www.npmjs.com/package/@earendil-works/pi-coding-agent/v/0.68.0
treehouse	floor	3.1.7-fm.8759019	3.1.7	behind	MrGTV-love/treehouse	https://github.com/MrGTV-love/treehouse/releases/tag/v3.1.7
jq	verified	1.7.0	1.7.1	behind	jqlang/jq	https://github.com/jqlang/jq/releases/tag/jq-1.7.1
TSV
  fm_dep_server_start "$tmp"
  trap fm_dep_server_stop RETURN
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" \
    --repo MrGTV-love/firstmate \
    --head-sha 1111111111111111111111111111111111111111 \
    --input "$tmp/latest.tsv" 2>&1) || fail "create sync failed: $out"

  python3 - "$tmp/state.json" "$tmp/requests.jsonl" <<'PY' || fail "create assertions failed"
import json, sys
state = json.load(open(sys.argv[1]))
reqs = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
assert all(r["authorization"] == "Bearer fake-gh-token" for r in reqs), reqs
issues = {i["title"]: i for i in state["issues"]}
assert len(issues) == 5, issues.keys()

sc = issues["deps: shellcheck 0.11.0 -> 0.12.0"]
assert "<!-- fm-dep-update:id=shellcheck -->" in sc["body"].splitlines()
assert "verify-assets" in sc["body"] and "4 platform" in sc["body"]
assert "Major version bump" not in sc["body"]

al = issues["deps: actionlint 1.7.12 -> 2.0.0"]
assert "<!-- fm-dep-update:id=actionlint -->" in al["body"].splitlines()
assert "Major version bump" in al["body"]

pi = issues["deps: pi-coding-agent 0.67.68 -> 0.68.0"]
assert "<!-- fm-dep-update:id=pi-coding-agent -->" in pi["body"].splitlines()
assert "npm-before" in pi["body"] and "after every pinned npm release" in pi["body"] and "in the past" in pi["body"]

th = issues["deps: treehouse 3.1.7-fm.8759019 -> 3.1.7"]
assert "<!-- fm-dep-update:id=treehouse -->" in th["body"].splitlines()
assert "below the new floor" in th["body"]

jq = issues["deps: jq 1.7.0 -> 1.7.1"]
assert "<!-- fm-dep-update:id=jq -->" in jq["body"].splitlines()
assert "probe" in jq["body"]
PY

  # Re-running with identical TSV must perform zero POST/PATCH writes.
  : > "$tmp/requests.jsonl"
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" \
    --repo MrGTV-love/firstmate \
    --head-sha 1111111111111111111111111111111111111111 \
    --input "$tmp/latest.tsv" 2>&1) || fail "idempotent re-sync failed: $out"
  writes=$(python3 -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)["method"] in ("POST","PATCH")))' "$tmp/requests.jsonl")
  [ "$writes" = 0 ] || fail "idempotent re-sync performed $writes writes: $(cat "$tmp/requests.jsonl")"
  fm_dep_server_stop
  pass "behind creates issues with kind-specific instructions and major-bump callout, and re-running is an idempotent no-op"
}

test_update_on_newer_release_and_dedupe() {
  local tmp out
  tmp=$(fm_test_tmproot fm-dep-update-dedupe)
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "next_number": 30,
  "issues": [
    {
      "number": 25,
      "state": "open",
      "title": "deps: shellcheck 0.11.0 -> 0.12.0",
      "body": "<!-- fm-dep-update:id=shellcheck -->\n\nold dup",
      "user": {"login": "github-actions[bot]"}
    },
    {
      "number": 10,
      "state": "open",
      "title": "deps: shellcheck 0.11.0 -> 0.12.0",
      "body": "<!-- fm-dep-update:id=shellcheck -->\n\nold primary",
      "user": {"login": "github-actions[bot]"}
    }
  ],
  "comments": []
}
JSON
  printf 'shellcheck\texact\t0.11.0\t0.13.0\tbehind\tkoalaman/shellcheck\thttps://github.com/koalaman/shellcheck/releases/tag/v0.13.0\n' \
    > "$tmp/latest.tsv"
  fm_dep_server_start "$tmp"
  trap fm_dep_server_stop RETURN
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$tmp/latest.tsv" 2>&1) \
    || fail "update+dedupe sync failed: $out"
  python3 - "$tmp/state.json" "$tmp/requests.jsonl" <<'PY' || fail "update+dedupe assertions failed"
import json, sys
state = json.load(open(sys.argv[1]))
reqs = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
assert not any(r["method"] == "POST" and r["path"].endswith("/issues") for r in reqs), reqs
by_num = {i["number"]: i for i in state["issues"]}
assert by_num[10]["state"] == "open"
assert by_num[10]["title"] == "deps: shellcheck 0.11.0 -> 0.13.0"
assert "0.13.0" in by_num[10]["body"]
assert by_num[25]["state"] == "closed"
assert any(c["issue_number"] == 25 and "#10" in c["body"] for c in state["comments"]), state["comments"]
PY
  fm_dep_server_stop
  pass "sync updates the lowest-numbered owned issue on a newer release and closes higher-numbered duplicates pointing to it"
}

test_close_current_and_ahead_and_preserve_unknown() {
  local tmp out
  tmp=$(fm_test_tmproot fm-dep-close)
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "next_number": 20,
  "issues": [
    {
      "number": 11,
      "state": "open",
      "title": "deps: shellcheck 0.11.0 -> 0.12.0",
      "body": "<!-- fm-dep-update:id=shellcheck -->\n",
      "user": {"login": "github-actions[bot]"}
    },
    {
      "number": 12,
      "state": "open",
      "title": "deps: actionlint 1.7.12 -> 1.8.0",
      "body": "<!-- fm-dep-update:id=actionlint -->\n",
      "user": {"login": "github-actions[bot]"}
    },
    {
      "number": 13,
      "state": "open",
      "title": "deps: treehouse 3.1.7 -> 3.2.0",
      "body": "<!-- fm-dep-update:id=treehouse -->\n",
      "user": {"login": "github-actions[bot]"}
    }
  ],
  "comments": []
}
JSON
  cat > "$tmp/latest.tsv" <<'TSV'
shellcheck	exact	0.12.0	0.12.0	current	koalaman/shellcheck	https://github.com/koalaman/shellcheck/releases/tag/v0.12.0
actionlint	exact	1.8.0	1.7.12	ahead	rhysd/actionlint	https://github.com/rhysd/actionlint/releases/tag/v1.7.12
treehouse	floor	3.1.7	-	unknown	MrGTV-love/treehouse	-
TSV
  fm_dep_server_start "$tmp"
  trap fm_dep_server_stop RETURN
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$tmp/latest.tsv" 2>&1) \
    || fail "close/preserve sync failed: $out"
  assert_contains "$out" "warning: status for treehouse is unknown" "unknown warning was not logged to stderr"
  python3 - "$tmp/state.json" "$tmp/requests.jsonl" <<'PY' || fail "close/preserve assertions failed"
import json, sys
state = json.load(open(sys.argv[1]))
reqs = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
by_num = {i["number"]: i for i in state["issues"]}
assert by_num[11]["state"] == "closed"
assert by_num[12]["state"] == "closed"
assert by_num[13]["state"] == "open"
assert not any("/issues/13" in r["path"] for r in reqs), reqs
c11 = [c["body"] for c in state["comments"] if c["issue_number"] == 11]
c12 = [c["body"] for c in state["comments"] if c["issue_number"] == 12]
assert len(c11) == 1 and "0.12.0" in c11[0] and "bin/fm-tools.tsv" in c11[0], c11
assert len(c12) == 1 and "ahead" in c12[0] and "without recording a landed bump" in c12[0], c12
PY
  fm_dep_server_stop
  pass "current closes with landed-version comment, ahead closes noting upstream retraction/yank, and unknown preserves open issues"
}

test_pr_exclusion_and_human_spoofed_marker_ignored() {
  local tmp out
  tmp=$(fm_test_tmproot fm-dep-ownership)
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "next_number": 5,
  "issues": [
    {
      "number": 1,
      "state": "open",
      "title": "PR carrying marker",
      "body": "<!-- fm-dep-update:id=shellcheck -->\n",
      "user": {"login": "github-actions[bot]"},
      "pull_request": {"url": "https://api.github.com/repos/MrGTV-love/firstmate/pulls/1"}
    },
    {
      "number": 2,
      "state": "open",
      "title": "Human spoof carrying marker",
      "body": "<!-- fm-dep-update:id=shellcheck -->\n",
      "user": {"login": "outside-contributor"}
    }
  ],
  "comments": []
}
JSON
  printf 'shellcheck\texact\t0.11.0\t0.12.0\tbehind\tkoalaman/shellcheck\thttps://github.com/koalaman/shellcheck/releases/tag/v0.12.0\n' \
    > "$tmp/latest.tsv"
  fm_dep_server_start "$tmp"
  trap fm_dep_server_stop RETURN
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$tmp/latest.tsv" 2>&1) \
    || fail "ownership sync failed: $out"
  python3 - "$tmp/state.json" "$tmp/requests.jsonl" <<'PY' || fail "ownership assertions failed"
import json, sys
state = json.load(open(sys.argv[1]))
reqs = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
assert not any("/issues/1" in r["path"] or "/issues/2" in r["path"] for r in reqs), reqs
by_num = {i["number"]: i for i in state["issues"]}
assert by_num[1]["state"] == "open" and by_num[2]["state"] == "open"
assert 5 in by_num and by_num[5]["title"] == "deps: shellcheck 0.11.0 -> 0.12.0"
PY
  # Now verify closing on current also ignores #1 and #2 and closes only #5.
  printf 'shellcheck\texact\t0.12.0\t0.12.0\tcurrent\tkoalaman/shellcheck\thttps://github.com/koalaman/shellcheck/releases/tag/v0.12.0\n' \
    > "$tmp/latest.tsv"
  : > "$tmp/requests.jsonl"
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$tmp/latest.tsv" 2>&1) \
    || fail "ownership close sync failed: $out"
  python3 - "$tmp/state.json" "$tmp/requests.jsonl" <<'PY' || fail "ownership close assertions failed"
import json, sys
state = json.load(open(sys.argv[1]))
reqs = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
assert not any("/issues/1" in r["path"] or "/issues/2" in r["path"] for r in reqs), reqs
by_num = {i["number"]: i for i in state["issues"]}
assert by_num[1]["state"] == "open" and by_num[2]["state"] == "open"
assert by_num[5]["state"] == "closed"
PY
  fm_dep_server_stop
  pass "PR records and human-authored issues carrying the marker are ignored on both create and close"
}

test_pagination_page_two_match_and_transient_get_retry() {
  local tmp out
  tmp=$(fm_test_tmproot fm-dep-page2)
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "next_number": 99,
  "fail_pages": {"2": {"status": 503, "remaining": 1}},
  "pages": [
    [
      {
        "number": 1,
        "state": "open",
        "title": "unrelated issue",
        "body": "nothing here",
        "user": {"login": "someone"}
      }
    ],
    [
      {
        "number": 42,
        "state": "open",
        "title": "deps: shellcheck 0.11.0 -> 0.12.0",
        "body": "<!-- fm-dep-update:id=shellcheck -->\n\nold body",
        "user": {"login": "github-actions[bot]"}
      }
    ]
  ],
  "issues": [],
  "comments": []
}
JSON
  printf 'shellcheck\texact\t0.11.0\t0.13.0\tbehind\tkoalaman/shellcheck\thttps://github.com/koalaman/shellcheck/releases/tag/v0.13.0\n' \
    > "$tmp/latest.tsv"
  fm_dep_server_start "$tmp"
  trap fm_dep_server_stop RETURN
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$tmp/latest.tsv" 2>&1) \
    || fail "page-2 sync failed: $out"
  python3 - "$tmp/state.json" "$tmp/requests.jsonl" <<'PY' || fail "page-2 assertions failed"
import json, sys
state = json.load(open(sys.argv[1]))
reqs = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
page2_gets = [r for r in reqs if r["method"] == "GET" and "page=2" in r["path"]]
assert len(page2_gets) == 2, page2_gets
assert not any(r["method"] == "POST" for r in reqs), reqs
assert any(r["method"] == "PATCH" and r["path"].endswith("/issues/42") for r in reqs), reqs
assert state["pages"][1][0]["title"] == "deps: shellcheck 0.11.0 -> 0.13.0"
PY
  fm_dep_server_stop
  pass "Link rel=next pagination retries transient 5xx GETs and matches an existing issue on page 2 without duplicating it"
}

test_pagination_page_two_failure_zero_writes() {
  local tmp out rc writes
  tmp=$(fm_test_tmproot fm-dep-page2-fail)
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "next_number": 50,
  "fail_pages": {"2": {"status": 500, "remaining": 10}},
  "pages": [
    [{"number": 1, "state": "open", "title": "other", "body": "", "user": {"login": "x"}}],
    []
  ],
  "issues": [],
  "comments": []
}
JSON
  printf 'shellcheck\texact\t0.11.0\t0.12.0\tbehind\tkoalaman/shellcheck\thttps://github.com/koalaman/shellcheck/releases/tag/v0.12.0\n' \
    > "$tmp/latest.tsv"
  fm_dep_server_start "$tmp"
  trap fm_dep_server_stop RETURN
  rc=0
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$tmp/latest.tsv" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "page-2 persistent 500 unexpectedly succeeded: $out"
  writes=$(python3 -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)["method"] in ("POST","PATCH")))' "$tmp/requests.jsonl")
  [ "$writes" = 0 ] || fail "page-2 failure performed $writes writes"
  fm_dep_server_stop

  # Also verify malformed JSON on page 2 fails closed with zero writes.
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "next_number": 50,
  "malformed_pages": ["2"],
  "pages": [
    [{"number": 1, "state": "open", "title": "other", "body": "", "user": {"login": "x"}}],
    []
  ],
  "issues": [],
  "comments": []
}
JSON
  fm_dep_server_start "$tmp"
  rc=0
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$tmp/latest.tsv" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "page-2 malformed JSON unexpectedly succeeded: $out"
  writes=$(python3 -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)["method"] in ("POST","PATCH")))' "$tmp/requests.jsonl")
  [ "$writes" = 0 ] || fail "page-2 malformed JSON performed $writes writes"
  fm_dep_server_stop
  pass "a failing or malformed page 2 aborts closed with zero writes"
}

test_dropped_post_response_does_not_replay() {
  local tmp out rc posts
  tmp=$(fm_test_tmproot fm-dep-drop-post)
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "next_number": 7,
  "drop_post_after_commit": true,
  "issues": [],
  "comments": []
}
JSON
  printf 'shellcheck\texact\t0.11.0\t0.12.0\tbehind\tkoalaman/shellcheck\thttps://github.com/koalaman/shellcheck/releases/tag/v0.12.0\n' \
    > "$tmp/latest.tsv"
  fm_dep_server_start "$tmp"
  trap fm_dep_server_stop RETURN
  rc=0
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$tmp/latest.tsv" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "dropped POST response unexpectedly succeeded: $out"
  assert_contains "$out" "refusing to replay" "dropped POST error did not state no replay"
  posts=$(python3 -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)["method"] == "POST"))' "$tmp/requests.jsonl")
  [ "$posts" = 1 ] || fail "dropped POST was replayed ($posts POSTs received, expected 1)"
  fm_dep_server_stop
  pass "a committed POST whose response drops exits non-zero without replaying"
}

test_writer_guard_refuses_fork_feature_ref_and_stale_rerun() {
  local tmp out rc total writes
  tmp=$(fm_test_tmproot fm-dep-guard)
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "main_sha": "2222222222222222222222222222222222222222",
  "next_number": 1,
  "issues": [],
  "comments": []
}
JSON
  printf 'shellcheck\texact\t0.11.0\t0.12.0\tbehind\tkoalaman/shellcheck\thttps://github.com/koalaman/shellcheck/releases/tag/v0.12.0\n' \
    > "$tmp/latest.tsv"
  fm_dep_server_start "$tmp"
  trap fm_dep_server_stop RETURN

  # Fork / template copy repo mismatch -> refused before any API call.
  rc=0
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo somefork/firstmate --input "$tmp/latest.tsv" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fork repo was accepted: $out"
  assert_contains "$out" "writer guard refused" "fork refusal did not name writer guard"

  # Non-default git ref -> refused before any API call.
  rc=0
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --git-ref refs/heads/feat/test --input "$tmp/latest.tsv" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "feature ref was accepted: $out"
  assert_contains "$out" "writer guard refused" "feature-ref refusal did not name writer guard"

  total=$(grep -c . "$tmp/requests.jsonl" || true)
  [ "$total" = 0 ] || fail "fork/feature-ref guard still called API ($total requests)"

  # Stale rerun SHA -> fetches refs/heads/main, detects mismatch, zero writes.
  rc=0
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate \
    --head-sha 1111111111111111111111111111111111111111 --input "$tmp/latest.tsv" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "stale rerun head SHA was accepted: $out"
  assert_contains "$out" "does not match live" "stale rerun refusal did not explain SHA mismatch"
  writes=$(python3 -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if l.strip() and json.loads(l)["method"] in ("POST","PATCH")))' "$tmp/requests.jsonl")
  [ "$writes" = 0 ] || fail "stale rerun performed $writes writes"
  fm_dep_server_stop
  pass "writer guard rejects fork repo, non-default ref, and stale rerun SHA with zero writes"
}

test_malformed_duplicate_and_contradictory_tsv_refused() {
  local tmp out rc total bad
  tmp=$(fm_test_tmproot fm-dep-bad-tsv)
  cat > "$tmp/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "next_number": 1,
  "issues": [],
  "comments": []
}
JSON
  fm_dep_server_start "$tmp"
  trap fm_dep_server_stop RETURN

  : > "$tmp/empty.tsv"
  printf 'shellcheck\texact\t0.11.0\t0.12.0\tbehind\tkoalaman/shellcheck\n' > "$tmp/sixcols.tsv"
  printf 'shellcheck\texact\t0.11.0\t0.12.0\tbogus\tkoalaman/shellcheck\thttps://example.com\n' > "$tmp/badstatus.tsv"
  printf 'shellcheck\texact\t0.11.0\t0.12.0\tbehind\tkoalaman/shellcheck\thttps://example.com/1\nshellcheck\texact\t0.11.0\t0.13.0\tbehind\tkoalaman/shellcheck\thttps://example.com/2\n' > "$tmp/dup.tsv"
  printf 'shellcheck\texact\t0.12.0\t0.12.0\tbehind\tkoalaman/shellcheck\thttps://example.com/1\n' > "$tmp/contra-behind.tsv"
  printf 'shellcheck\texact\t0.11.0\t0.12.0\tcurrent\tkoalaman/shellcheck\thttps://example.com/1\n' > "$tmp/contra-current.tsv"
  printf 'shellcheck\texact\t0.11.0\t0.12.0\tahead\tkoalaman/shellcheck\thttps://example.com/1\n' > "$tmp/contra-ahead.tsv"

  for bad in empty.tsv sixcols.tsv badstatus.tsv dup.tsv contra-behind.tsv contra-current.tsv contra-ahead.tsv; do
    rc=0
    out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$tmp/$bad" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "invalid TSV $bad was accepted: $out"
  done
  total=$(grep -c . "$tmp/requests.jsonl" || true)
  [ "$total" = 0 ] || fail "invalid TSV still made $total API calls"
  fm_dep_server_stop
  pass "empty, malformed, duplicate-ID, and contradictory TSV inputs are rejected before any API call"
}

test_end_to_end_latest_tsv_handoff() {
  local w out rc
  w=$(fm_tool_test_world e2e-handoff)
  fm_tool_publish "$w" shellcheck 0.11.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$w" actionlint 1.7.12 actionlint tar.gz actionlint
  printf '{"tag_name":"v0.12.0"}\n' > "$w/store/latest-fixture-shellcheck.json"
  # Leave actionlint missing so it resolves to unknown and exercises partial-success handoff.
  rc=0
  fm_tool_in "$w" "$TOOL" latest --format tsv > "$w/latest.tsv" 2>"$w/latest.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "fm-tool.sh latest --format tsv failed (rc $rc): $(cat "$w/latest.err")"

  cat > "$w/state.json" <<'JSON'
{
  "repo": "MrGTV-love/firstmate",
  "next_number": 5,
  "issues": [
    {
      "number": 3,
      "state": "open",
      "title": "deps: actionlint 1.7.12 -> 1.8.0",
      "body": "<!-- fm-dep-update:id=actionlint -->\n",
      "user": {"login": "github-actions[bot]"}
    }
  ],
  "comments": []
}
JSON
  fm_dep_server_start "$w"
  trap fm_dep_server_stop RETURN
  out=$(fm_dep_sync "$FM_DEP_SERVER_URL" --repo MrGTV-love/firstmate --input "$w/latest.tsv" 2>&1) \
    || fail "end-to-end sync failed: $out"
  python3 - "$w/state.json" <<'PY' || fail "end-to-end assertions failed"
import json, sys
state = json.load(open(sys.argv[1]))
by_num = {i["number"]: i for i in state["issues"]}
assert by_num[3]["state"] == "open"
assert by_num[5]["title"] == "deps: shellcheck 0.11.0 -> 0.12.0"
assert "https://github.com/fixture/shellcheck/releases/tag/v0.12.0" in by_num[5]["body"]
PY
  fm_dep_server_stop
  pass "real fm-tool.sh latest --format tsv output feeds directly into fm-dep-updates.py sync"
}

test_workflow_dependabot_and_retired_paths_contract() {
  local retired found_retired_wf=0
  command -v ruby >/dev/null 2>&1 || fail "ruby is required to parse YAML contracts"
  ruby -ryaml - "$DEPENDABOT" "$WORKFLOW" <<'RUBY' || fail "YAML contract check failed"
dep = YAML.load_file(ARGV[0])
raise "dependabot version must be 2" unless dep["version"] == 2
updates = dep.fetch("updates")
ga = updates.find { |u| u["package-ecosystem"] == "github-actions" && u["directory"] == "/" }
raise "dependabot must configure weekly Monday github-actions at /" \
  unless ga && ga.fetch("schedule")["interval"] == "weekly" && ga.fetch("schedule")["day"] == "monday"

wf = YAML.load_file(ARGV[1])
on_cfg = wf.fetch(true)
raise "workflow must trigger on schedule and workflow_dispatch" \
  unless on_cfg.key?("schedule") && on_cfg.key?("workflow_dispatch")
perms = wf.fetch("permissions")
raise "workflow permissions must be contents: read and issues: write" \
  unless perms["contents"] == "read" && perms["issues"] == "write"
conc = wf.fetch("concurrency")
raise "workflow concurrency must serialize dependency-updates without cancelling" \
  unless conc["group"] == "dependency-updates" && conc["cancel-in-progress"] == false
job = wf.fetch("jobs").fetch("sync")
raise "job timeout-minutes must be 5" unless job["timeout-minutes"] == 5
cond = job.fetch("if").to_s
raise "job if must guard MrGTV-love/firstmate and refs/heads/main" \
  unless cond.include?("github.repository == 'MrGTV-love/firstmate'") && cond.include?("github.ref == 'refs/heads/main'")
checkout = job.fetch("steps").find { |s| s.fetch("uses", "").start_with?("actions/checkout@") }
raise "checkout step must pin ref: main" unless checkout && checkout.fetch("with", {})["ref"] == "main"
RUBY

  while IFS= read -r retired; do
    [ -n "$retired" ] || continue
    [ ! -e "$ROOT/$retired" ] || fail "retired path still exists on disk: $retired"
    [ -z "$(git -C "$ROOT" ls-files -- "$retired" 2>/dev/null)" ] \
      || fail "retired path is still tracked in git: $retired"
    case "$retired" in
      .github/workflows/*) found_retired_wf=1 ;;
    esac
  done <<EOF
$(FM_TOOLS_FILE="$ROOT/bin/fm-tools.tsv" fm_tool_retired)
EOF
  [ "$found_retired_wf" -eq 1 ] || fail "bin/fm-tools.tsv lists no retired workflow path"
  pass "dependency-updates.yml, dependabot.yml, and retired workflow removal satisfy the contract"
}

fm_dep_updates_test_cases=(
test_create_behind_all_kinds_and_idempotent_noop
test_update_on_newer_release_and_dedupe
test_close_current_and_ahead_and_preserve_unknown
test_pr_exclusion_and_human_spoofed_marker_ignored
test_pagination_page_two_match_and_transient_get_retry
test_pagination_page_two_failure_zero_writes
test_dropped_post_response_does_not_replay
test_writer_guard_refuses_fork_feature_ref_and_stale_rerun
test_malformed_duplicate_and_contradictory_tsv_refused
test_end_to_end_latest_tsv_handoff
test_workflow_dependabot_and_retired_paths_contract
)
fm_test_run_cases "${fm_dep_updates_test_cases[@]}" -- "$@"
