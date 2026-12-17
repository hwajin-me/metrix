#!/usr/bin/env bash
# Overlay/deploy-gateway.sh: deploy the push gateway and the OAuth client's
# pages to Cloudflare, as one Worker on PLIC_HOST.
#
# Needs DEVELOPMENT_TEAM (Secrets.xcconfig or the environment) and, to sign in
# to Cloudflare, `npx wrangler login` or CLOUDFLARE_API_TOKEN and
# CLOUDFLARE_ACCOUNT_ID.
#
# The APNs key goes up too when the environment holds one:
#   APNS_KEY_ID, APNS_PRIVATE_KEY   a key for both of Apple's environments, or
#   APNS_SANDBOX_KEY_ID, APNS_SANDBOX_PRIVATE_KEY,
#   APNS_PRODUCTION_KEY_ID, APNS_PRODUCTION_PRIVATE_KEY   one for each
# Keys already on the Worker stay when the environment holds none.
#
# Nothing of upstream's runs here, since this has the keys: Wrangler is given
# a configuration of ours, outside upstream's folder, and only bundles
# upstream's source. Overlay/build.sh gateway runs the tests.
#
#   --dry-run   check everything and bundle the Worker, but send nothing
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

./overlay.py apply
team="$(./overlay.py value DEVELOPMENT_TEAM)"
if [[ ! "$team" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "DEVELOPMENT_TEAM is not an Apple team ID; Apple would refuse every notification" >&2
  exit 1
fi

# Before anything is sent. Through a pipe later, so no key is ever an argument
# or a file.
# shellcheck disable=SC2016
secrets="$(node -e '
  const out = {};
  for (const e of ["SANDBOX", "PRODUCTION"]) {
    const id = process.env[`APNS_${e}_KEY_ID`] || process.env.APNS_KEY_ID;
    const key = process.env[`APNS_${e}_PRIVATE_KEY`] || process.env.APNS_PRIVATE_KEY;
    if (!id !== !key) { console.error(`the ${e} key needs both its ID and its contents`); process.exit(1); }
    if (id) {
      if (!/^[A-Z0-9]{10}$/.test(id)) { console.error(`the ${e} key ID is not one of Apple\x27s`); process.exit(1); }
      let parsed;
      try { parsed = require("crypto").createPrivateKey(key); } catch { /* below */ }
      if (parsed?.asymmetricKeyDetails?.namedCurve !== "prime256v1") {
        console.error(`the ${e} key is not the contents of an APNs .p8 file`); process.exit(1);
      }
      out[`APNS_${e}_KEY_ID`] = id;
      // As PKCS#8, the one form the gateway reads.
      out[`APNS_${e}_PRIVATE_KEY`] = parsed.export({ type: "pkcs8", format: "pem" }); }
  }
  if (Object.keys(out).length) process.stdout.write(JSON.stringify(out));
')"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
python3 - "$PWD/.tree/push-gateway" "$work/wrangler.json" \
  "$team" "$(./overlay.py value BUNDLE_ID)" "$(./overlay.py value PLIC_HOST)" <<'PY'
import json, sys
try:
    import tomllib
except ImportError:
    sys.exit("deploy-gateway.sh needs Python 3.11 or later")
gateway, config, team, bundle, host = sys.argv[1:]
with open(f"{gateway}/wrangler.toml", "rb") as file:
    upstream = tomllib.load(file)
# Ours names the settings upstream's Worker reads. If upstream's has others,
# someone has to look before it goes live.
date = upstream.pop("compatibility_date")
for key in ("name", "workers_dev", "preview_urls"):
    upstream.pop(key, None)
expected = {"main": "src/index.js", "vars": {"APNS_TEAM_ID": team, "APNS_TOPIC": bundle},
            "observability": {"enabled": True}}
if upstream != expected or not isinstance(date, str):
    sys.exit(f"upstream's push-gateway/wrangler.toml has changed; bring deploy-gateway.sh up to date: {upstream}")
json.dump({
    "name": "myong-plic", "main": f"{gateway}/src/index.js", "compatibility_date": date,
    "workers_dev": False, "preview_urls": False,
    "routes": [{"pattern": host, "custom_domain": True}],
    "assets": {"directory": f"{gateway}/site"},
    "vars": {"APNS_TEAM_ID": team, "APNS_TOPIC": bundle},
    "observability": {"enabled": True},
}, open(config, "w"), indent=2)
PY
cd "$work"
export WRANGLER_SEND_METRICS=false WRANGLER_HIDE_BANNER=true
wrangler=(npx --yes wrangler@4)

if [[ "${1:-}" == "--dry-run" ]]; then
  "${wrangler[@]}" deploy --config wrangler.json --dry-run
  exit
fi
"${wrangler[@]}" deploy --config wrangler.json
if [[ -n "$secrets" ]]; then
  printf '%s' "$secrets" | "${wrangler[@]}" secret bulk --config wrangler.json
else
  echo "no APNs key in the environment; the Worker keeps the ones it has"
fi
