#!/usr/bin/env python3
"""fm-dep-updates.py - reconcile GitHub dependency update tracking issues.

Consumes TSV output from `bin/fm-tool.sh latest --format tsv` and keeps one
bot-authored GitHub tracking issue per behind tool on the canonical repository.

Usage:
  fm-dep-updates.py sync --repo <owner/repo> --input <path>
      [--expected-repo MrGTV-love/firstmate]
      [--git-ref refs/heads/main]
      [--head-sha <sha>]
      [--owner-login github-actions[bot]]
      [--dry-run]

Environment:
  GH_TOKEN / GITHUB_TOKEN        Bearer token for GitHub REST API calls.
  FM_GITHUB_API_URL              Override API base URL (default https://api.github.com).
  FM_DEP_UPDATES_RETRY_BACKOFF   Seconds between GET retries (default 0).
"""

import argparse
import http.client
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from typing import Dict, List, Optional, Tuple

DEFAULT_API_URL = "https://api.github.com"
DEFAULT_EXPECTED_REPO = "MrGTV-love/firstmate"
DEFAULT_GIT_REF = "refs/heads/main"
DEFAULT_OWNER_LOGIN = "github-actions[bot]"
# defaults-lint: allow reason=bounded-transient-get-retries-no-write-replay expires=2027-01-07 approved-by=MrGTV-love
GET_MAX_ATTEMPTS = 3

# measured: value=15 date=2026-12-07 host=Mac-Studio.local margin=30x (GitHub REST API single-page GET/POST/PATCH round-trip is <0.5s)
HTTP_TIMEOUT_SECS = 15  # defaults-lint: allow reason=measured-30x-github-api-single-call-timeout expires=2027-01-07 approved-by=MrGTV-love

VALID_KINDS = frozenset({"exact", "floor", "npm", "verified"})
VALID_STATUSES = frozenset({"current", "behind", "ahead", "unknown"})
TOOL_ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
MARKER_RE = re.compile(r"^<!-- fm-dep-update:id=([A-Za-z0-9._-]+) -->$")
LINK_NEXT_RE = re.compile(r'<([^>]+)>\s*;\s*[^,]*\brel\s*=\s*"?next"?')
SEMVER_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)"
    r"(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?"
    r"(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?$"
)


@dataclass(frozen=True)
class ToolStatusRow:
    tool_id: str
    kind: str
    current: str
    latest: str
    status: str
    release_repo: str
    release_url: str


class ApiError(RuntimeError):
    """Non-recoverable GitHub REST API error."""


def err(msg: str) -> None:
    print(f"fm-dep-updates.py: {msg}", file=sys.stderr)


def parse_semver(raw: str) -> Optional[Tuple[Tuple[int, int, int], List[str]]]:
    m = SEMVER_RE.match(raw)
    if not m:
        return None
    core = (int(m.group(1)), int(m.group(2)), int(m.group(3)))
    pre = m.group(4).split(".") if m.group(4) is not None else []
    return core, pre


def cmp_semver(
    a: Tuple[Tuple[int, int, int], List[str]],
    b: Tuple[Tuple[int, int, int], List[str]],
) -> int:
    if a[0] != b[0]:
        return -1 if a[0] < b[0] else 1
    pre_a, pre_b = a[1], b[1]
    if not pre_a and not pre_b:
        return 0
    if not pre_a:
        return 1
    if not pre_b:
        return -1
    for ia, ib in zip(pre_a, pre_b):
        if ia == ib:
            continue
        na = ia.isdigit()
        nb = ib.isdigit()
        if na and nb:
            va, vb = int(ia), int(ib)
            if va != vb:
                return -1 if va < vb else 1
        elif na != nb:
            return -1 if na else 1
        else:
            return -1 if ia < ib else 1
    if len(pre_a) != len(pre_b):
        return -1 if len(pre_a) < len(pre_b) else 1
    return 0


