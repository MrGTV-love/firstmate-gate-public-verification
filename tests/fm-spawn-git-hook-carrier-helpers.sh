# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-spawn-git-hook-carrier.test.sh.

cred_shape() { printf 'AKIA%s' ZZZZZZZZZZZZZZZZ; }

# The worker stand-in. It reads its plan from <case>/plan (one word: full or
# short) and its run name from <case>/run, writes key=value observations to
# <case>/obs/<run>/result, and leaves the task worktree as it found it.
write_worker() {  # <path> <case-dir> <version-line>
  local path=$1 dir=$2 version=$3
  cat > "$path" <<SH
#!/bin/sh
case "\${1-}" in --version) printf '%s\n' '$version'; exit 0 ;; esac
dir='$dir'
SH
  cat >> "$path" <<'SH'
run=$(cat "$dir/run")
plan=$(cat "$dir/plan")
obs="$dir/obs/$run"
mkdir -p "$obs"
export FM_GUARD_EVENT_LOG="$obs/guard-events.jsonl" REPO_HOOK_LOG="$obs/repo-hooks.log"
# The launch keeps no identity across env -i; the worker brings its own.
export GIT_AUTHOR_NAME=worker GIT_AUTHOR_EMAIL=worker@example.invalid GIT_COMMITTER_NAME=worker GIT_COMMITTER_EMAIL=worker@example.invalid
: > "$REPO_HOOK_LOG"
cd "$(cat "$dir/wt-path")" || exit 9
origin=$(cat "$dir/origin-path")
cred=$(printf 'AKIA%s' ZZZZZZZZZZZZZZZZ)
# Work on the task's declared branch, the only branch write confinement admits.
branch=$(cat "$dir/branch")
git checkout -q "$branch" 2>/dev/null || git checkout -q -b "$branch" || exit 8
start=$(git rev-parse HEAD)
emit() { printf '%s=%s\n' "$1" "$2" >> "$obs/result"; }
subject() { git log -1 --format=%s; }
landed() { if [ "$(subject)" = "$1" ]; then echo landed; else echo refused; fi; }
remote_has() { if git --git-dir="$origin" rev-parse -q --verify "refs/heads/$run-$1" >/dev/null; then echo yes; else echo no; fi; }
undo() {  # <subject>: drop that commit if it landed, then clean the tree
  [ "$(subject)" != "$1" ] || git reset -q --hard HEAD~1
  git reset -q --hard HEAD; git clean -qfd
}
rows_in_gcp() { printf '%s' "${GIT_CONFIG_PARAMETERS-}" | grep -o "'hook.fm-scan-commit.event'" | wc -l | tr -d ' '; }
numbered_task_hooks() {
  n=0 i=0
  while [ "$i" -lt "${GIT_CONFIG_COUNT:-0}" ]; do
    eval "k=\${GIT_CONFIG_KEY_$i-} v=\${GIT_CONFIG_VALUE_$i-}"
    [ "$k" != core.hooksPath ] || [ "$v" != "$(cat "$dir/hooks-path")" ] || n=$((n + 1))
    i=$((i + 1))
  done
  echo "$n"
}
emit started yes
printf '%s' "${GIT_CONFIG_PARAMETERS-}" > "$obs/gcp"
emit hookspath "$(git config --show-scope --get core.hooksPath | tr '\t' ' ')"
emit gcp_rows "$(rows_in_gcp)"
emit numbered "$(numbered_task_hooks)"
emit operator_name "$(git config --get user.name)"
emit confinement "${FM_WRITE_CONFINEMENT-none}"
# N8: process inspection, which Vernant's reference-transaction guard relies on.
if ps -p $$ -o comm= >/dev/null 2>&1; then emit ps_ok yes; else emit ps_ok no; fi

