"""Exercise two temporary Matrix devices against synapse_load.py's local test account."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
from pathlib import Path
import sqlite3
import time
import uuid

import requests


def request(session, method, path, **kwargs):
    response = session.request(method, "http://127.0.0.1:18048/_matrix/client/v3/" + path,
                               allow_redirects=False, timeout=30, **kwargs)
    if response.status_code != 200:
        raise RuntimeError(f"Fixture request failed ({response.status_code})")
    return response.json()


def main():
    fixture = json.loads(Path("fixture.json").read_bytes())
    with sqlite3.connect("file:direct-fixture.sqlite?mode=ro", uri=True) as db:
        room = db.execute("select value from work where key='group-11'").fetchone()[0]
    route = f"rooms/{room}/"
    with ExitStack() as stack:
        devices = []
        for _ in range(2):
            client = stack.enter_context(requests.Session())
            client.trust_env = False
            auth = request(client, "POST", "login", json={
                "type": "m.login.password", "identifier": {"type": "m.id.user", "user": "dual"},
                "password": fixture["password"], "initial_device_display_name": "Metrix concurrent fixture"})
            client.headers["Authorization"] = "Bearer " + auth["access_token"]
            stack.callback(request, client, "POST", "logout", json={})
            devices.append((client, auth["device_id"]))
        if devices[0][1] == devices[1][1]:
            raise RuntimeError("Device registrations must be independent")
        with ThreadPoolExecutor(max_workers=2) as workers:
            def baseline(device):
                data = request(device[0], "GET", "sync", params={"timeout": 0})
                joined = data["rooms"]["join"]
                if room not in joined:
                    raise RuntimeError("Fixture room missing")
                return data["next_batch"], set(joined)

            snapshots = list(workers.map(baseline, devices))
            if snapshots[0][1] != snapshots[1][1]:
                raise RuntimeError("Room inventories differ")

            def send(device):
                txn = uuid.uuid4().hex
                path = route + "send/m.room.message/" + txn
                body = {"msgtype": "m.text", "body": "concurrent fixture " + txn}
                first = request(device[0], "PUT", path, json=body)["event_id"]
                if request(device[0], "PUT", path, json=body)["event_id"] != first:
                    raise RuntimeError("Retry created a duplicate")
                return first

            def sync(i):
                since = snapshots[i][0]
                seen = set()
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    data = request(devices[i][0], "GET", "sync", params={"timeout": 1500, "since": since})
                    since = data["next_batch"]
                    joined = data.get("rooms", {}).get("join", {}).get(room, {})
                    for event in joined.get("timeline", {}).get("events", []):
                        seen.add(event["event_id"])
                    if expected.issubset(seen):
                        return True
                return False

            # Each send uses its own connection while long polling both devices.
            expected = set()
            def long_poll(i):
                with requests.Session() as poll:
                    poll.trust_env = False
                    poll.headers.update(devices[i][0].headers)
                    return request(poll, "GET", "sync", params={"timeout": 2500, "since": snapshots[i][0]})

            polls = [workers.submit(long_poll, i) for i in range(2)]
            with ThreadPoolExecutor(max_workers=2) as writers:
                expected.update(writers.map(send, devices))
            for poll in polls:
                poll.result()
            # Replay the original cursor as after interruption before archive commit.
            if len(expected) != 2 or not all(workers.map(sync, range(2))):
                raise RuntimeError("Concurrent replay failed")
            print("PASS devices=2 inventory=", len(snapshots[0][1]), "unique sends=2 retries=2 replay=2/2")


if __name__ == "__main__":
    main()