def parse_tsv(text: str, source_name: str) -> List[ToolStatusRow]:
    rows: List[ToolStatusRow] = []
    seen_ids = set()
    lines = text.splitlines()
    if not lines:
        raise ValueError(f"{source_name}: input TSV is empty")

    for lineno, raw_line in enumerate(lines, start=1):
        line = raw_line.rstrip("\r")
        fields = line.split("\t")
        if len(fields) != 7:
            raise ValueError(
                f"{source_name}:{lineno}: expected 7 tab-separated fields, got {len(fields)}"
            )
        if any(not f for f in fields):
            raise ValueError(f"{source_name}:{lineno}: empty field in TSV row")
        tool_id, kind, current, latest, status, release_repo, release_url = fields

        if not TOOL_ID_RE.match(tool_id):
            raise ValueError(f"{source_name}:{lineno}: invalid tool id {tool_id!r}")
        if tool_id in seen_ids:
            raise ValueError(f"{source_name}:{lineno}: duplicate tool id {tool_id!r}")
        seen_ids.add(tool_id)

        if kind not in VALID_KINDS:
            raise ValueError(f"{source_name}:{lineno}: invalid kind {kind!r}")
        if status not in VALID_STATUSES:
            raise ValueError(f"{source_name}:{lineno}: invalid status {status!r}")

        if status == "unknown":
            if latest != "-" or release_url != "-":
                raise ValueError(
                    f"{source_name}:{lineno}: unknown row must use '-' for latest and release_url"
                )
        else:
            current_sv = parse_semver(current)
            latest_sv = parse_semver(latest)
            if current_sv is None or latest_sv is None:
                raise ValueError(
                    f"{source_name}:{lineno}: invalid SemVer version ({current!r} vs {latest!r}) for status {status!r}"
                )
            if not (release_url.startswith("https://") or release_url.startswith("http://")):
                raise ValueError(
                    f"{source_name}:{lineno}: invalid release URL {release_url!r}"
                )
            order = cmp_semver(current_sv, latest_sv)
            expected_status = "behind" if order < 0 else ("ahead" if order > 0 else "current")
            if status != expected_status:
                raise ValueError(
                    f"{source_name}:{lineno}: contradictory status {status!r} for {current} vs {latest} (expected {expected_status!r})"
                )

        rows.append(
            ToolStatusRow(
                tool_id=tool_id,
                kind=kind,
                current=current,
                latest=latest,
                status=status,
                release_repo=release_repo,
                release_url=release_url,
            )
        )

    return rows


def parse_next_link(link_header: Optional[str], base_url: str) -> Optional[str]:
    if not link_header:
        return None
    for part in link_header.split(","):
        m = LINK_NEXT_RE.search(part)
        if m:
            url = m.group(1).strip()
            return urllib.parse.urljoin(base_url, url)
    return None


