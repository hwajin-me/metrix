"""Offline export checks with synthetic signing data, no signing identities or upload."""
import importlib.util
import json
import plistlib
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("push", Path(__file__).with_name("verify-ios-push.py"))
push = importlib.util.module_from_spec(spec)
spec.loader.exec_module(push)


class ExportTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = Path(directory.name) / "Example.app"
        service = self.app / "PlugIns" / "MetrixNotifications.appex"
        service.mkdir(parents=True)
        self.topic = "org.example.app"
        self.info = {"CFBundleIdentifier": self.topic, "MetrixAPNSEnvironment": "production"}
        self.extension = {"CFBundleIdentifier": self.topic + ".NotificationService",
                          "NSExtension": {"NSExtensionPointIdentifier": "com.apple.usernotifications.service"}}
        self.names = ["alerts", "audience", "senderIDs", "messageContains", "silenceMatches"]
        (self.app / "Metadata.appintents").mkdir()
        self.service = {"com.apple.security.application-groups": ["group.us.myong.metrix"],
                        "keychain-access-groups": ["EXAMPLE.group.us.myong.metrix"],
                        "com.apple.developer.ubiquity-kvstore-identifier": "EXAMPLE.store"}
        self.main = {**self.service, "aps-environment": "production",
                     "com.apple.developer.usernotifications.communication": True,
                     "com.apple.developer.usernotifications.time-sensitive": True}

    def verify(self):
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.info))
        (self.app / "PlugIns/MetrixNotifications.appex/Info.plist").write_bytes(plistlib.dumps(self.extension))
        action = {"parameters": [{"name": name} for name in self.names]}
        (self.app / "Metadata.appintents/extract.actionsdata").write_text(
            json.dumps({"actions": {"MessageFocusIntent": action}}))
        push.verify(self.app, self.topic, lambda bundle: self.main if bundle == self.app else self.service)

    def test_valid(self):
        self.verify()

    def test_mismatches(self):
        for source, key, value in [
            (self.info, "MetrixAPNSEnvironment", "development"),
            (self.info, "CFBundleIdentifier", "wrong"),
            (self.main, "aps-environment", "development"),
            (self.main, "get-task-allow", True),
            (self.extension, "CFBundleIdentifier", "wrong"),
            (self.service, "keychain-access-groups", []),
            (self.service, "com.apple.security.application-groups", []),
            (self.service, "com.apple.developer.ubiquity-kvstore-identifier", "wrong"),
            (self.main, "com.apple.developer.usernotifications.time-sensitive", False),
        ]:
            with self.subTest(key=key):
                original = source.copy()
                source[key] = value
                with self.assertRaises(ValueError):
                    self.verify()
                source.clear()
                source.update(original)

    def test_incomplete_focus(self):
        self.names.remove("senderIDs")
        with self.assertRaises(ValueError):
            self.verify()


if __name__ == "__main__":
    unittest.main()