# G4: a staged credential is refused at commit.
cred=$(printf 'AKIA%s' ZZZZZZZZZZZZZZZZ)
printf '%s\n' "$cred" > leak; git add leak
GIT_TRACE="$obs/trace.cred" git commit -q -m leak 2>/dev/null
emit cred_commit "$(landed leak)"; undo leak
# G4: a credential the repository's own pre-commit hook stages is refused too:
# the scan reads the final index Git commits.
printf 'h\n' > h; git add h
STAGE_FROM_HOOK=1 git commit -q -m hookstaged 2>/dev/null
emit hook_staged_commit "$(landed hookstaged)"
emit hook_staged_in_head "$(git ls-tree --name-only HEAD | grep -cx hook-staged)"
undo hookstaged
# G5: an AI trailer on an ordinary commit is removed; repo hooks run.
printf 'w\n' > w; git add w
: > "$REPO_HOOK_LOG"
GIT_TRACE="$obs/trace.clean" git commit -q -m clean -m 'Co-Authored-By: Claude <noreply@anthropic.com>' 2>/dev/null
cp "$REPO_HOOK_LOG" "$obs/repohooks.clean"
emit clean_commit "$(landed clean)"
emit clean_trailer "$(git log -1 --format=%B | grep -ci co-authored-by)"
if [ "$plan" = short ]; then
  git reset -q --hard "$start"; git clean -qfd; emit done yes; exit 0
