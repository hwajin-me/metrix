#!/usr/bin/env python3
"""Check a local App Store export. Never upload or print signing material."""
import argparse
import json
import plistlib
import subprocess
import tempfile
from pathlib import Path


def require(ok, message):
    if not ok:
        raise ValueError(message)


def entitlements(bundle):
    result = subprocess.run(
        ["/usr/bin/codesign", "-d", "--entitlements", ":-", str(bundle)],
        check=True, capture_output=True)
    return plistlib.loads(result.stdout)


def verify(app, topic, read_entitlements=entitlements):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == topic, "APNs topic differs from iOS bundle ID")
    require(info.get("MetrixAPNSEnvironment") == "production", "Gateway destination is not production")
    ext = app / "PlugIns" / "MetrixNotifications.appex"
    extension = plistlib.loads((ext / "Info.plist").read_bytes())
    require(extension["CFBundleIdentifier"] == topic + ".NotificationService", "Wrong notification extension ID")
    require(extension["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.usernotifications.service",
            "Missing notification service extension")
    actions = json.loads((app / "Metadata.appintents" / "extract.actionsdata").read_bytes())["actions"]
    filters = [a for key, a in actions.items() if key.split(".")[-1] == "MessageFocusIntent"]
    expected = {"alerts", "audience", "senderIDs", "messageContains", "silenceMatches"}
    require(len(filters) == 1 and expected <= {p["name"] for p in filters[0]["parameters"]},
            "Incomplete Apple Focus filter metadata")
    main, service = read_entitlements(app), read_entitlements(ext)
    require(main.get("aps-environment") == "production", "Signed aps-environment is not production")
    for signed in (main, service):
        require(not signed.get("get-task-allow"), "Development signing detected")
        require("group.us.myong.metrix" in signed.get("com.apple.security.application-groups", []),
                "Missing shared notification app group")
    shared = set(main.get("keychain-access-groups", [])) & set(service.get("keychain-access-groups", []))
    require(any(group.endswith(".group.us.myong.metrix") for group in shared), "Missing shared keychain group")
    kv = "com.apple.developer.ubiquity-kvstore-identifier"
    require(main.get(kv) and main[kv] == service.get(kv), "Missing or inconsistent iCloud routing store")
    for capability in ("communication", "time-sensitive"):
        require(main.get("com.apple.developer.usernotifications." + capability) is True,
                "Missing notification capability: " + capability)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--topic", default="us.myong.metrix")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="metrix-ipa-") as work:
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(args.ipa), work], check=True)
        apps = list((Path(work) / "Payload").glob("*.app"))
        require(len(apps) == 1, "Expected one app in IPA")
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(apps[0])], check=True)
        verify(apps[0], args.topic)
    print("iOS export verified: production APNs, extension, shared stores and Apple Focus")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError, plistlib.InvalidFileException) as exc:
        raise SystemExit("iOS push verification failed: " + str(exc))
