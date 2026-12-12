#!/usr/bin/env python3
"""fm-test-fixed-waits.py - find fixed wall-clock bounds in Firstmate's tests.

Usage:
  fm-test-fixed-waits.py report [PATH...]
  fm-test-fixed-waits.py check [PATH...]

A test must not fail because healthy code was slow. A fixed wall-clock bound
that decides a positive outcome (a counted poll loop that then fails, a clock
deadline, `timeout N cmd`, a Python `timeout=`) fails healthy work on a loaded
runner. Hangs are owned by progress-based guards instead: fm_test_wait_until
in tests/lib.sh and the no-progress guard of bin/fm-test-run.sh --changed.

This scanner is a best-effort source tripwire over surface text, not a parser.
It finds these shapes outside comment lines:
  counted-poll    a for/while loop with an iteration count whose body sleeps
                  (shell `for i in $(seq N)`, `{1..N}`, `for ((`, counter
                  `while [ "$i" -lt N ]`; Python `for _ in range(N)` with
                  time.sleep)
  clock-deadline  a comparison against SECONDS, `date +%s`, EPOCHSECONDS,
                  time.time()/time.monotonic(), Date.now(), or a *deadline*
                  or *elapsed* variable
  timeout-cmd     `timeout N cmd`/`gtimeout N cmd`, alarm(N), `read -t N`,
                  a Python call keyword `timeout=X` or `.wait(N)`/`.join(N)`,
                  and JavaScript setTimeout/AbortSignal.timeout
  script-timeout  bin/fm-test-run.sh --per-script-timeout-secs N (N > 0)
  inactivity      an --inactivity override
It can miss a bound built another way (a helper taking a retry count from its
caller is caught only where the helper's own loop sleeps) and can flag a line
that is not a wait at all; such a line takes the annotation below.

A site is allowed only with an annotation naming why its fixed bound is not a
failure deadline on a positive outcome:
  # fixed-wait: negative-assertion - <reason>   "must not happen within W"
  # fixed-wait: product-timeout - <reason>      asserts the product's own
                                                 timeout/expiry, or a failure
                                                 fixture that deliberately
                                                 shortens a guard
  # fixed-wait: pacing - <reason>               a sleep or bound that does not
                                                 decide pass/fail
The annotation goes on the flagged line or in the comment block directly above
it (`//` instead of `#` in JavaScript). A positive-outcome wait is instead
written as fm_test_wait_until (progress-based, tests/lib.sh) or a plain wait.

report prints every site as PATH:LINE<TAB>KIND<TAB>CLASS<TAB>TEXT, where CLASS
is the annotated class or `unannotated`, then one `FIXED_WAITS` summary line.
check prints each unannotated site as an error and exits 1 when there is one.
Default PATHs: every *.sh, *.py, *.mjs, *.js and *.ts file under tests/,
except tests/fm-test-fixed-waits.test.sh, whose refused shapes are fixture text.
Exit: 0 clean (or report), 1 unannotated sites (check), 2 usage error.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
# This scanner's own test holds refused shapes as fixture text; it is never scanned.
SELF_TEST = ROOT / 'tests' / 'fm-test-fixed-waits.test.sh'
SUFFIXES = ('.sh', '.py', '.mjs', '.js', '.ts')
CLASSES = ('negative-assertion', 'product-timeout', 'pacing')
TAG = re.compile(r'(?:#|//)\s*fixed-wait:\s*([\w-]+)')
COMMENT = re.compile(r'^\s*(?:#|//)')

SHELL_COUNTED = re.compile(
    r'\b(?:for\s+\w+\s+in\s+(?:\$\(\s*seq\b|\{-?\d+\.\.)'
    r'|for\s*\(\('
    r'|(?:while|until)\s+\[\[?\s*"?\$\{?\w+\}?"?\s+-(?:lt|le|gt|ge)\s'
    r'|(?:while|until)\s+\(\(\s*\w+\s*[<>]'
    r')')
PY_COUNTED = re.compile(r'^(\s*)for\s+\w+\s+in\s+range\(')
JS_COUNTED = re.compile(r'\bfor\s*\(\s*(?:let|var)\s+\w+\s*=\s*\d+\s*;\s*\w+\s*<')
SLEEP = re.compile(r'\bsleep\b|time\.sleep\(|\bread\s+(?:-\w+\s+)*-t\b|setTimeout\(|\bdelay\(')
CLOCK = '|'.join((
    r'\$\{?SECONDS\}?', r'\$\(date \+%s\)', r'\$\{?EPOCHSECONDS\}?',
    r'\$\{?\w*[Dd]eadline\w*\}?',
))
CLOCK_DEADLINE = re.compile(
    r'(?:' + CLOCK + r')"?\s+-(?:lt|le|gt|ge)\s'
    r'|-(?:lt|le|gt|ge)\s+"?(?:' + CLOCK + r')'
    r'|(?:time\.(?:time|monotonic)|Date\.now|performance\.now)\(\)\s*[<>]'
    r'|[<>]=?\s*\w*deadline\b'
    r'|\(\(\s*SECONDS\s*[<>]'
    r'|\belapsed\w*\}?"?\s*(?:-(?:lt|le|gt|ge)\s|[<>]=?)'
    r'|\$\(\(\s*(?:\$\(date \+%s\)|\$\{?(?:EPOCH)?SECONDS\}?)\s*-[^)]*\)\)"?\s+-(?:lt|le|gt|ge)\s'
    r'|assert(?:Less|Greater)\w*\(\s*\w*elapsed')
TIMEOUT_CMD = re.compile(
    r'(?:^|[;&|(!{`]|\b(?:then|do|else|if|while|until|exec|command|env)\s)\s*(?:\w+=\S*\s+)*'
    r'g?timeout\s+(?:-[-\w]+(?:[=\s][^\s-]\S*)?\s+)*'
    r'(?:"?\$\{?\w+\}?"?|\d+(?:\.\d+)?[smhd]?)\s+[\w./"\'$-]'
    r'|\balarm\s*\(?\s*[1-9]'
    r'|\bread\s+(?:-\w+\s+)*-t\s*"?[\d$]'
    r'|[(,]\s*timeout\s*=\s*(?!None\b)[\w.\'"(]'
    r'|\.(?:wait|join)\(\s*\d'
    r'|\bsetTimeout\s*\(\s*(?:\(|function\b|async\b|\w+\s*=>)|AbortSignal\.timeout\s*\(')
SCRIPT_TIMEOUT = re.compile(r'--per-script-timeout-secs[=\s]+["\']?(?:[1-9]|\$)')
INACTIVITY = re.compile(r'--inactivity\b(?!\))')
DEF_LINE = re.compile(r'^\s*(?:async\s+)?def\s')


def loop_end(lines, start):
    """Index of the line closing the shell loop opened on lines[start]."""
    depth = 0
    for index in range(start, min(len(lines), start + 120)):
        code = re.sub(r'(^|\s)#.*$', '', lines[index])
        for word in re.findall(r'(?<![\w$-])(do|done)(?![\w-])', code):
            depth += 1 if word == 'do' else -1
            if depth <= 0 and word == 'done':
                return index
    return min(len(lines) - 1, start + 1)


def brace_end(lines, start):
    depth = 0
    for index in range(start, min(len(lines), start + 120)):
        depth += lines[index].count('{') - lines[index].count('}')
        if depth <= 0 and index > start or (depth <= 0 and '}' in lines[index]):
            return index
    return min(len(lines) - 1, start + 1)


def py_block_end(lines, start, indent):
    end = start
    for index in range(start + 1, min(len(lines), start + 120)):
        text = lines[index]
        if not text.strip():
            continue
        if len(text) - len(text.lstrip()) <= indent:
            break
        end = index
    return end


def annotation(lines, index):
    match = TAG.search(lines[index])
    if match:
        return match.group(1)
    above = index - 1
    while above >= 0 and COMMENT.match(lines[above]):
        match = TAG.search(lines[above])
        if match:
            return match.group(1)
        above -= 1
    return None


def sites(text):
    lines = text.splitlines()
    for index, line in enumerate(lines):
        if COMMENT.match(line):
            continue
        kinds = []
        if SHELL_COUNTED.search(line):
            end = loop_end(lines, index)
            if any(SLEEP.search(lines[i]) for i in range(index, end + 1)):
                kinds.append('counted-poll')
        python = PY_COUNTED.match(line)
        if python:
            end = py_block_end(lines, index, len(python.group(1)))
            if any('time.sleep(' in lines[i] for i in range(index, end + 1)):
                kinds.append('counted-poll')
        if JS_COUNTED.search(line):
            end = brace_end(lines, index)
            if any(SLEEP.search(lines[i]) for i in range(index, end + 1)):
                kinds.append('counted-poll')
        if CLOCK_DEADLINE.search(line):
            kinds.append('clock-deadline')
        if TIMEOUT_CMD.search(line) and not DEF_LINE.match(line):
            kinds.append('timeout-cmd')
        if SCRIPT_TIMEOUT.search(line):
            kinds.append('script-timeout')
        if INACTIVITY.search(line):
            kinds.append('inactivity')
        for kind in kinds:
            yield index + 1, kind, annotation(lines, index), line.strip()


def paths(arguments):
    if arguments:
        chosen = [pathlib.Path(a) for a in arguments]
    else:
        chosen = sorted(p for p in (ROOT / 'tests').rglob('*') if p.is_file() and p.suffix in SUFFIXES)
    return [p for p in chosen if p.resolve() != SELF_TEST]


def display(path):
    try:
        return str(path.resolve().relative_to(ROOT))
    except ValueError:
        return str(path)


def main(argv):
    if not argv or argv[0] in ('-h', '--help'):
        print(__doc__.strip())
        return 0 if argv else 2
    action, arguments = argv[0], argv[1:]
    if action not in ('report', 'check'):
        print(f'fm-test-fixed-waits: unknown action {action!r}', file=sys.stderr)
        return 2
    found = unannotated = invalid = 0
    for path in paths(arguments):
        try:
            text = path.read_text(errors='replace')
        except OSError as error:
            print(f'fm-test-fixed-waits: cannot read {path}: {error}', file=sys.stderr)
            return 2
        name = display(path)
        for line, kind, tag, statement in sites(text):
            found += 1
            if tag is not None and tag not in CLASSES:
                invalid += 1
                print(f'{name}:{line}: fixed-wait annotation {tag!r} is not one of {", ".join(CLASSES)}',
                      file=sys.stderr if action == 'check' else sys.stdout)
                continue
            if action == 'report':
                print(f'{name}:{line}\t{kind}\t{tag or "unannotated"}\t{statement}')
            elif tag is None:
                unannotated += 1
                print(f'{name}:{line}: fixed wall-clock {kind} decides this test; wait with '
                      'fm_test_wait_until (tests/lib.sh) or annotate '
                      '"# fixed-wait: negative-assertion|product-timeout|pacing - <reason>"',
                      file=sys.stderr)
    if action == 'report':
        print(f'FIXED_WAITS sites={found} invalid={invalid}')
        return 0
    return 1 if unannotated or invalid else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
