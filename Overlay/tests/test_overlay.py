"""Runs overlay.py and sync-upstream.sh on a small stand-in for upstream."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

OVERLAY = Path(__file__).resolve().parent.parent
CONF = """\
[values]
BUNDLE_ID = us.myong.plic
APP_GROUP = group.us.myong.plic
PLIC_HOST = plic.myong.us
OAUTH_SCHEME = us.myong.plic
DEVELOPMENT_TEAM = TEAM_NOT_SET
[replace]
group.TEAM.im.plic => ${APP_GROUP}
re:(?<![\\w.])im\\.plic(?!\\w) => ${BUNDLE_ID}
[leaks]
\\bim\\.plic\\b
[paths]
App
"""
LINES = [f"line {n}" for n in range(1, 41)]


class OverlayTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        self.up, self.fork = self.dir / "up", self.dir / "fork"
        (self.up / "App").mkdir(parents=True)
        (self.up / "App/a.swift").write_text("\n".join(LINES) + "\n")
        (self.up / "App/id.swift").write_text('"group.TEAM.im.plic" "im.plic.ios" "claim.plic"\n')
        (self.up / "Secrets.xcconfig.example").write_text("BUNDLE_ID_PREFIX = im.plic\n")
        self.run_(self.up, "git", "init", "-qb", "main")
        self.commit(self.up)
        self.run_(self.dir, "git", "clone", "-q", "up", "fork")
        for name in ["overlay.py", "sync-upstream.sh", ".gitignore"]:
            (self.fork / "Overlay").mkdir(exist_ok=True)
            shutil.copy2(OVERLAY / name, self.fork / "Overlay" / name)
        (self.fork / "Overlay/overlay.conf").write_text(CONF)
        (self.fork / "Overlay/Files/App").mkdir(parents=True)
        (self.fork / "Overlay/Files/App/ours.swift").write_text("ours\n")
        self.overlay("series")
        for number, line in [(1, 10), (2, 11)]:  # the second builds on the first
            self.edit(self.fork / "Overlay/.series/App/a.swift", f"line {line}", f"ours {line}")
            self.overlay("save", f"000{number}-test")
        self.commit(self.fork)

    def run_(self, cwd, *args, ok=True):
        env = {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME": str(self.dir), "UPSTREAM_URL": str(self.up)}
        for who in ["AUTHOR", "COMMITTER"]:
            env.update({f"GIT_{who}_NAME": "t", f"GIT_{who}_EMAIL": "t@example.org"})
        result = subprocess.run(args, cwd=cwd, env=env, capture_output=True, text=True)
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        return result.stdout + result.stderr

    def overlay(self, *args, ok=True):
        return self.run_(self.fork, "Overlay/overlay.py", *args, ok=ok)

    def sync(self, ok=True):
        return self.run_(self.fork, "Overlay/sync-upstream.sh", ok=ok)

    def commit(self, repo):
        self.run_(repo, "git", "add", "-A")
        self.run_(repo, "git", "commit", "-qm", "change")

    def edit(self, file, old, new):
        text = file.read_text()
        self.assertIn(old + "\n", text)
        file.write_text(text.replace(old + "\n", new + "\n"))

    def tree(self, path):
        return (self.fork / "Overlay/.tree" / path).read_text()

    def test_apply(self):
        self.overlay("apply")
        self.assertIn("ours 10\nours 11\n", self.tree("App/a.swift"))
        self.assertEqual(self.tree("App/id.swift"), '"group.us.myong.plic" "us.myong.plic.ios" "claim.plic"\n')
        self.assertEqual(self.tree("App/ours.swift"), "ours\n")
        self.assertIn("BUNDLE_ID_PREFIX = us.myong.plic", self.tree("Secrets.xcconfig"))
        self.assertFalse((self.fork / "Overlay/.tree/Overlay").exists())
        self.assertEqual(self.run_(self.fork, "git", "status", "--porcelain"), "")

    def test_sync_carries_patches_over_nearby_changes_and_new_files(self):
        # Within the patches' context, so a plain apply would refuse it.
        self.edit(self.up / "App/a.swift", "line 8", "upstream 8")
        self.edit(self.up / "App/a.swift", "line 1", "new\nline 1")
        (self.up / "App/new.swift").write_text('"im.plic.new"\n')
        self.commit(self.up)
        self.sync()
        self.assertIn("upstream 8\nline 9\nours 10\nours 11\n", self.tree("App/a.swift"))
        self.assertEqual(self.tree("App/new.swift"), '"us.myong.plic.new"\n')
        self.assertEqual(self.run_(self.fork, "git", "status", "--porcelain"), "")
        head = self.run_(self.fork, "git", "rev-parse", "HEAD")
        self.sync()
        self.assertEqual(self.run_(self.fork, "git", "rev-parse", "HEAD"), head)

    def test_conflict_is_named_and_can_be_resolved(self):
        self.edit(self.up / "App/a.swift", "line 10", "upstream 10")
        self.commit(self.up)
        self.assertIn("CONFLICT in 0001-test", self.sync(ok=False))
        self.overlay("save", ok=False)
        series = self.fork / "Overlay/.series"
        # The second patch touches the next line, so it stops there as well.
        for eleven, done in [("line 11", False), ("ours 11", True)]:
            text = "\n".join(LINES).replace("line 10", "both 10").replace("line 11", eleven)
            (series / "App/a.swift").write_text(text + "\n")
            self.run_(series, "git", "add", "-A")
            self.run_(series, "git", "-c", "core.editor=true", "rebase", "--continue", ok=done)
        self.overlay("save")
        self.commit(self.fork)
        self.sync()
        self.assertIn("both 10\nours 11\n", self.tree("App/a.swift"))

    def test_patch_upstream_adopted_is_dropped(self):
        self.edit(self.up / "App/a.swift", "line 10", "ours 10")
        self.commit(self.up)
        self.sync()
        self.assertEqual([p.name for p in sorted((self.fork / "Overlay/Patches").glob("*.patch"))], ["0002-test.patch"])

    def test_a_setting_that_matches_nothing_stops(self):
        (self.up / "App/id.swift").write_text('"group.OTHER.im.plic"\n')
        self.commit(self.up)
        self.assertIn("nothing matches", self.sync(ok=False))

    def test_identity_left_behind_stops(self):
        (self.up / "App/b.swift").write_text('"x.im.plic"\n')
        self.commit(self.up)
        self.assertIn("App/b.swift:1", self.sync(ok=False))

    def test_changed_upstream_files_stop(self):
        (self.fork / "App/a.swift").write_text("edited\n")
        self.assertIn("uncommitted", self.overlay("apply", ok=False))

    def test_unsaved_series_is_kept(self):
        self.overlay("series")
        series = self.fork / "Overlay/.series"
        self.edit(series / "App/a.swift", "line 20", "ours 20")
        self.run_(series, "git", "commit", "-qam", "0003-mine")
        self.assertIn("not in Overlay/Patches", self.overlay("series", ok=False))
        self.overlay("save")
        self.overlay("series")

    def test_upstream_taking_our_file_name_stops(self):
        (self.up / "App/ours.swift").write_text("theirs\n")
        self.commit(self.up)
        self.assertIn("upstream now has App/ours.swift", self.sync(ok=False))


if __name__ == "__main__":
    unittest.main()
