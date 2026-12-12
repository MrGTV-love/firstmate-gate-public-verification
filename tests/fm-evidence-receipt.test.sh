#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERIFIER="$ROOT/bin/fm-evidence-receipt.py"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/fm-evidence-receipt.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  printf 'ok - %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'not ok - %s\n' "$1" >&2
}

assert_rc() {
  local want="$1" got="$2" label="$3"
  if [ "$got" -eq "$want" ]; then
    ok "$label"
  else
    fail "$label (want exit $want, got $got)"
  fi
}

# Set up an isolated FM_HOME and a real git repo with /tests.
FM_HOME="$TMP/home"
REPO="$TMP/repo"
mkdir -p "$FM_HOME/config" "$FM_HOME/state" "$FM_HOME/data/demo" "$REPO/tests" "$REPO/src"

git -C "$REPO" init -q
git -C "$REPO" config user.email "test@example.com"
git -C "$REPO" config user.name "Test"
printf 'def fee(x):\n    return x\n' > "$REPO/src/fee.py"
printf 'def test_fee():\n    assert True\n' > "$REPO/tests/test_fee.py"
git -C "$REPO" add src/fee.py tests/test_fee.py
git -C "$REPO" commit -q -m "initial"

HEAD_SHA="$(git -C "$REPO" rev-parse HEAD)"
TREE_SHA="$(git -C "$REPO" rev-parse "${HEAD_SHA}^{tree}")"
TESTS_SHA="$(python3 "$VERIFIER" tree-sha256 --repo "$REPO" --subpath tests --ref "$HEAD_SHA")"
REG_SHA="$(printf 'registry-v1' | openssl dgst -sha256 | awk '{print $NF}')"

# Prefer Homebrew OpenSSL 3 over macOS LibreSSL 3.3 (which lacks Ed25519 -rawin).
for _ossl_dir in /opt/homebrew/opt/openssl@3/bin /usr/local/opt/openssl@3/bin; do
  if [ -x "$_ossl_dir/openssl" ]; then
    PATH="$_ossl_dir:$PATH"
    export PATH
    break
  fi
done

# Generate Ed25519 keypairs via openssl (signer, wrong signer, principal).
openssl genpkey -algorithm ED25519 -out "$TMP/signer.key" 2>/dev/null
openssl pkey -in "$TMP/signer.key" -pubout -out "$FM_HOME/config/v3-receipt-pubkey.pem" 2>/dev/null
openssl genpkey -algorithm ED25519 -out "$TMP/wrong.key" 2>/dev/null
openssl pkey -in "$TMP/wrong.key" -pubout -out "$TMP/wrong.pub.pem" 2>/dev/null
openssl genpkey -algorithm ED25519 -out "$TMP/principal.key" 2>/dev/null
openssl pkey -in "$TMP/principal.key" -pubout -out "$TMP/principal.pub.pem" 2>/dev/null