class GitHubClient:
    def __init__(
        self,
        api_base: str,
        token: str,
        dry_run: bool = False,
        retry_backoff: float = 1.0,
    ) -> None:
        self.api_base = api_base.rstrip("/")
        self.token = token
        self.dry_run = dry_run
        self.retry_backoff = max(0.0, retry_backoff)

    def _headers(self, has_body: bool = False) -> Dict[str, str]:
        headers = {
            "Accept": "application/vnd.github+json",
            "User-Agent": "firstmate-dep-updates",
        }
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        if has_body:
            headers["Content-Type"] = "application/json"
        return headers

    def get_json(self, url: str) -> Tuple[object, Dict[str, str]]:
        """Perform a GET request with bounded retries on 5xx and transport errors."""
        last_error: Optional[str] = None
        for attempt in range(1, GET_MAX_ATTEMPTS + 1):
            req = urllib.request.Request(url, headers=self._headers(), method="GET")
            try:
                with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SECS) as resp:
                    status = resp.getcode()
                    raw = resp.read()
                    resp_headers = {k.lower(): v for k, v in resp.headers.items()}
                if status < 200 or status >= 300:
                    raise ApiError(f"GET {url} returned HTTP {status}")
                try:
                    data = json.loads(raw.decode("utf-8"))
                except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                    raise ApiError(f"GET {url} returned invalid JSON: {exc}") from exc
                return data, resp_headers
            except urllib.error.HTTPError as exc:
                if 500 <= exc.code < 600 and attempt < GET_MAX_ATTEMPTS:
                    last_error = f"HTTP {exc.code}"
                    if self.retry_backoff > 0:
                        time.sleep(self.retry_backoff * attempt)
                    continue
                raise ApiError(f"GET {url} failed with HTTP {exc.code}") from exc
            except (
                urllib.error.URLError,
                http.client.HTTPException,
                TimeoutError,
                OSError,
            ) as exc:
                if attempt < GET_MAX_ATTEMPTS:
                    last_error = str(exc)
                    if self.retry_backoff > 0:
                        time.sleep(self.retry_backoff * attempt)
                    continue
                raise ApiError(f"GET {url} transport error: {exc}") from exc
        raise ApiError(f"GET {url} failed after {GET_MAX_ATTEMPTS} attempts ({last_error})")

    def write_json(self, method: str, path: str, payload: Dict[str, object]) -> object:
        """Perform a POST or PATCH write ONCE. Never replay on failure."""
        url = f"{self.api_base}{path}"
        if self.dry_run:
            err(f"[dry-run] {method} {path} payload={json.dumps(payload, sort_keys=True)}")
            return {}
        body = json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(
            url, data=body, headers=self._headers(has_body=True), method=method
        )
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SECS) as resp:
                status = resp.getcode()
                raw = resp.read()
            if status < 200 or status >= 300:
                raise ApiError(
                    f"{method} {url} returned HTTP {status}; refusing to replay write"
                )
            try:
                return json.loads(raw.decode("utf-8")) if raw else {}
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                raise ApiError(
                    f"{method} {url} returned invalid JSON ({exc}); refusing to replay write"
                ) from exc
        except urllib.error.HTTPError as exc:
            raise ApiError(
                f"{method} {url} failed with HTTP {exc.code}; refusing to replay write"
            ) from exc
        except (
            urllib.error.URLError,
            http.client.HTTPException,
            TimeoutError,
            OSError,
        ) as exc:
            raise ApiError(
                f"{method} {url} transport error ({exc}); refusing to replay ambiguous write"
            ) from exc

    def fetch_main_head_sha(self, repo: str) -> str:
        url = f"{self.api_base}/repos/{repo}/git/ref/heads/main"
        data, _ = self.get_json(url)
        if not isinstance(data, dict):
            raise ApiError(f"GET {url} returned unexpected payload (not a JSON object)")
        obj = data.get("object")
        if not isinstance(obj, dict) or not isinstance(obj.get("sha"), str) or not obj["sha"]:
            raise ApiError(f"GET {url} missing object.sha")
        return obj["sha"]

    def list_open_issues(self, repo: str) -> List[Dict[str, object]]:
        url: Optional[str] = f"{self.api_base}/repos/{repo}/issues?state=open&per_page=100"
        seen_urls = set()
        issues: List[Dict[str, object]] = []
        while url is not None:
            if url in seen_urls:
                raise ApiError(f"pagination cycle detected at {url}")
            seen_urls.add(url)
            page, headers = self.get_json(url)
            if not isinstance(page, list):
                raise ApiError(f"GET {url} returned non-list payload")
            for item in page:
                if not isinstance(item, dict):
                    raise ApiError(f"GET {url} returned non-object issue record")
                issues.append(item)
            url = parse_next_link(headers.get("link"), url)
        return issues


def extract_owned_marker(issue: Dict[str, object], owner_login: str) -> Optional[str]:
    """Return tool_id iff record is an issue (not PR), owned by owner_login, with one exact marker line."""
    if "pull_request" in issue:
        return None
    user = issue.get("user")
    if not isinstance(user, dict) or user.get("login") != owner_login:
        return None
    number = issue.get("number")
    if not isinstance(number, int) or isinstance(number, bool):
        return None
    body = issue.get("body")
    if not isinstance(body, str):
        return None
    found = set()
    for line in body.splitlines():
        m = MARKER_RE.match(line.rstrip("\r"))
        if m:
            found.add(m.group(1))
    if len(found) != 1:
        return None
    return next(iter(found))


def index_owned_issues(
    issues: List[Dict[str, object]], owner_login: str
) -> Dict[str, List[Dict[str, object]]]:
    by_id: Dict[str, List[Dict[str, object]]] = {}
    for issue in issues:
        tool_id = extract_owned_marker(issue, owner_login)
        if tool_id is None:
            continue
        by_id.setdefault(tool_id, []).append(issue)
    for bucket in by_id.values():
        bucket.sort(key=lambda item: int(item["number"]))  # type: ignore[arg-type]
    return by_id