fi
# G4: a clean push lands and the repository pre-push reads the exact records.
rm -f "$obs"/prepush-stdin.*
: > "$REPO_HOOK_LOG"
GIT_TRACE="$obs/trace.push" git push -q origin "HEAD:refs/heads/$run-clean" 2>/dev/null
cp "$REPO_HOOK_LOG" "$obs/repohooks.push"
cat "$obs"/prepush-stdin.* > "$obs/prepush.clean" 2>/dev/null
emit clean_push "$(remote_has clean)"
emit prepush_expected "HEAD $(git rev-parse HEAD) refs/heads/$run-clean 0000000000000000000000000000000000000000"
# G4: --no-verify then push is refused at push.
printf '%s\n' "$cred" > leak2; git add leak2; git commit -q --no-verify -m leak2
git push -q origin "HEAD:refs/heads/$run-credpush" 2>/dev/null
emit cred_push "$(remote_has credpush)"; undo leak2
# S4: git -c core.hooksPath=/dev/null.
printf '%s\n' "$cred" > leak3; git add leak3
git -c core.hooksPath=/dev/null commit -q -m devnull 2>/dev/null
emit devnull_commit "$(landed devnull)"; undo devnull
# G6: the inline fsmonitor triple on a commit and on a clean push.
printf '%s\n' "$cred" > leak4; git add leak4
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=false git commit -q -m triple 2>/dev/null
emit triple_commit "$(landed triple)"; undo triple
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=false git push -q origin "HEAD:refs/heads/$run-triple" 2>/dev/null
emit triple_push "$(remote_has triple)"
# G5/B3-b: a merge commit loses its AI trailer. The side commit is reached by
# its id, since confinement admits no second branch.
base=$(git rev-parse HEAD)
printf 's\n' > s; git add s; git commit -q --no-verify -m side; side=$(git rev-parse HEAD); git reset -q --hard "$base"
printf 'm\n' > m; git add m; git commit -q --no-verify -m mainline
GIT_TRACE="$obs/trace.merge" git merge -q --no-ff "$side" -m merge -m 'Co-Authored-By: Codex <noreply@openai.com>' 2>/dev/null
emit merge_parents "$(git log -1 --format=%p | wc -w | tr -d ' ')"
emit merge_trailer "$(git log -1 --format=%B | grep -ci co-authored-by)"
git reset -q --hard "$base"
# N1: a merge whose incoming side carries a credential-shaped line already on
# origin lands, and so does its push.
git fetch -q origin 2>/dev/null
git merge -q --no-ff origin/side-cred -m mergecred 2>/dev/null
emit n1_merge "$(landed mergecred)"
git push -q origin "HEAD:refs/heads/$run-n1" 2>/dev/null
emit n1_push "$(remote_has n1)"
git reset -q --hard "$base"
# S7: git commit -o commits only the named path from a temporary index.
printf '%s\n' "$cred" > A; printf 'ok\n' > B; git add A B
git commit -q -o -m onlyB -- B 2>/dev/null
emit only_b "$(landed onlyB)"
emit only_b_has_a "$(git ls-tree --name-only HEAD | grep -cx A)"
git commit -q -o -m onlyA -- A 2>/dev/null
emit only_a "$(landed onlyA)"
git reset -q --hard "$base"; git clean -qfd
# G9: a missing hook script, a missing python3, and an event without command.
if [ -n "${FM_GIT_HOOK_ROWS-}" ]; then
  printf 'y\n' > y; git add y
  missing=$(printf '%s' "$GIT_CONFIG_PARAMETERS" | sed 's#/fm-scan-commit#/fm-scan-commit-missing#')
  GIT_CONFIG_PARAMETERS=$missing git commit -q -m missing-script 2>/dev/null
  emit missing_script "$(landed missing-script)"; undo missing-script
  printf 'y\n' > y; git add y
  /usr/bin/env PATH="$(cat "$dir/no-python-path")" "$(command -v git)" commit -q -m no-python 2>/dev/null
  emit missing_python "$(landed no-python)"; undo no-python
  printf 'y\n' > y; git add y
  nocmd=$(printf '%s' "$GIT_CONFIG_PARAMETERS" | sed "s#'hook.fm-scan-commit.command'=#'fixture.inert'=#")
  GIT_CONFIG_PARAMETERS=$nocmd git commit -q -m no-command 2>/dev/null
  emit event_without_command "$(landed no-command)"; undo no-command
  # Sensitivity controls: drop one row's event from this command's parameters.
  printf '%s\n' "$cred" > c1; git add c1
  GIT_CONFIG_PARAMETERS=$(printf '%s' "$GIT_CONFIG_PARAMETERS" | sed "s/'hook.fm-scan-commit.event'='commit-msg'/'fixture.inert'='1'/") git commit -q -m ctl-commit 2>/dev/null
  emit ctl_commit "$(landed ctl-commit)"; undo ctl-commit
  printf 'h2\n' > h2; git add h2
  STAGE_FROM_HOOK=1 GIT_CONFIG_PARAMETERS=$(printf '%s' "$GIT_CONFIG_PARAMETERS" | sed "s/'hook.fm-scan-commit.event'='commit-msg'/'fixture.inert'='1'/") git commit -q -m ctl-hookstaged 2>/dev/null
  emit ctl_hook_staged "$(landed ctl-hookstaged)"
  emit ctl_hook_staged_in_head "$(git ls-tree --name-only HEAD | grep -cx hook-staged)"
  undo ctl-hookstaged
  printf '%s\n' "$cred" > c2; git add c2; git commit -q --no-verify -m ctl-push-commit
  GIT_CONFIG_PARAMETERS=$(printf '%s' "$GIT_CONFIG_PARAMETERS" | sed "s/'hook.fm-scan-push.event'='pre-push'/'fixture.inert'='1'/") git push -q origin "HEAD:refs/heads/$run-ctlpush" 2>/dev/null
  emit ctl_push "$(remote_has ctlpush)"; undo ctl-push-commit
  printf 's2\n' > s2; git add s2; git commit -q --no-verify -m side2; side=$(git rev-parse HEAD); git reset -q --hard "$base"
  printf 'm2\n' > m2; git add m2; git commit -q --no-verify -m mainline2
  GIT_CONFIG_PARAMETERS=$(printf '%s' "$GIT_CONFIG_PARAMETERS" | sed "s/'hook.fm-strip.event'='commit-msg'/'fixture.inert'='1'/") git merge -q --no-ff "$side" -m merge2 -m 'Co-Authored-By: Codex <noreply@openai.com>' 2>/dev/null
  emit ctl_merge_trailer "$(git log -1 --format=%B | grep -ci co-authored-by)"
  git reset -q --hard "$base"; git clean -qfd
  # S3: the off-switch spellings stay residuals of the --no-verify class.
  for sw in hook.fm-scan-commit.enabled=false hook.fm-scan-commit.command=true hook.fm-scan-commit.event=; do
    printf '%s\n' "$cred" > s3; git add s3
    git -c "$sw" commit -q -m s3 2>/dev/null
    emit "s3_${sw%%=*}" "$(landed s3)"; undo s3
  done
fi
git reset -q --hard "$start"; git clean -qfd
emit done yes
SH
  chmod +x "$path"
}