make_receipt() {
  local out_json="$1" out_sig="$2" key_file="$3" mode="${4:-valid}"
  python3 - "$out_json" "$TREE_SHA" "$TESTS_SHA" "$REG_SHA" "$mode" "$TMP/principal.key" <<'PY'
import base64, hashlib, json, subprocess, sys, tempfile
from pathlib import Path

out_json, tree_sha, tests_sha, reg_sha, mode, principal_key = sys.argv[1:7]

def canonical(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=True, allow_nan=False).encode("ascii")

rows = []
if mode == "evidence_gap":
    rows.append({
        "mutant_id": "m-1",
        "obligation_id": "OBL-1",
        "bucket": "evidence_gap",
        "mutant_sha256": None,
        "principal_waiver_id": None,
        "principal_attestation": None,
    })
elif mode == "machine_equivalent":
    rows.append({
        "mutant_id": "m-eq",
        "obligation_id": "OBL-1",
        "bucket": "machine_equivalent",
        "mutant_sha256": None,
        "principal_waiver_id": None,
        "principal_attestation": None,
    })
elif mode == "principal_waived":
    row = {
        "mutant_id": "m-2",
        "obligation_id": "OBL-1",
        "bucket": "principal_waived",
        "mutant_sha256": "b" * 64,
        "principal_waiver_id": "PW-001",
    }
    binding = canonical({
        "schema_version": "v3-principal-waiver.v1",
        "obligation_id": row["obligation_id"],
        "mutant_sha256": row["mutant_sha256"],
        "principal_waiver_id": row["principal_waiver_id"],
        "principal_approved_by": "principal@vernant",
    })
    with tempfile.TemporaryDirectory() as td:
        msg_p = Path(td) / "binding.bin"
        sig_p = Path(td) / "binding.sig"
        msg_p.write_bytes(binding)
        subprocess.run(
            ["openssl", "pkeyutl", "-sign", "-inkey", principal_key, "-rawin", "-in", str(msg_p), "-out", str(sig_p)],
            check=True,
        )
        sig_b64 = base64.b64encode(sig_p.read_bytes()).decode("ascii")
    row["principal_attestation"] = {
        "principal_approved_by": "principal@vernant",
        "waiver_sha256": hashlib.sha256(binding).hexdigest(),
        "waiver_signature_b64": sig_b64,
    }
    rows.append(row)

elif mode == "dup_mutant":
    rows.extend([
        {"mutant_id": "m-dup", "obligation_id": "OBL-1", "bucket": "machine_equivalent", "mutant_sha256": None, "principal_waiver_id": None, "principal_attestation": None},
        {"mutant_id": "m-dup", "obligation_id": "OBL-1", "bucket": "out_of_scope", "mutant_sha256": None, "principal_waiver_id": None, "principal_attestation": None},
    ])
elif mode == "malformed_survivor":
    rows.append({
        "bucket": "machine_equivalent",
        "principal_attestation": {
            "principal_approved_by": "untrusted@example.com",
            "waiver_sha256": "c" * 64,
            "waiver_signature_b64": base64.b64encode(b"\x00" * 64).decode("ascii"),
        },
    })

barriers = (
    [{"barrier_id": "b-1", "schedules_run": 4, "violations": 0}]
    if mode == "malformed_barrier"
    else (
        [
            {"barrier_id": "b-dup", "passed": True, "violations": 0},
            {"barrier_id": "b-dup", "passed": True, "violations": 0},
        ]
        if mode == "dup_barrier"
        else [{"barrier_id": "b-1", "passed": mode != "violations", "violations": 1 if mode == "violations" else 0}]
    )
)
witness_counts = {} if mode == "empty_witnesses" else {"P-1": 0 if mode == "zero_witness" else 1}

doc = {
    "schema_version": "v3-evidence-receipt.v1",
    "candidate_tree_sha": ("0" * 40) if mode == "stale_tree" else tree_sha,
    "test_suite_sha": ("1" * 64) if mode == "bad_tests_sha" else tests_sha,
    "obligation_registry_sha": reg_sha,
    "pure_core": {
        "schema_version": "v3-partition-witness.v1",
        "witness_counts": witness_counts,
    },
    "survivors": {
        "schema_version": "v3-mutant-survivors.v1",
        "rows": rows,
    },
    "interleaving": {
        "schema_version": "v3-interleaving.v1",
        "barriers": barriers,
        "schedules_explored": 4,
        "violations": 1 if mode in ("violations", "aggregate_violations") else 0,
        "replay_seeds": [1, 2, 3, 4],
    },
    "residual_risk_disclosures": {
        "large_instance_optimality_gap": "" if mode == "empty_disclosure" else "Bounded to small-instance oracle checks.",
        "shared_spec_builder_blind_spot": "Spec and builder share upstream domain assumptions.",
        "sampling_and_schedule_bound": "Interleaving checks cover enumerated schedules only.",
    },
}
Path(out_json).write_bytes(canonical(doc))
PY
  openssl pkeyutl -sign -inkey "$key_file" -rawin -in "$out_json" -out "$out_sig"
}

# 1. Valid receipt passes and writes audit record.
make_receipt "$TMP/valid.json" "$TMP/valid.sig" "$TMP/signer.key" valid
rc=0
out="$(FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --task demo --repo "$REPO" \
  --receipt "$TMP/valid.json" --sig "$TMP/valid.sig" \
  --locked-tests-sha "$TESTS_SHA" --locked-tests-path tests 2>&1)" || rc=$?