def bump_instructions(row: ToolStatusRow) -> str:
    if row.kind == "exact":
        return (
            f"Update the `tool` row and all 4 platform `asset` rows (name, member, archive sha256, and binary sha256) "
            f"for `{row.tool_id}` in `bin/fm-tools.tsv`, then run `bin/fm-tool.sh verify-assets` before pushing."
        )
    if row.kind == "npm":
        return (
            f"Update the `tool` row for `{row.tool_id}` in `bin/fm-tools.tsv`, and advance `npm-before` only when needed "
            f"so it stays after every pinned npm release and already in the past."
        )
    if row.kind == "floor":
        return (
            f"Update the `tool` row for `{row.tool_id}` in `bin/fm-tools.tsv` and remove any compatibility code "
            f"for versions below the new floor."
        )
    return (
        f"Re-verify the `{row.tool_id}` probe against `{row.latest}` and update the `tool` row in `bin/fm-tools.tsv`."
    )


def render_issue(row: ToolStatusRow) -> Tuple[str, str]:
    title = f"deps: {row.tool_id} {row.current} -> {row.latest}"
    current_sv = parse_semver(row.current)
    latest_sv = parse_semver(row.latest)
    major_callout = ""
    if current_sv is not None and latest_sv is not None and latest_sv[0][0] > current_sv[0][0]:
        major_callout = (
            f"\n**Major version bump:** `{row.current}` -> `{row.latest}` crosses a major version boundary; "
            f"review upstream breaking changes before updating.\n"
        )
    body = (
        f"<!-- fm-dep-update:id={row.tool_id} -->\n\n"
        f"A newer upstream release is available for `{row.tool_id}`.\n\n"
        f"- Tool: `{row.tool_id}`\n"
        f"- Kind: `{row.kind}`\n"
        f"- Current version: `{row.current}`\n"
        f"- Latest version: `{row.latest}`\n"
        f"- Upstream: `{row.release_repo}`\n"
        f"- Release: {row.release_url}\n"
        f"{major_callout}\n"
        f"## Bump instructions\n\n"
        f"{bump_instructions(row)}\n"
    )
    return title, body


def reconcile(
    client: GitHubClient,
    repo: str,
    rows: List[ToolStatusRow],
    owned_by_id: Dict[str, List[Dict[str, object]]],
) -> None:
    for row in rows:
        matches = owned_by_id.get(row.tool_id, [])

        if row.status == "unknown":
            err(
                f"warning: status for {row.tool_id} is unknown; preserving "
                f"{len(matches)} open tracking issue(s) untouched"
            )
            continue

        if row.status == "behind":
            title, body = render_issue(row)
            if not matches:
                client.write_json(
                    "POST",
                    f"/repos/{repo}/issues",
                    {"title": title, "body": body},
                )
                continue

            kept = matches[0]
            kept_num = int(kept["number"])  # type: ignore[arg-type]
            if kept.get("title") != title or (kept.get("body") or "") != body:
                client.write_json(
                    "PATCH",
                    f"/repos/{repo}/issues/{kept_num}",
                    {"title": title, "body": body},
                )
            for dup in matches[1:]:
                dup_num = int(dup["number"])  # type: ignore[arg-type]
                client.write_json(
                    "POST",
                    f"/repos/{repo}/issues/{dup_num}/comments",
                    {
                        "body": f"Closing duplicate dependency update issue; tracked in #{kept_num}."
                    },
                )
                client.write_json(
                    "PATCH",
                    f"/repos/{repo}/issues/{dup_num}",
                    {"state": "closed"},
                )
            continue

        if row.status == "current":
            for issue in matches:
                num = int(issue["number"])  # type: ignore[arg-type]
                client.write_json(
                    "POST",
                    f"/repos/{repo}/issues/{num}/comments",
                    {
                        "body": (
                            f"`bin/fm-tools.tsv` is now at `{row.current}` for `{row.tool_id}`, "
                            f"matching upstream `{row.latest}`; closing this issue."
                        )
                    },
                )
                client.write_json(
                    "PATCH",
                    f"/repos/{repo}/issues/{num}",
                    {"state": "closed"},
                )
            continue

        if row.status == "ahead":
            for issue in matches:
                num = int(issue["number"])  # type: ignore[arg-type]
                client.write_json(
                    "POST",
                    f"/repos/{repo}/issues/{num}/comments",
                    {
                        "body": (
                            f"`bin/fm-tools.tsv` pins `{row.tool_id}` at `{row.current}`, which is ahead of "
                            f"upstream latest `{row.latest}` (for example, after an upstream retraction or yank); "
                            f"closing this issue without recording a landed bump."
                        )
                    },
                )
                client.write_json(
                    "PATCH",
                    f"/repos/{repo}/issues/{num}",
                    {"state": "closed"},
                )


