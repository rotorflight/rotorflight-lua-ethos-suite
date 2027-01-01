#!/usr/bin/env python3
"""The CI harness jobs, read from one metadata file per harness (issue #2585).

Every harness script that runs in CI has a `<stem>.ci.json` file next to it:

    bin/telemetry_slot_budget/verify_telemetry_slot_budget.ci.json
    bin/telemetry_slot_budget/verify_telemetry_slot_budget.lua

A pull request that adds a harness adds those two files in the harness's own
directory and nothing else. The job list is no longer one shared file that
every such pull request edits in the same place.

A harness that is not a CI job has no `.ci.json`, and is not picked up. The
file holds:

    id         unique, lower-case, used in the job's identity
    name       the job's display name, as shown in the Actions UI
    step       the text of the step that runs the harness
    script     the harness path, relative to the repository root; it must be
               `<directory>/<stem>.lua` for the `<stem>.ci.json` it sits in
    rationale  why the harness exists, one paragraph or more

Commands:

    python bin/ci/harnesses.py --self-test      prove the reader can go red
    python bin/ci/harnesses.py                  print the jobs as JSON
    python bin/ci/harnesses.py --github-output  write the job matrices to $GITHUB_OUTPUT

GitHub makes at most MATRIX_LIMIT (256) jobs from one matrix, and from a larger
one it makes none, without a red check on the pull request (#2937). The jobs are
therefore dealt out to MATRICES matrices, one job in pr.yml for each. The reader
goes red when they do not fit, so a pull request cannot pass with harnesses that
did not run. It also goes red when pr.yml does not have the jobs MATRICES needs,
or when their bodies differ.
"""

import glob
import json
import os
import re
import shutil
import sys
import tempfile
from collections import namedtuple

Harness = namedtuple("Harness", "id name step script rationale")

FIELDS = ("id", "name", "step", "script", "rationale")
ID_PATTERN = re.compile(r"^[a-z0-9][a-z0-9-]*$")

# GitHub: at most 256 jobs from one matrix. pr.yml has one job per matrix: `harness` and
# `harness-2` up to `harness-MATRICES`. workflow_problems() checks that it does, so raising
# MATRICES without the job fails the reader instead of dropping jobs.
MATRIX_LIMIT = 256
MATRICES = 2
WORKFLOW = os.path.join(".github", "workflows", "pr.yml")
REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))


class HarnessError(Exception):
    pass


def _text(path, data, key):
    value = data.get(key)
    if not isinstance(value, str):
        raise HarnessError("%s: %r must be a string" % (path, key))
    # The rationale may be empty: some harnesses have none written down yet.
    if key != "rationale" and not value.strip():
        raise HarnessError("%s: %r must not be empty" % (path, key))
    if key != "rationale" and "\n" in value:
        raise HarnessError("%s: %r must be one line" % (path, key))
    return value.strip("\n") if key == "rationale" else value


def load_one(path, root):
    """Parse and check one `<stem>.ci.json`. Returns a Harness or raises HarnessError."""
    rel = os.path.relpath(path, root).replace("\\", "/")
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as err:
        raise HarnessError("%s: not readable JSON (%s)" % (rel, err))
    if not isinstance(data, dict):
        raise HarnessError("%s: must be a JSON object" % rel)

    missing = [key for key in FIELDS if key not in data]
    if missing:
        raise HarnessError("%s: missing %s" % (rel, ", ".join(missing)))
    extra = sorted(set(data) - set(FIELDS))
    if extra:
        raise HarnessError("%s: unknown keys %s" % (rel, ", ".join(extra)))

    job_id = _text(rel, data, "id")
    if not ID_PATTERN.match(job_id):
        raise HarnessError("%s: id %r must be lower-case letters, digits and dashes" % (rel, job_id))
    name = _text(rel, data, "name")
    step = _text(rel, data, "step")
    rationale = _text(rel, data, "rationale")

    script = _text(rel, data, "script").replace("\\", "/")
    directory = os.path.dirname(rel)
    stem = os.path.basename(rel)[: -len(".ci.json")]
    expected = "%s/%s.lua" % (directory, stem)
    if script != expected:
        raise HarnessError("%s: script must be %s, got %s" % (rel, expected, script))
    if not os.path.isfile(os.path.join(root, script)):
        raise HarnessError("%s: script %s does not exist" % (rel, script))

    return Harness(job_id, name, step, script, rationale)