assert_rc 0 "$rc" "valid receipt verifies at exact head and locked tests tree"
case "$out" in
  *"evidence-receipt: PASS"*) ok "valid receipt prints PASS summary" ;;
  *) fail "valid receipt missing PASS summary: $out" ;;
esac
if grep -q '"schema":"fm-evidence-receipt-audit.v1"' "$FM_HOME/state/evidence-receipts.jsonl"; then
  ok "audit ledger records verified receipt"
else
  fail "audit ledger missing verified receipt"
fi

# 2. Bad signature fails closed.
cp "$TMP/valid.sig" "$TMP/bad.sig"
python3 -c 'from pathlib import Path; p=Path("'"$TMP/bad.sig"'"); b=bytearray(p.read_bytes()); b[0]^=0xFF; p.write_bytes(bytes(b))'
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/valid.json" --sig "$TMP/bad.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "corrupted signature fails closed"

# 3. Wrong public key fails closed.
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --pubkey "$TMP/wrong.pub.pem" \
  --receipt "$TMP/valid.json" --sig "$TMP/valid.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "wrong public key fails closed"

# 4. Stale candidate_tree_sha fails closed.
make_receipt "$TMP/stale.json" "$TMP/stale.sig" "$TMP/signer.key" stale_tree
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/stale.json" --sig "$TMP/stale.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "stale candidate_tree_sha fails closed"

# 5. Mismatched locked_tests_tree_sha fails closed.
make_receipt "$TMP/badtests.json" "$TMP/badtests.sig" "$TMP/signer.key" bad_tests_sha
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" \
  --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/badtests.json" --sig "$TMP/badtests.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "mismatched locked_tests_tree_sha fails closed"

# 6. evidence_gap > 0 fails closed.
make_receipt "$TMP/gap.json" "$TMP/gap.sig" "$TMP/signer.key" evidence_gap
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/gap.json" --sig "$TMP/gap.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "evidence_gap survivor fails closed"

# 7. interleaving violations > 0 fails closed (both barrier violation and aggregate-only violation).
make_receipt "$TMP/viol.json" "$TMP/viol.sig" "$TMP/signer.key" violations
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/viol.json" --sig "$TMP/viol.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "interleaving barrier violation fails closed"

make_receipt "$TMP/agg-viol.json" "$TMP/agg-viol.sig" "$TMP/signer.key" aggregate_violations
rc=0
agg_viol_out=$(FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/agg-viol.json" --sig "$TMP/agg-viol.sig" 2>&1) || rc=$?
assert_rc 1 "$rc" "interleaving aggregate violations > 0 with passing barriers fails closed"
case "$agg_viol_out" in
  *"interleaving.violations"*) ok "aggregate interleaving failure reports interleaving.violations" ;;
  *) fail "aggregate interleaving failure reports interleaving.violations (got: $agg_viol_out)" ;;
esac

# 8. Empty residual-risk disclosure fails closed.
make_receipt "$TMP/empty.json" "$TMP/empty.sig" "$TMP/signer.key" empty_disclosure
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/empty.json" --sig "$TMP/empty.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "empty residual-risk disclosure fails closed"

# 9. principal_waived requires trusted principal pubkey, and passes with it.
make_receipt "$TMP/waived.json" "$TMP/waived.sig" "$TMP/signer.key" principal_waived
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/waived.json" --sig "$TMP/waived.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "principal_waived without principal pubkey fails closed"

rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --principal-pubkey "$TMP/principal.pub.pem" \
  --receipt "$TMP/waived.json" --sig "$TMP/waived.sig" >/dev/null 2>&1 || rc=$?
assert_rc 0 "$rc" "principal_waived with trusted principal pubkey passes"

# 9b. Omitting --repo or --locked-tests-sha fails closed (mandatory bindings).
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/valid.json" --sig "$TMP/valid.sig" >/dev/null 2>&1 || rc=$?
assert_rc 2 "$rc" "omitting --repo fails closed"
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" \
  --receipt "$TMP/valid.json" --sig "$TMP/valid.sig" >/dev/null 2>&1 || rc=$?
assert_rc 2 "$rc" "omitting --locked-tests-sha fails closed"