def cmd_sync(args: argparse.Namespace) -> int:
    if not REPO_RE.match(args.repo):
        err(f"refusing invalid --repo {args.repo!r}")
        return 2
    if args.repo != args.expected_repo:
        err(
            f"writer guard refused: --repo {args.repo!r} does not match --expected-repo {args.expected_repo!r}"
        )
        return 2
    if args.git_ref != DEFAULT_GIT_REF:
        err(
            f"writer guard refused: --git-ref {args.git_ref!r} is not {DEFAULT_GIT_REF!r}"
        )
        return 2
    if args.head_sha is not None and not args.head_sha.strip():
        err("writer guard refused: --head-sha must not be empty")
        return 2

    try:
        if args.input == "-":
            raw_tsv = sys.stdin.read()
            source_name = "<stdin>"
        else:
            with open(args.input, "r", encoding="utf-8") as fh:
                raw_tsv = fh.read()
            source_name = args.input
    except OSError as exc:
        err(f"could not read input TSV {args.input!r}: {exc}")
        return 2

    try:
        rows = parse_tsv(raw_tsv, source_name)
    except ValueError as exc:
        err(f"invalid TSV input: {exc}")
        return 2

    api_base = os.environ.get("FM_GITHUB_API_URL", DEFAULT_API_URL)
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    try:
        retry_backoff = float(os.environ.get("FM_DEP_UPDATES_RETRY_BACKOFF") or "0")
    except ValueError:
        err("invalid FM_DEP_UPDATES_RETRY_BACKOFF")
        return 2

    client = GitHubClient(
        api_base=api_base,
        token=token,
        dry_run=args.dry_run,
        retry_backoff=retry_backoff,
    )

    try:
        if args.head_sha is not None:
            live_sha = client.fetch_main_head_sha(args.repo)
            if args.head_sha != live_sha:
                err(
                    f"writer guard refused: --head-sha {args.head_sha} does not match "
                    f"live {args.repo} refs/heads/main SHA {live_sha}"
                )
                return 2

        open_issues = client.list_open_issues(args.repo)
        owned_by_id = index_owned_issues(open_issues, args.owner_login)
        reconcile(client, args.repo, rows, owned_by_id)
    except ApiError as exc:
        err(str(exc))
        return 1

    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="fm-dep-updates.py",
        description="Reconcile GitHub dependency update tracking issues from bin/fm-tool.sh latest --format tsv.",
    )
    sub = parser.add_subparsers(dest="command", required=True)
    sync_p = sub.add_parser("sync", help="Reconcile tracking issues from a TSV report.")
    sync_p.add_argument("--repo", required=True, help="Target GitHub repository (owner/repo).")
    sync_p.add_argument("--input", required=True, help="Path to latest.tsv (or '-' for stdin).")
    sync_p.add_argument(
        "--expected-repo",
        default=DEFAULT_EXPECTED_REPO,
        help=f"Canonical repository allowed to write issues (default: {DEFAULT_EXPECTED_REPO}).",
    )
    sync_p.add_argument(
        "--git-ref",
        default=DEFAULT_GIT_REF,
        help=f"Git ref for the run; must be {DEFAULT_GIT_REF} (default: {DEFAULT_GIT_REF}).",
    )
    sync_p.add_argument(
        "--head-sha",
        default=None,
        help="Checked-out commit SHA; when set, must match live refs/heads/main on GitHub.",
    )
    sync_p.add_argument(
        "--owner-login",
        default=DEFAULT_OWNER_LOGIN,
        help=f"Trusted bot login required on managed issues (default: {DEFAULT_OWNER_LOGIN}).",
    )
    sync_p.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate inputs and read issues without performing POST/PATCH writes.",
    )
    sync_p.set_defaults(func=cmd_sync)
    return parser


def main(argv: List[str]) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
