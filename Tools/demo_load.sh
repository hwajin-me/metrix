#!/bin/bash
# Run from the repository root on macOS. Only generated fixtures on loopback.
set -eu
D=$(mktemp -d "${TMPDIR:-/tmp}/metrix-demo-load.XXXXXX")
echo "Results $D"
go build -o "$D/server" Tools/demo_load.go
# Compile the production archive with its three small media helpers, without
# linking an SDK client or touching a real account.
swiftc -j 2 -swift-version 6 -emit-module -emit-module-path "$D/RelayInterface.swiftmodule" -module-name RelayInterface -emit-library -static -o "$D/libRelayInterface.a" $(find Packages/RelayInterface/Sources -name '*.swift')
{
    echo 'import CryptoKit
import Foundation
enum MediaService {'
    sed -n '/nonisolated static func mediaKey(/,/^    }/p' RelayKit/Services/MediaService.swift
    echo '}
enum MatrixService {'
    sed -n '/nonisolated static func attachmentSizeMatches(/,/^    }/p' RelayKit/Services/MediaService.swift
    echo '}'
    sed -n '/nonisolated enum MediaDownloadLimits {/,/^}/p' RelayKit/Client/ClientProxy.swift
} > "$D/Helpers.swift"
swiftc -O -whole-module-optimization -swift-version 6 -parse-as-library -I "$D" -L "$D" -lRelayInterface \
    Metrix/Demo/{DemoScale,DemoScaleView}.swift RelayKit/Services/{ContentArchive,ArchivePolicy}.swift \
    "$D/Helpers.swift" Tools/DemoLoadApp.swift -o "$D/DemoLoad"
"$D/server" > "$D/port" &
server=$!
trap 'kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true' EXIT
for i in {1..100}; do [ ! -s "$D/port" ] || break; sleep .05; done
port=$(cat "$D/port")
test -n "$port"
python3 - "$D" "$port" <<'PY'
import os, pathlib, signal, subprocess, sys, time
root, port = pathlib.Path(sys.argv[1]), sys.argv[2]
children = {}
def start(device):
    with (root / (device + ".log")).open("ab") as log:
        children[device] = subprocess.Popen(["/usr/bin/time", "-l", str(root / "DemoLoad"),
            port, device, str(root / (device + ".json"))], stdout=log, stderr=log, start_new_session=True)
def stop(*args):
    raise SystemExit(1)
signal.signal(signal.SIGTERM,stop)
signal.signal(signal.SIGHUP,stop)
started = time.monotonic()
try:
    start("A")
    start("B")
    resumed = set()
    while children:
        if time.monotonic() - started > 240: raise TimeoutError()
        for device, child in list(children.items()):
            code = child.poll()
            if code is None: continue
            del children[device]
            if code == 75 and device == "A" and device not in resumed:
                resumed.add(device)
                print("Resuming A after 50,000,000 records",flush=True)
                start("A")
            elif code == 76 and device == "B" and device not in resumed:
                resumed.add(device)
                print("Resuming B during a partially written Sync page",flush=True)
                start("B")
            elif code: raise RuntimeError((device, code))
        time.sleep(.1)
    if resumed != {"A", "B"}: raise RuntimeError("Missing restart")
finally:
    for child in children.values():
        if child.poll() is None:
            try: os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError: pass
        child.wait()
    digests = []
    for device in "AB":
        for line in (root / (device + ".log")).read_text().splitlines():
            if line.startswith("verified "): digests.append(line.split()[-1])
            if any(x in line for x in ["verified","FAILED","maximum resident","real "]): print(line)
if len(digests)!=2 or len(set(digests))!=1: raise RuntimeError("Replica mismatch")
print("Replica digests match, elapsed %.2fs" % (time.monotonic()-started))
PY
