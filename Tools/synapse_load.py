"""Resumable loopback Synapse fixture. Run inside a dedicated test server directory.
fixture.json supplies the synthetic dual, guestone and guesttwo test accounts.
All writes go through the client API. The homeserver database is read-only here.
"""
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import shutil
import sqlite3
import threading
import time
import uuid
from urllib.parse import quote
import requests

BASE = "http://127.0.0.1:18048/_matrix/client/v3/"
local = threading.local()
lock = threading.Lock()


def measure():
    with sqlite3.connect("file:homeserver.db?mode=ro", uri=True) as db:
        pages = db.execute("pragma page_count").fetchone()[0]
        size = db.execute("pragma page_size").fetchone()[0]
        events = db.execute("select count(*) from events").fetchone()[0]
        rooms = db.execute("select count(*) from rooms").fetchone()[0]
    return dict(bytes=pages * size, events=events, rooms=rooms, free=shutil.disk_usage(".").free)


def request(user, method, route, body):
    if not hasattr(local, "session"):
        local.session = requests.Session()
        local.session.trust_env = False
    for retry in range(12):
        response = local.session.request(method, BASE + route, json=body, timeout=60,
            headers={"Authorization": "Bearer " + accounts[user]}, allow_redirects=False)
        if response.status_code == 404 and route.startswith("directory/room/"):
            return {}
        if 200 <= response.status_code < 300:
            return response.json()
        if response.status_code == 429:
            delay = max(.2, response.json().get("retry_after_ms", 1000) / 1000,
                        float(response.headers.get("Retry-After", 0)))
            if stop.wait(delay):
                raise RuntimeError("Load stopped")
        elif response.status_code >= 500 and method == "PUT":
            time.sleep(min(10, 2 ** retry))
        else:
            raise RuntimeError((method, route.split("/")[0], response.status_code))
    raise RuntimeError("Retry budget exhausted")


def save(key, value):
    with lock:
        progress.execute("insert or replace into work values (?,?)", (key, value))
        progress.commit()


def read(key):
    with lock:
        row = progress.execute("select value from work where key=?", (key,)).fetchone()
    return row[0] if row else None


def room(key, space=None):
    existing = read(key)
    if existing:
        return existing
    # Record an alias before creation. Recover the original room if the server
    # committed the POST but the process lost the response.
    alias = read(key + "-alias")
    if alias:
        route = "directory/room/" + quote("#" + alias + ":localhost:18048", safe="")
        found = request("dual", "GET", route, {}).get("room_id")
        if found:
            save(key, found)
            return found
    else:
        alias = "metrix-" + uuid.uuid4().hex
        save(key + "-alias", alias)
    body = {"name": "Demo " + key, "preset": "public_chat", "room_alias_name": alias}
    if space is None:
        body["creation_content"] = {"type": "m.space"}
    else:
        body["initial_state"] = [{"type": "m.space.parent", "state_key": space,
            "content": {"via": ["localhost:18048"], "canonical": True}}]
    rid = request("dual", "POST", "createRoom", body)["room_id"]
    save(key, rid)
    return rid


def populate(index):
    if stop.is_set():
        return
    key = "group-" + str(index)
    if read(key + "-complete"):
        return
    if shutil.disk_usage(".").free < 32 * 1024**3:
        stop.set()
        raise RuntimeError("Insufficient free space")
    space = read("space-" + str(index // 10))
    rid = room(key, space)
    if not read(key + "-joined"):
        request("dual", "PUT", "rooms/" + space + "/state/m.space.child/" + rid,
                {"via": ["localhost:18048"]})
        for account in ("guestone", "guesttwo"):
            request(account, "POST", "join/" + rid, {})
        save(key + "-joined", "1")
    events = json.loads(read(key + "-ids") or "[]")
    try:
        for i in range(len(events), 100):
            if stop.is_set():
                return
            route = f"rooms/{rid}/send/m.room.message/direct-{index}-{i}"
            event = request(("guestone", "guesttwo")[i % 2], "PUT", route,
                {"msgtype": "m.text", "body": f"Direct Synapse demo {index}/{i}"})
            events.append(event["event_id"])
            if len(events) % 25 == 0:
                save(key + "-ids", json.dumps(events))
    finally:
        save(key + "-ids", json.dumps(events))
    request("guestone", "POST", "rooms/" + rid + "/receipt/m.read/" + events[-1], {})
    save(key + "-complete", "1")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--spaces", type=int, required=True)
    parser.add_argument("--workers", type=int, default=6)
    args = parser.parse_args()
    if not 1 <= args.spaces <= 200000 or not 1 <= args.workers <= 12:
        parser.error("Expected 1..200000 spaces and 1..12 workers")
    os.umask(0o077)
    accounts = json.loads(Path("fixture.json").read_text())
    progress = sqlite3.connect("direct-fixture.sqlite", check_same_thread=False)
    progress.execute("create table if not exists work(key text primary key,value text)")
    start = time.monotonic()
    before = measure()
    print("before", before, flush=True)
    stop = threading.Event()
    with concurrent.futures.ThreadPoolExecutor(args.workers) as pool:
        try:
            for n in range(args.spaces):
                if all(read(f"group-{i}-complete") for i in range(n*10, n*10+10)):
                    continue
                room("space-" + str(n))
                jobs = [pool.submit(populate, n * 10 + i) for i in range(10)]
                for job in concurrent.futures.as_completed(jobs):
                    job.result()
                print("spaces", n+1, "elapsed", round(time.monotonic()-start, 2), measure(), flush=True)
        finally:
            stop.set()