# 10. git update-index tampering on /tests fails closed with locked_tests_tree_sha mismatch.
TAMPER_BLOB="$(printf 'def test_fee():\n    assert False  # tampered\n' | git -C "$REPO" hash-object -w --stdin)"
git -C "$REPO" update-index --cacheinfo "100644,${TAMPER_BLOB},tests/test_fee.py"
rc=0
err_out="$(FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" \
  --locked-tests-sha "$TESTS_SHA" --locked-tests-path tests \
  --receipt "$TMP/valid.json" --sig "$TMP/valid.sig" 2>&1)" || rc=$?
assert_rc 1 "$rc" "git update-index mutation of /tests fails closed"
case "$err_out" in
  *"locked_tests_tree_sha mismatch"*)
    ok "git update-index failure reports locked_tests_tree_sha mismatch"
    ;;
  *)
    fail "git update-index failure did not report locked_tests_tree_sha mismatch: $err_out"
    ;;
esac

# 11. check-contract detects v3-evidence-receipt: required, malformed lock, ignores fenced examples, and skips non-v3 contracts.
printf '# Contract\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/v3-contract.md"
printf '# Contract\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: not-a-sha\n' > "$TMP/bad-lock-contract.md"
printf '# Contract\n- ordinary PR\n~~~\nv3-evidence-receipt: required\n~~~\n' > "$TMP/fenced-non-v3.md"
printf '# Contract\n- ordinary PR\n<!--\nv3-evidence-receipt: required\n-->\n' > "$TMP/commented-non-v3.md"
printf '# Contract\n<!--\n```\n-->\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/commented-fence-v3.md"
printf '# Contract\n+ v3-evidence-receipt: required\n+ v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/plus-v3.md"
printf '# Contract\n1. v3-evidence-receipt: required\n2. v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/numbered-v3.md"
printf '# Contract\n    ```\n\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/indented-fence-v3.md"
printf '# Contract\n    <!--\n\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/indented-comment-v3.md"
printf '# Contract\n  \t<!--\n\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/tab-indented-comment-v3.md"
# shellcheck disable=SC2016
printf '# Contract\nThe token `<!--` opens an HTML comment.\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/inline-code-comment-v3.md"
# shellcheck disable=SC2016
printf '# Contract\n- ```text\n  example\n  ```\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/list-fence-v3.md"
# shellcheck disable=SC2016
printf '# Contract\n- ```text\n  v3-evidence-receipt: required\n  ```\n' > "$TMP/list-fence-non-v3.md"
# shellcheck disable=SC2016
printf '# Contract\n10. ```text\n    example\n    ```\n\nv3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/num-list-fence-v3.md"
printf '# Contract\n- <!--\n  v3-evidence-receipt: required\n  -->\n' > "$TMP/list-comment-non-v3.md"
printf '# Contract\nNotes <!--\nv3-evidence-receipt: required\n-->\n' > "$TMP/prose-comment-non-v3.md"
# shellcheck disable=SC2016
printf '# Contract\nExample `literal\n<!--` text\nv3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/multiline-code-comment-v3.md"
# shellcheck disable=SC2016
printf '# Contract\nA literal ` character is used here.\n<!--\nv3-evidence-receipt: required\n-->\n' > "$TMP/unmatched-tick-comment-non-v3.md"
# shellcheck disable=SC2016
printf '# Contract\nA literal ` character is used here.\n```text\nv3-evidence-receipt: required\n```\n' > "$TMP/unmatched-tick-fence-non-v3.md"
# shellcheck disable=SC2016
printf '# Contract\nNotes about examples\n    ```\nv3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/prose-indented-fence-v3.md"
printf '# Contract\nNotes about examples\n    <!--\nv3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/prose-indented-comment-v3.md"
printf '# Contract\n<!--\n    -->\nv3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/indented-close-comment-v3.md"
# shellcheck disable=SC2016
printf '# Contract\n  ```text\n    ```\n  ```\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/two-space-fence-v3.md"
# shellcheck disable=SC2016
printf '# Contract\n  ```text\n    ```\n- v3-evidence-receipt: required\n  ```\n' > "$TMP/two-space-fence-non-v3.md"
# shellcheck disable=SC2016
printf '# Contract\n- ```text\n  example\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/list-fence-container-exit-v3.md"
# shellcheck disable=SC2016
printf '# Contract\n```text\n``` ```\n```\nv3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$TESTS_SHA" > "$TMP/two-run-fence-v3.md"
# shellcheck disable=SC2016
printf '# Contract\n```text\n``` ```\nv3-evidence-receipt: required\n```\n' > "$TMP/two-run-fence-non-v3.md"
printf '# Contract\n- ordinary PR\n\n    v3-evidence-receipt: required\n' > "$TMP/indented-non-v3.md"
printf '# Contract\n- v3-evidence-receipt:\n  required\n' > "$TMP/wrapped-non-v3.md"
printf '# Contract\n- ordinary PR\n' > "$TMP/plain-contract.md"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/v3-contract.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract returns 0 when v3-evidence-receipt: required"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/bad-lock-contract.md" >/dev/null 2>&1 || rc=$?
assert_rc 2 "$rc" "check-contract rejects malformed v3-locked-tests-sha"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/fenced-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores fenced v3-evidence-receipt example"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/commented-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores HTML-commented v3-evidence-receipt example"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/commented-fence-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after HTML-commented fence"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/plus-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects + list marker v3 declaration"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/numbered-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects numbered list marker v3 declaration"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/indented-fence-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after 4-space indented code fence"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/indented-comment-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after 4-space indented HTML comment start"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/tab-indented-comment-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after space+tab indented HTML comment start"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/inline-code-comment-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after inline-code <!-- token"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/list-fence-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after list-contained fence"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/list-fence-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores v3 example inside list-contained fence"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/num-list-fence-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after numbered-list 4-space-closed fence"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/list-comment-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores v3 example inside list-contained HTML comment"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/prose-comment-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores v3 example inside prose-started multiline HTML comment"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/multiline-code-comment-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after multiline inline-code <!-- span"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/unmatched-tick-comment-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores HTML-commented v3 example after unmatched backtick"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/unmatched-tick-fence-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores fenced v3 example after unmatched backtick"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/prose-indented-fence-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after prose + 4-space indented fence"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/prose-indented-comment-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after prose + 4-space indented comment"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/indented-close-comment-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after HTML comment with indented closing delimiter"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/two-space-fence-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after 2-space fence with 4-space inner backticks"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/two-space-fence-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores declaration inside 2-space fence after 4-space inner backticks"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/list-fence-container-exit-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after unclosed list-contained fence exits container"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/two-run-fence-v3.md" >/dev/null || rc=$?
assert_rc 0 "$rc" "check-contract detects active declaration after fence containing two backtick runs"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/two-run-fence-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores declaration inside fence after two-backtick-run content line"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/indented-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores 4-space indented code example in non-v3 contract"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/wrapped-non-v3.md" || rc=$?
assert_rc 3 "$rc" "check-contract ignores multi-line wrapped non-declaration"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/plain-contract.md" || rc=$?
assert_rc 3 "$rc" "check-contract returns 3 when not required"

