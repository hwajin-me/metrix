"""Check the direct-fixture event IDs in two isolated iOS app archives.
Run in the same directory as synapse_load.py's state, e.g.
python synapse_verify.py --spaces 2 --bundle local.metrixtest SIMULATOR_A SIMULATOR_B
"""
import argparse
import json
from pathlib import Path
import sqlite3
import subprocess
import requests


def verify(simulator, bundle, database, inventory, bit, churn):
    data = subprocess.check_output(["xcrun", "simctl", "get_app_container", simulator, bundle, "data"],
                                   text=True).strip()
    root = Path(data) / "Library/Application Support"
    history = list((root / "History").glob("*.json"))
    if len(history) != 1:
        raise RuntimeError("Use a dedicated single-account simulator")
    state = json.loads(history[0].read_bytes())
    uncovered = inventory.difference(state.get("coveredInventory") or [])
    for path in (root / "ContentArchive-v1").glob("*/*.json"):
        shard = json.loads(path.read_bytes())
        database.executemany(
            "insert into events(id,room,found) values (?,?,?) "
            "on conflict(id,room) do update set found=found | excluded.found",
            ((key, row["room"], bit) for key, row in shard.items()))
    missing = database.execute(
        "select count(*) from events where seeded=1 and (found & ?)=0", (bit,)).fetchone()[0]
    print("missing messages", missing, "uncovered rooms", len(uncovered),
          "complete", state.get("fullFetchComplete"))
    ok = not missing and not uncovered and state.get("fullFetchComplete") is True
    if churn:
        fixture = json.loads(Path("churn.json").read_bytes())
        files = list((root / "ContentArchive-v1").glob("*/*.spaces"))
        if len(files) != 1:
            return False
        spaces = {item["id"]: item["rooms"] for item in json.loads(files[0].read_bytes())["spaces"]}
        old, new, room = (fixture[k] for k in ("old", "new", "room"))
        expected = {new} if churn == "change" else {old, room}
        membership = inventory.intersection({old, new, room}) == expected
        hierarchy = (spaces.keys() & {old, new}) == expected.intersection({old, new})
        linked = any(room in children for children in spaces.values())
        hierarchy &= linked == (churn == "restore")
        retained = database.execute("select found from events where id=? and room=?",
                                    (fixture["message"], room)).fetchone()
        retained = bool(retained and retained[0] & bit)
        active = set(state.get("coveredInventory") or []) - set(state.get("coveredLeft") or [])
        print("retained", retained, "current membership", membership and active == inventory,
              "space hierarchy", hierarchy)
        ok = ok and retained and membership and active == inventory and hierarchy
    return ok


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--spaces", type=int, required=True)
    parser.add_argument("--bundle", required=True)
    parser.add_argument("--churn", choices=["change", "restore"])
    parser.add_argument("devices", nargs=2)
    args = parser.parse_args()
    if args.spaces < 1:
        parser.error("Expected a positive space count")
    if len(set(args.devices)) != 2:
        parser.error("Use two different simulator IDs")
    token = json.loads(Path("fixture.json").read_bytes())["dual"]
    with requests.Session() as session:
        session.trust_env = False
        response = session.get("http://127.0.0.1:18048/_matrix/client/v3/joined_rooms",
                               headers={"Authorization": "Bearer " + token}, timeout=30, allow_redirects=False)
        response.raise_for_status()
        inventory = set(response.json()["joined_rooms"])
    with sqlite3.connect("file:direct-fixture.sqlite?mode=ro", uri=True) as work, sqlite3.connect("") as db:
        db.execute("create table events(id text, room text, found integer default 0, seeded integer default 0, primary key(id,room)) without rowid")
        pending = 0
        def value(key):
            row = work.execute("select value from work where key=?", (key,)).fetchone()
            return row[0] if row else None

        for index in range(args.spaces):
            if value(f"space-{index}") not in inventory:
                pending += 1
        for index in range(args.spaces * 10):
            key = f"group-{index}"
            room = value(key)
            row = work.execute("select value from work where key=?", (key+"-ids",)).fetchone()
            events = json.loads(row[0]) if row else []
            if len(events) != 100 or room not in inventory or not value(key+"-complete"):
                pending += 1
            db.executemany("insert into events(id,room,seeded) values (?,?,1)", ((event, room) for event in events))
        count = db.execute("select count(*) from events where seeded=1").fetchone()[0]
        print("server inventory", len(inventory), "expected messages", count, "partial rooms", pending)
        ok = [verify(device, args.bundle, db, inventory, bit, args.churn)
              for bit, device in enumerate(args.devices, start=1)]
        different = db.execute("select count(*) from events where found in (1,2)").fetchone()[0]
        print("archive event IDs present on only one device", different)
        return 0 if count and not pending and not different and all(ok) else 1


if __name__ == "__main__":
    raise SystemExit(main())