def discover(root):
    """Every CI harness under bin/, sorted by path. Raises HarnessError on the first bad file."""
    paths = sorted(glob.glob(os.path.join(root, "bin", "*", "*.ci.json")))
    jobs = []
    seen = {}
    for path in paths:
        job = load_one(path, root)
        if job.id in seen:
            raise HarnessError("id %r is used twice: %s and %s" % (
                job.id, seen[job.id], os.path.relpath(path, root).replace("\\", "/")))
        seen[job.id] = os.path.relpath(path, root).replace("\\", "/")
        jobs.append(job)
    return jobs


def matrix_for(jobs):
    """The strategy.matrix value for the harness job.

    A strategy.matrix is an object. The jobs go under "include": a bare list is
    refused by the workflow, and then the harness job never starts (run 39061812227).
    """
    return {"include": [
        {"id": j.id, "name": j.name, "step": j.step, "script": j.script} for j in jobs
    ]}


def split(jobs, matrices=MATRICES, limit=MATRIX_LIMIT):
    """The jobs dealt out to `matrices` lists of near-equal size, in order.

    Raises HarnessError when the jobs do not fit: GitHub runs none of the jobs of a
    matrix with more than `limit` of them (#2937), so the total may not exceed
    `matrices * limit`. Near-equal sizes then keep every matrix within `limit`. An
    empty list is a matrix with no jobs, and pr.yml leaves its job out for that case.
    """
    if len(jobs) > matrices * limit:
        raise HarnessError(
            "%d harness jobs do not fit in %d matrices of %d: add a matrix job to pr.yml and raise MATRICES"
            % (len(jobs), matrices, limit))
    size = -(-len(jobs) // matrices) if jobs else 0
    return [jobs[i * size:(i + 1) * size] for i in range(matrices)]


def github_output(jobs, matrices=MATRICES, limit=MATRIX_LIMIT):
    """The lines for $GITHUB_OUTPUT, and the chunks they describe.

    matrix and count for the first matrix, matrix2 and count2 for the second, and so on:
    the names pr.yml reads. Raises HarnessError when the jobs do not fit.
    """
    chunks = split(jobs, matrices, limit)
    lines = []
    for i, chunk in enumerate(chunks):
        n = "" if i == 0 else str(i + 1)
        lines.append("matrix%s=%s\n" % (n, json.dumps(matrix_for(chunk), separators=(",", ":"))))
        lines.append("count%s=%d\n" % (n, len(chunk)))
    return chunks, "".join(lines)


def _job_blocks(text):
    """The harness jobs of pr.yml (`harness`, `harness-N`), each as the list of its lines."""
    blocks = {}
    current = None
    for line in text.splitlines():
        job = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if job:
            current = job.group(1) if re.match(r"^harness(-\d+)?$", job.group(1)) else None
            if current:
                blocks[current] = []
            continue
        if re.match(r"^  \S", line):
            current = None
        elif current:
            blocks[current].append(line)
    return blocks


def _job_shape(block):
    """A harness job's lines that must match across the matrices: not its name, needs, if,
    matrix or comments, which differ by design."""
    shape = []
    for line in block:
        s = line.strip()
        if not s or s.startswith("#") or s.startswith(("name:", "needs:", "if:", "matrix:")):
            continue
        shape.append(s)
    return shape


def workflow_problems(text, matrices=MATRICES):
    """What is wrong with pr.yml's harness jobs, as a list of messages (empty when right).

    The jobs must be `harness` and `harness-2` up to `harness-<matrices>`, each reading its
    own matrix output, and their bodies must match: a change to one and not the others is
    a different image or step on one matrix (#2859). Checked here so that a raised MATRICES,
    or a copy that drifts, fails the reader rather than dropping or moving jobs.
    """
    problems = []
    blocks = _job_blocks(text)
    expected = ["harness"] + ["harness-%d" % i for i in range(2, matrices + 1)]
    if sorted(blocks) != sorted(expected):
        problems.append("pr.yml has harness jobs %s, expected %s for %d matrices"
                        % (", ".join(sorted(blocks)), ", ".join(sorted(expected)), matrices))
    for name in sorted(blocks):
        if name not in expected:
            continue
        output = "matrix" if name == "harness" else "matrix%s" % name.split("-", 1)[1]
        key = "fromJson(needs.harness-discover.outputs.%s)" % output
        if not any(key in line for line in blocks[name]):
            problems.append("%s does not read needs.harness-discover.outputs.%s" % (name, output))
        if "%s: ${{ steps.discover.outputs.%s }}" % (output, output) not in text:
            problems.append("harness-discover does not declare the %s output" % output)
    shapes = {name: _job_shape(blocks[name]) for name in blocks if name in expected}
    if "harness" in shapes:
        for name in sorted(shapes):
            if shapes[name] != shapes["harness"]:
                problems.append("%s differs from harness: its job body must be the same" % name)
    return problems


def _write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")


_VALID = {
    "id": "sample-job",
    "name": "A sample job",
    "step": "Check the sample",
    "script": "bin/sample/verify_sample.lua",
    "rationale": "A sample harness for the self-test.",
}


def self_test():
    """Build a scratch tree and check that the reader accepts a good one and refuses each bad one."""
    failures = []

    def expect(label, root, ok):
        try:
            discover(root)
            accepted = True
        except HarnessError:
            accepted = False
        if accepted != ok:
            failures.append(label)
        print("  %s  %s" % ("ok  " if accepted == ok else "FAIL", label))

    def tree(metadata, make_script=True):
        root = tempfile.mkdtemp(prefix="harness-selftest-")
        if make_script:
            script = os.path.join(root, "bin", "sample", "verify_sample.lua")
            os.makedirs(os.path.dirname(script), exist_ok=True)
            with open(script, "w", encoding="utf-8") as f:
                f.write("-- sample\n")
        meta = os.path.join(root, "bin", "sample", "verify_sample.ci.json")
        if isinstance(metadata, str):
            os.makedirs(os.path.dirname(meta), exist_ok=True)
            with open(meta, "w", encoding="utf-8") as f:
                f.write(metadata)
        elif metadata is not None:
            _write(meta, metadata)
        return root

    roots = []

    def check(label, metadata, ok, make_script=True):
        root = tree(metadata, make_script)
        roots.append(root)
        expect(label, root, ok)

    check("a valid harness is accepted", dict(_VALID), True)
    check("no harness at all is accepted (an empty register, not an error)", None, True, make_script=False)
    check("a missing field is refused", {k: v for k, v in _VALID.items() if k != "step"}, False)
    check("an unknown field is refused", dict(_VALID, extra="x"), False)
    check("broken JSON is refused", "{ not json", False)
    check("an empty name is refused", dict(_VALID, name="  "), False)
    check("a multi-line step is refused", dict(_VALID, step="a\nb"), False)
    check("an id with capitals is refused", dict(_VALID, id="Sample"), False)
    check("a script that is not the file's own stem is refused", dict(_VALID, script="bin/sample/other.lua"), False)
    check("a script that does not exist is refused", dict(_VALID), False, make_script=False)

    dup = tempfile.mkdtemp(prefix="harness-selftest-")
    roots.append(dup)
    os.makedirs(os.path.join(dup, "bin", "a"))
    os.makedirs(os.path.join(dup, "bin", "b"))
    for d, stem in (("a", "verify_a"), ("b", "verify_b")):
        with open(os.path.join(dup, "bin", d, stem + ".lua"), "w", encoding="utf-8") as f:
            f.write("-- x\n")
        _write(os.path.join(dup, "bin", d, stem + ".ci.json"), dict(_VALID, script="bin/%s/%s.lua" % (d, stem)))
    expect("two harnesses with the same id are refused", dup, False)

    # The matrix the workflow gets must be an object with the jobs under "include".
    good_root = tree(dict(_VALID))
    roots.append(good_root)
    matrix = matrix_for(discover(good_root))
    shaped = (isinstance(matrix, dict) and list(matrix) == ["include"]
              and len(matrix["include"]) == 1
              and matrix["include"][0]["script"] == _VALID["script"])
    if not shaped:
        failures.append("the matrix is an object with the jobs under include")
    print("  %s  the matrix is an object with the jobs under include" % ("ok  " if shaped else "FAIL"))

    # The jobs are dealt out without loss or reordering, and a set that does not fit is refused.
    def fake(n):
        return [Harness("job-%d" % i, "name %d" % i, "step", "bin/x/verify_x.lua", "") for i in range(n)]

    def split_ok(label, ok):
        if not ok:
            failures.append(label)
        print("  %s  %s" % ("ok  " if ok else "FAIL", label))

    # Explicit sizes: these checks pin the split itself, not the constants pr.yml is wired to.
    two = split(fake(300), 2, 256)
    split_ok("300 jobs are dealt out to two matrices of 150", [len(c) for c in two] == [150, 150])
    split_ok("the dealt jobs keep their order and lose none",
             [j.id for c in two for j in c] == ["job-%d" % i for i in range(300)])
    split_ok("the largest fit is accepted: 512 jobs in two matrices of 256",
             [len(c) for c in split(fake(512), 2, 256)] == [256, 256])
    refused = False
    try:
        split(fake(513), 2, 256)
    except HarnessError:
        refused = True
    split_ok("513 jobs, more than two matrices of 256 hold, are refused", refused)
    split_ok("no jobs give two empty matrices", [len(c) for c in split([], 2, 256)] == [0, 0])

    # The $GITHUB_OUTPUT lines pr.yml reads: the key names, one line each, and the counts.
    chunks, text = github_output(fake(3), 2, 256)
    lines = text.splitlines()
    split_ok("the output holds matrix, count, matrix2 and count2, one line each",
             [line.split("=", 1)[0] for line in lines] == ["matrix", "count", "matrix2", "count2"])
    split_ok("the output counts the jobs of each matrix: 2 and 1",
             lines[1] == "count=2" and lines[3] == "count2=1")
    split_ok("the output's matrix is one JSON object with the jobs under include",
             json.loads(lines[0].split("=", 1)[1]) == matrix_for(chunks[0])
             and len(json.loads(lines[2].split("=", 1)[1])["include"]) == 1)
    refused = False
    try:
        github_output(fake(5), 2, 2)
    except HarnessError:
        refused = True
    split_ok("a set that does not fit writes no output: it is refused", refused)

    # pr.yml itself: the real workflow is wired to MATRICES, and the checks go red when it is not.
    real = os.path.join(REPO_ROOT, WORKFLOW)
    with open(real, "r", encoding="utf-8") as f:
        workflow = f.read()
    split_ok("pr.yml has the harness jobs MATRICES needs, with matching bodies",
             workflow_problems(workflow, MATRICES) == [])
    split_ok("raising MATRICES without a harness-3 job is refused",
             workflow_problems(workflow, MATRICES + 1) != [])
    at = workflow.index("\n  harness-2:")
    where = workflow.index("    runs-on: ubuntu-24.04", at)
    drifted = workflow[:where] + "    runs-on: ubuntu-22.04" + workflow[where + len("    runs-on: ubuntu-24.04"):]
    split_ok("a harness-2 body that drifts from harness is refused",
             any("differs" in p for p in workflow_problems(drifted, MATRICES)))
    split_ok("a matrix job that reads the wrong output is refused",
             any("does not read" in p for p in workflow_problems(
                 workflow.replace("outputs.matrix2) }}", "outputs.matrix) }}", 1), MATRICES)))

    for root in roots:
        shutil.rmtree(root, ignore_errors=True)

    if failures:
        print("FAILED: %s" % ", ".join(failures))
        return 1
    print("ALL CHECKS PASSED")
    return 0


def main(argv):
    root = REPO_ROOT
    if "--self-test" in argv:
        return self_test()
    try:
        jobs = discover(root)
    except HarnessError as err:
        print("harness metadata: %s" % err, file=sys.stderr)
        return 1
    if not jobs:
        print("harness metadata: no bin/*/*.ci.json found", file=sys.stderr)
        return 1
    if "--github-output" in argv:
        try:
            with open(os.path.join(root, WORKFLOW), "r", encoding="utf-8") as f:
                problems = workflow_problems(f.read(), MATRICES)
            if problems:
                raise HarnessError("; ".join(problems))
            chunks, line = github_output(jobs)
        except (OSError, HarnessError) as err:
            print("harness metadata: %s" % err, file=sys.stderr)
            return 1
        out = os.environ.get("GITHUB_OUTPUT")
        if out:
            with open(out, "a", encoding="utf-8") as f:
                f.write(line)
        else:
            sys.stdout.write(line)
        print("%d harness jobs in %d matrices: %s" % (len(jobs), len(chunks), ", ".join(str(len(c)) for c in chunks)))
        return 0
    print(json.dumps(matrix_for(jobs)["include"], indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