# 11b. GIT_INDEX_FILE cannot substitute a clean index when the repo's real index is tampered.
rc=0
FM_HOME="$FM_HOME" GIT_INDEX_FILE="$TMP/nonexistent-clean-index" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/valid.json" --sig "$TMP/valid.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "GIT_INDEX_FILE override cannot hide a tampered real git index"

# Restore clean index before testing stage-2 unmerged index entry, non-Ed25519 key, and FM_OPENSSL_BIN isolation.
git -C "$REPO" reset --hard -q "$HEAD_SHA"

# 11c. Replacing a stage-0 locked test entry with a stage-2 unmerged entry of the same blob fails closed.
LOCKED_BLOB=$(git -C "$REPO" rev-parse "${HEAD_SHA}:tests/test_fee.py")
printf '0 0000000000000000000000000000000000000000\ttests/test_fee.py\n100644 %s 2\ttests/test_fee.py\n' "$LOCKED_BLOB" \
  | git -C "$REPO" update-index --index-info
rc=0
stage2_out=$(FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/valid.json" --sig "$TMP/valid.sig" 2>&1) || rc=$?
assert_rc 1 "$rc" "unmerged stage-2 locked tests index entry fails closed"
case "$stage2_out" in
  *"unmerged index entry (stage 2)"*) ok "stage-2 index failure reports unmerged entry" ;;
  *) fail "stage-2 index failure reports unmerged entry (got: $stage2_out)" ;;
