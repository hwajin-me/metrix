"""Change only dedicated churn fixtures on the local Synapse test server."""
import argparse
import json
from pathlib import Path
import uuid
from urllib.parse import quote

import requests

from synapse_concurrent import request


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("phase", choices=["setup", "change", "restore", "check"])
    phase = parser.parse_args().phase
    path = Path("churn.json")
    state = json.loads(path.read_text()) if path.exists() else {}
    secrets = json.loads(Path("fixture.json").read_bytes())
    with requests.Session() as host, requests.Session() as user:
        for session, key in [(host, "guestone"), (user, "dual")]:
            session.trust_env = False
            session.headers["Authorization"] = "Bearer " + secrets[key]

        def joined():
            return set(request(user, "GET", "joined_rooms")["joined_rooms"])

        def join(name):
            if state[name] not in joined():
                request(user, "POST", "join/" + state[name], json={})

        def leave(name):
            if state[name] in joined():
                request(user, "POST", "rooms/" + state[name] + "/leave", json={})

        def link(enabled):
            route = "rooms/" + state["old"] + "/state/m.space.child/" + quote(state["room"], safe="")
            request(host, "PUT", route, json={"via": ["localhost:18048"]} if enabled else {})

        if phase == "setup":
            for name in ("old", "room", "new"):
                if name in state:
                    continue
                body = {"preset": "public_chat", "name": "Churn " + name}
                if name != "room":
                    body["creation_content"] = {"type": "m.space"}
                state[name] = request(host, "POST", "createRoom", json=body)["room_id"]
                path.write_text(json.dumps(state))
            if "message" not in state:
                route = "rooms/" + state["room"] + "/send/m.room.message/" + uuid.uuid4().hex
                state["message"] = request(host, "PUT", route, json={
                    "msgtype": "m.text", "body": "retained before leaving"})["event_id"]
                path.write_text(json.dumps(state))
        if phase in ("setup", "restore"):
            join("old")
            join("room")
            link(True)
            leave("new")
        elif phase == "change":
            join("new")
            link(False)
            leave("room")
            leave("old")
        current = joined()
        print("joined", len(current), "fixture joined", sorted(k for k, v in state.items() if v in current))


if __name__ == "__main__":
    main()
