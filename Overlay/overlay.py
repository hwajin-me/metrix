#!/usr/bin/env python3
"""Lays this fork over upstream without changing a file upstream owns.

  overlay.py apply [--out DIR]    build Overlay/.tree: upstream's files at HEAD,
                                  plus Overlay/Patches, Overlay/Files and the
                                  settings in overlay.conf
  overlay.py series               open the patches as commits in Overlay/.series
  overlay.py save [NAME]          write the series back to Overlay/Patches;
                                  with NAME, first commit what is uncommitted
                                  there as that patch (new, or folded into it)
  overlay.py rebase [REV]         replay the patches from the upstream commit
                                  they were written against onto REV (HEAD)
                                  with a real three-way merge, then save
  overlay.py value NAME           print one setting

Everything is built from Overlay/.tree; nothing here writes outside Overlay/.
"""
import io
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

OVERLAY = Path(__file__).resolve().parent
ROOT = OVERLAY.parent
TREE = OVERLAY / ".tree"
SERIES = OVERLAY / ".series"
PATCHES = OVERLAY / "Patches"
FILES = OVERLAY / "Files"
BASE = PATCHES / "BASE"
OURS = [":(exclude)Overlay", ":(exclude).github/workflows/myong-*"]


def die(message):
    print(f"overlay: {message}", file=sys.stderr)
    sys.exit(1)


def git(*args, cwd=ROOT, check=True, **kwargs):
    # Inherited GIT_* would point these calls at another repository (hooks).
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_AUTHOR_NAME="overlay", GIT_AUTHOR_EMAIL="overlay@localhost",
               GIT_COMMITTER_NAME="overlay", GIT_COMMITTER_EMAIL="overlay@localhost")
    result = subprocess.run(["git", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                             "-c", "core.autocrlf=false", *args],
                            cwd=cwd, env=env, capture_output=True, **kwargs)
    if check and result.returncode:
        die(f"git {' '.join(args)}\n{result.stderr.decode(errors='replace')}")
    return result


def out(*args, **kwargs):
    return git(*args, **kwargs).stdout.decode().strip()


def patches():
    return sorted(PATCHES.glob("*.patch"))


# MARK: Settings

def config():
    sections, name = {}, None
    for raw in (OVERLAY / "overlay.conf").read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if re.fullmatch(r"\[\w+\]", line):
            name = line[1:-1]
            sections[name] = []
        else:
            sections[name].append(line)
    values = {k.strip(): v.strip() for k, v in (l.split("=", 1) for l in sections["values"])}
    secrets = ROOT / "Secrets.xcconfig"
    local = {}
    if secrets.exists():
        for line in secrets.read_text().splitlines():
            m = re.match(r"\s*(\w+)\s*=\s*([^/]*)", line)
            if m:
                local[m[1]] = m[2].strip()
    for key in values:
        chosen = os.environ.get(key) or local.get(key)
        if chosen and chosen != "your_team_id_here":
            values[key] = chosen

    for key, value in values.items():
        if not re.fullmatch(r"[A-Za-z0-9._-]+", value):
            die(f"{key} has characters an identifier cannot: {value!r}")
    host = values["PLIC_HOST"].split(".")[::-1]
    if values["OAUTH_SCHEME"].split(".")[:len(host)] != host:
        die(f"OAUTH_SCHEME must start with {'.'.join(host)}, PLIC_HOST reversed")
    sections["values"] = values
    return sections


def expand(text, values):
    return re.sub(r"\$\{(\w+)\}", lambda m: values[m[1]], text)


def text_files(tree, paths):
    for path in paths:
        root = tree / path
        if not root.exists():
            die(f"[paths] names {path}, which upstream no longer has")
        for file in [root] if root.is_file() else sorted(root.rglob("*")):
            if not file.is_file() or file.is_symlink():
                continue
            data = file.read_bytes()
            if b"\0" in data:
                continue
            try:
                yield file, data.decode("utf-8")
            except UnicodeDecodeError:
                continue