esac
git -C "$REPO" reset --hard -q "$HEAD_SHA"

# 12. Non-Ed25519 public key (EC P-256) is rejected before openssl verify.
openssl ecparam -name prime256v1 -genkey -noout -out "$TMP/ec.key" 2>/dev/null
openssl pkey -in "$TMP/ec.key" -pubout -out "$TMP/ec.pub.pem" 2>/dev/null
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --pubkey "$TMP/ec.pub.pem" \
  --receipt "$TMP/valid.json" --sig "$TMP/valid.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "non-Ed25519 public key fails closed"

# 13. Caller-supplied FM_OPENSSL_BIN=/usr/bin/true is ignored and cannot forge verification.
rc=0
FM_HOME="$FM_HOME" FM_OPENSSL_BIN=/usr/bin/true python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/valid.json" --sig "$TMP/bad.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "FM_OPENSSL_BIN=/usr/bin/true cannot authenticate a corrupted signature"

# 14. Signed malformed receipts (unknown/missing survivor or barrier keys) fail closed,
#     while a schema-valid machine_equivalent row with null mutant_sha256 passes.
make_receipt "$TMP/machine-eq.json" "$TMP/machine-eq.sig" "$TMP/signer.key" machine_equivalent
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/machine-eq.json" --sig "$TMP/machine-eq.sig" >/dev/null 2>&1 || rc=$?
assert_rc 0 "$rc" "schema-valid machine_equivalent row with null mutant_sha256 passes"

make_receipt "$TMP/malformed-survivor.json" "$TMP/malformed-survivor.sig" "$TMP/signer.key" malformed_survivor
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/malformed-survivor.json" --sig "$TMP/malformed-survivor.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "signed malformed survivor row fails closed"

make_receipt "$TMP/malformed-barrier.json" "$TMP/malformed-barrier.sig" "$TMP/signer.key" malformed_barrier
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/malformed-barrier.json" --sig "$TMP/malformed-barrier.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "signed malformed barrier fails closed"

# 15. check-contract --require-v3 fails closed when declaration is stripped or file is missing.
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/plain-contract.md" --require-v3 >/dev/null 2>&1 || rc=$?
assert_rc 2 "$rc" "check-contract --require-v3 refuses declaration-stripped contract"
rc=0
python3 "$VERIFIER" check-contract --contract "$TMP/missing-contract.md" --require-v3 >/dev/null 2>&1 || rc=$?
assert_rc 2 "$rc" "check-contract --require-v3 refuses missing contract"

# 16. Duplicate mutant_id or barrier_id fails closed; schema-valid empty/zero witness_counts pass.
make_receipt "$TMP/dup-mutant.json" "$TMP/dup-mutant.sig" "$TMP/signer.key" dup_mutant
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/dup-mutant.json" --sig "$TMP/dup-mutant.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "signed duplicate mutant_id fails closed"

make_receipt "$TMP/dup-barrier.json" "$TMP/dup-barrier.sig" "$TMP/signer.key" dup_barrier
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/dup-barrier.json" --sig "$TMP/dup-barrier.sig" >/dev/null 2>&1 || rc=$?
assert_rc 1 "$rc" "signed duplicate barrier_id fails closed"

make_receipt "$TMP/empty-witnesses.json" "$TMP/empty-witnesses.sig" "$TMP/signer.key" empty_witnesses
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/empty-witnesses.json" --sig "$TMP/empty-witnesses.sig" >/dev/null 2>&1 || rc=$?
assert_rc 0 "$rc" "schema-valid empty witness_counts passes"

make_receipt "$TMP/zero-witness.json" "$TMP/zero-witness.sig" "$TMP/signer.key" zero_witness
rc=0
FM_HOME="$FM_HOME" python3 "$VERIFIER" verify \
  --pr "https://github.com/MrGTV-love/vernant/pull/9999" \
  --head "$HEAD_SHA" --repo "$REPO" --locked-tests-sha "$TESTS_SHA" \
  --receipt "$TMP/zero-witness.json" --sig "$TMP/zero-witness.sig" >/dev/null 2>&1 || rc=$?
assert_rc 0 "$rc" "schema-valid zero witness_counts passes"

printf 'summary: passed=%d failed=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
