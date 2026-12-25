#!/usr/bin/env python3
"""Check that the files and tests named in docs/requirements-traceability.md exist.

Only the Code and Test columns of its tables are read. Every backticked name there is
either `Suite.test` (a `func test` in Suite.swift under MetrixTests or a UI test
folder) or a file (a path from the top of the repository, or a file name that only
one file has). It also checks the status words, that "met and tested" rows name a
test, that IDs are unique, and that relative links in docs/*.md lead somewhere.
It does not judge whether a test covers its requirement.
"""
import pathlib
import re
import subprocess
import sys

TOP = pathlib.Path(__file__).resolve().parent.parent
TABLE = TOP / "docs" / "requirements-traceability.md"
STATUSES = ["met and tested", "met but untested", "partly", "missing", "needs a device", "not applicable"]
EXTENSIONS = {"swift", "md", "py", "sh", "yml", "json", "plist", "entitlements", "xcprivacy", "pbxproj", "go", "xcconfig"}


def main():
    listed = subprocess.run(["git", "-C", str(TOP), "ls-files", "--cached", "--others", "--exclude-standard"],
                            check=True, capture_output=True, text=True).stdout.splitlines()
    files = [f for f in listed if (TOP / f).is_file()]
    names = {}
    for f in files:
        names.setdefault(pathlib.PurePosixPath(f).name, []).append(f)
    suites = {pathlib.PurePosixPath(f).stem: f for f in files
              if f.endswith(".swift") and (f.startswith("MetrixTests/") or "/UITests/" in f)}

    errors, seen, counts = [], set(), dict.fromkeys(STATUSES, 0)
    for number, line in enumerate(TABLE.read_text().splitlines(), 1):
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if not line.startswith("|") or len(cells) != 7 or not re.fullmatch(r"[A-Z]+(-[A-Z]+)*-\d+", cells[0]):
            continue
        where = f"line {number}, {cells[0]}"
        identifier, _, _, code, test, status, _ = cells
        if identifier in seen:
            errors.append(f"{where}: ID used twice")
        seen.add(identifier)
        if status not in counts:
            errors.append(f"{where}: unknown status '{status}'")
            continue
        counts[status] += 1
        if status == "met and tested" and "`" not in test:
            errors.append(f"{where}: 'met and tested' without a test")
        for token in re.findall(r"`([^`]+)`", code + " " + test):
            match = re.fullmatch(r"(\w+)\.(\w+)", token)
            if match and match[2] not in EXTENSIONS:
                suite, function = match.groups()
                if suite not in suites:
                    errors.append(f"{where}: no test file {suite}.swift")
                elif not re.search(rf"func\s+{function}\s*[(<]", (TOP / suites[suite]).read_text()):
                    errors.append(f"{where}: no test {token}")
            elif not (TOP / token).is_file() and len(names.get(token, [])) != 1:
                found = names.get(token, [])
                errors.append(f"{where}: {'ambiguous' if found else 'no'} file {token} {found}")

    for document in sorted((TOP / "docs").rglob("*.md")):
        for target in re.findall(r"\]\(([^)\s#]+)(?:#[^)]*)?\)", document.read_text()):
            if not re.match(r"[a-z]+:", target) and not (document.parent / target).exists():
                errors.append(f"{document.relative_to(TOP)}: broken link {target}")

    for error in errors:
        print(error)
    print(f"{len(seen)} requirements: " + ", ".join(f"{s} {n}" for s, n in counts.items()))
    print(f"{len(errors)} errors")
    return 1 if errors or not seen else 0


if __name__ == "__main__":
    sys.exit(main())