def replace_settings(tree, conf):
    rules = []
    for line in conf["replace"]:
        old, new = (part.strip() for part in line.split(" => ", 1))
        pattern = old[3:] if old.startswith("re:") else re.escape(old)
        rules.append([old, re.compile(pattern), expand(new, conf["values"]), 0])
    for file, text in text_files(tree, conf["paths"]):
        changed = text
        for rule in rules:
            changed, count = rule[1].subn(lambda _: rule[2], changed)
            rule[3] += count
        if changed != text:
            file.write_bytes(changed.encode("utf-8"))
    for old, _, new, count in rules:
        if not count:
            die(f"nothing matches {old!r} any more; check that setting in upstream")
        print(f"overlay: {old} -> {new} ({count})")

    leaks = [re.compile(p) for p in conf["leaks"]]
    found = [f"{file.relative_to(tree)}:{n}: {line.strip()[:120]}"
             for file, text in text_files(tree, conf["paths"])
             for n, line in enumerate(text.splitlines(), 1)
             if any(p.search(line) for p in leaks)]
    if found:
        die("upstream's identity is still in:\n  " + "\n  ".join(found))


def write_secrets(tree, conf):
    own = ROOT / "Secrets.xcconfig"
    base = own if own.exists() else tree / "Secrets.xcconfig.example"
    v = conf["values"]
    (tree / "Secrets.xcconfig").write_text(
        base.read_text() + "\n// This fork's identity, from Overlay/overlay.conf. The last value wins.\n"
        f"BUNDLE_ID_PREFIX = {v['BUNDLE_ID']}\nDEVELOPMENT_TEAM = {v['DEVELOPMENT_TEAM']}\n")


# MARK: Applying

def export(rev, dest):
    data = git("archive", rev, "--", ".", *OURS).stdout
    with tarfile.open(fileobj=io.BytesIO(data)) as tar:
        tar.extractall(dest)


def apply(dest):
    conf = config()
    dirty = out("status", "--porcelain", "--", ".", *OURS)
    if dirty:
        die("upstream's files have uncommitted changes, which the build would leave out.\n"
            f"Move them into a patch (overlay.py series):\n{dirty}")
    with tempfile.TemporaryDirectory(dir=OVERLAY) as tmp:
        tree = Path(tmp) / "tree"
        tree.mkdir()
        export("HEAD", tree)
        git("init", "-q", cwd=tree)  # so git apply stays inside this folder
        for patch in patches():
            result = git("apply", "--whitespace=nowarn", str(patch), cwd=tree, check=False)
            if result.returncode:
                die(f"STALE {patch.name}; run Overlay/overlay.py rebase\n{result.stderr.decode()}")
            print(f"overlay: applied {patch.name}")
        shutil.rmtree(tree / ".git")
        for file in sorted(p for p in FILES.rglob("*") if p.is_file() and p.name != ".DS_Store"):
            target = tree / file.relative_to(FILES)
            if target.exists():
                die(f"upstream now has {file.relative_to(FILES)} too; rename ours or drop it")
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(file, target)
        replace_settings(tree, conf)
        write_secrets(tree, conf)
        dest.mkdir(parents=True, exist_ok=True)
        # By checksum, so a file that did not change keeps its date and Xcode
        # does not compile it again.
        subprocess.run(["rsync", "-rlpc", "--delete", "--exclude=*.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/configuration",
                        "--exclude=/iOS/PlicMobile.xcodeproj", "--exclude=node_modules", "--exclude=.wrangler",
                        f"{tree}/", f"{dest}/"], check=True)
    print(f"overlay: {dest} is ready")


# MARK: The patch series

def open_series(base=None):
    base = base or (BASE.read_text().strip() if BASE.exists() else out("rev-parse", "HEAD"))
    if git("cat-file", "-e", f"{base}^{{commit}}", check=False).returncode:
        die(f"upstream commit {base} is not here; fetch upstream's history first")
    if SERIES.exists():
        if out("status", "--porcelain", cwd=SERIES):
            die("Overlay/.series has uncommitted work; save it or delete the folder")
        saved = SERIES / ".git/saved"
        if not saved.exists() or saved.read_text() != out("rev-parse", "HEAD", cwd=SERIES):
            die("Overlay/.series has commits that are not in Overlay/Patches; run overlay.py save or delete the folder")
        shutil.rmtree(SERIES)
    SERIES.mkdir()
    git("init", "-q", "-b", "series", cwd=SERIES)
    objects = (ROOT / out("rev-parse", "--git-common-dir") / "objects").resolve()
    (SERIES / ".git/objects/info/alternates").write_text(f"{objects}\n")
    git("reset", "-q", "--hard", base, cwd=SERIES)
    git("tag", "base", cwd=SERIES)
    for patch in patches():
        result = git("apply", "--index", "--whitespace=nowarn", str(patch), cwd=SERIES, check=False)
        if result.returncode:
            die(f"{patch.name} does not apply to its own base {base[:9]}\n{result.stderr.decode()}")
        git("commit", "-qm", patch.stem, cwd=SERIES)
    mark_saved()


