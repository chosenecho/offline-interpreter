"""Locate the pinned engine or an explicitly selected local development tree."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

LOCK = json.loads((Path(__file__).resolve().parents[1] / "engine.lock.json").read_text(encoding="utf-8"))
REVISION = LOCK["revision"]
if not re.fullmatch("[0-9a-f]{40}", REVISION):
    raise ValueError("Expected a full engine commit ID")


def git(directory, *args):
    return subprocess.check_output(["git", "-C", str(directory), *args], encoding="utf-8").strip()


def resolve_engine(root=None, *, fetch=False):
    override = root or os.environ.get("OI_ENGINE_ROOT")
    if override:
        path = Path(override).expanduser().resolve(strict=True)
    else:
        cache = Path.home() / ".cache" / "oi-engine"
        path = cache / REVISION
        if not path.exists():
            if not fetch:
                raise FileNotFoundError("Run python tools/engine.py --fetch or set OI_ENGINE_ROOT")
            cache.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(dir=cache) as tmp:
                stage = Path(tmp) / "source"
                stage.mkdir()
                git(stage, "init", "-q")
                git(stage, "config", "core.autocrlf", "false")
                git(stage, "fetch", "--quiet", "--depth=1", "--no-tags", LOCK["repository"], REVISION)
                git(stage, "checkout", "--quiet", "--detach", REVISION)
                stage.rename(path)
        if (git(path, "rev-parse", "HEAD") != REVISION or
                git(path, "status", "--porcelain", "--untracked-files=all")):
            raise ValueError(f"Unexpected engine checkout at {path}. Use OI_ENGINE_ROOT for local edits.")
    metadata = json.loads((path / "harmony/sdk/oh-package.json5").read_text(encoding="utf-8"))
    if metadata["name"] != "offline-interpreter-engine" or metadata["version"] != LOCK["version"]:
        raise ValueError(f"Unexpected SDK package or version at {path}. See engine.lock.json.")
    return path


def compare_main(candidate_pr=None, candidate_parents=(), *, warn_on_drift=False):
    """Check the reviewed tree, allowing a merge that only changes history."""
    with tempfile.TemporaryDirectory() as tmp:
        git(tmp, "init", "--quiet")
        git(tmp, "fetch", "--quiet", "--no-tags", "--depth=1", LOCK["repository"],
            "refs/heads/main:refs/remotes/origin/main", REVISION)
        tip = git(tmp, "rev-parse", "refs/remotes/origin/main")
        same = git(tmp, "rev-parse", tip + "^{tree}") == git(tmp, "rev-parse", REVISION + "^{tree}")
        print(json.dumps({"main": tip, "locked": REVISION, "sameTree": same}))
        if not same and candidate_pr and candidate_pr > 0:
            # Verify every pinned parent in order, including the current main tip.
            chain = [REVISION, *candidate_parents, tip]
            git(tmp, "fetch", "--quiet", "--no-tags", f"--depth={len(chain)}", LOCK["repository"],
                f"refs/pull/{candidate_pr}/head:refs/remotes/origin/candidate")
            actual = git(tmp, "rev-list", "--parents", f"--max-count={len(chain)-1}",
                         "refs/remotes/origin/candidate")
            if actual.splitlines() == [f"{a} {b}" for a, b in zip(chain, chain[1:])]:
                print(f"Verified engine PR #{candidate_pr}. Merge it before the app PR.")
                return tip
        if not same:
            print(git(tmp, "diff", "--stat", REVISION, tip))
            if warn_on_drift and "candidatePr" not in LOCK and candidate_pr is None:
                print(f"::warning file=engine.lock.json::Pinned engine {REVISION[:12]} differs from "
                      f"engine main {tip[:12]}. Testing the pinned version.")
            else:
                raise SystemExit("Engine sources changed. Run SDK and app regression tests before updating engine.lock.json.")
        return tip


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fetch", action="store_true", help="Fetch the exact commit if absent")
    parser.add_argument("--root", type=Path, help="Use a local engine checkout, including uncommitted edits")
    parser.add_argument("--check-main", action="store_true", help="Compare locked sources with current main")
    parser.add_argument("--warn-on-drift", action="store_true", help="Warn on main drift for non-candidate locks")
    parser.add_argument("--allow-candidate", action="store_true", help="Verify a companion engine PR directly based on main")
    args = parser.parse_args()
    if args.check_main:
        compare_main(LOCK.get("candidatePr") if args.allow_candidate else None, LOCK.get("candidateParents", ()),
                     warn_on_drift=args.warn_on_drift)
        raise SystemExit(0)
    print(resolve_engine(args.root, fetch=args.fetch))