def mark_saved():
    (SERIES / ".git/saved").write_text(out("rev-parse", "HEAD", cwd=SERIES))


def save_series(name=None):
    if not SERIES.exists():
        die("no series is open; run overlay.py series")
    if (SERIES / ".git/rebase-merge").exists():
        die("a rebase is under way in Overlay/.series; finish it there with git rebase --continue")
    if name:
        name = name[:-6] if name.endswith(".patch") else name
        if not re.fullmatch(r"\d{4}-[\w-]+", name):
            die("patch names look like 0004-what-it-does")
        git("add", "-A", cwd=SERIES)
        names = out("log", "--format=%s", "base..HEAD", cwd=SERIES).splitlines()
        if name in names:
            git("commit", "-qm", f"fixup! {name}", cwd=SERIES)
            git("-c", "sequence.editor=:", "rebase", "-q", "-i", "--autosquash", "base", cwd=SERIES)
        else:
            git("commit", "-qm", name, cwd=SERIES)
    if out("status", "--porcelain", cwd=SERIES):
        die("Overlay/.series has uncommitted work; name the patch it belongs to")
    commits = out("log", "--reverse", "--format=%H %s", "base..HEAD", cwd=SERIES).splitlines()
    names = [c.split(" ", 1)[1] for c in commits]
    if len(set(names)) != len(names) or names != sorted(names):
        die(f"the series must have one commit per patch, in name order: {names}")
    written = {}
    for commit in commits:
        sha, subject = commit.split(" ", 1)
        if not re.fullmatch(r"\d{4}-[\w-]+", subject):
            die(f"a commit in the series is not named like a patch: {subject}")
        diff = git("diff", "--no-color", "--no-ext-diff", "--full-index", "--binary", f"{sha}~", sha, cwd=SERIES).stdout
        if not diff:
            print(f"overlay: {subject} is empty: upstream has it now; dropped")
            continue
        if re.search(rb"^\+(<{7}|>{7}) ", diff, re.M):
            die(f"{subject} still has conflict markers")
        written[subject] = diff
    PATCHES.mkdir(exist_ok=True)
    for patch in patches():
        if patch.stem not in written:
            patch.unlink()
    for subject, diff in written.items():
        (PATCHES / f"{subject}.patch").write_bytes(diff)
    BASE.write_text(out("rev-parse", "base", cwd=SERIES) + "\n")
    mark_saved()
    print(f"overlay: saved {len(written)} patches against {BASE.read_text()[:9]}")


def rebase(rev):
    new = out("rev-parse", "--verify", f"{rev}^{{commit}}")
    open_series()
    git("tag", "-f", "newbase", new, cwd=SERIES)
    result = git("rebase", "-q", "--empty=keep", "--onto", "newbase", "base", cwd=SERIES, check=False)
    git("tag", "-f", "base", "newbase", cwd=SERIES)
    if result.returncode:
        files = out("diff", "--name-only", "--diff-filter=U", cwd=SERIES)
        stopped = SERIES / ".git/rebase-merge/message"
        patch = stopped.read_text().splitlines()[0] if stopped.exists() else "a patch"
        die(f"CONFLICT in {patch}:\n{files}\n"
            "Resolve it in Overlay/.series, git add, git rebase --continue, then Overlay/overlay.py save")
    save_series()


def main():
    command, args = (sys.argv[1] if len(sys.argv) > 1 else ""), sys.argv[2:]
    if command == "apply":
        apply(Path(args[1]).resolve() if args[:1] == ["--out"] else TREE)
    elif command == "series":
        open_series()
        print("overlay: edit in Overlay/.series, then overlay.py save NAME")
    elif command == "save":
        save_series(args[0] if args else None)
    elif command == "rebase":
        rebase(args[0] if args else "HEAD")
    elif command == "value" and args:
        print(config()["values"][args[0]])
    else:
        print(__doc__)
        sys.exit(2)


if __name__ == "__main__":
    main()
