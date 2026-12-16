#!/usr/bin/env bash
# Demo dealerships (owner / manager / staff) and a demo staff member, on plus-addresses of
# one inbox: ./seed.sh you@gmail.com. Emails are logged locally, not sent (see README).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ATOLOAN="$(cd "$HERE/../.." && pwd)"
S="${LOCAL_STATE:-$ATOLOAN/.local-stack}"
BASE="${1:-${EMAIL_BASE:-}}"
[ -n "$BASE" ] || { echo "usage: $0 you@gmail.com"; exit 1; }
HUB="$S/src/atoloan-dealer-hub-backend"
# seed_demo.py is on dealer-hub's demo-seed branch until merged: copy it into the local worktree only
if [ ! -f "$HUB/scripts/seed_demo.py" ]; then
  git -C "$ATOLOAN/atoloan-dealer-hub-backend" show demo-seed:scripts/seed_demo.py > "$HUB/scripts/seed_demo.py" 2>/dev/null \
    || git -C "$ATOLOAN/atoloan-dealer-hub-backend" show origin/demo-seed:scripts/seed_demo.py > "$HUB/scripts/seed_demo.py"
fi
( set -a; . "$S/run/conf/dealer-hub.env"; set +a; cd "$HUB" && "$S/venvs/dealer-hub/bin/python" -m scripts.seed_demo --env local --email-base "$BASE" )
local_part="${BASE%%@*}"; local_part="${local_part%%+*}"; domain="${BASE#*@}"
echo
( set -a; . "$S/run/conf/auth.env"; set +a; cd "$S/src/atoloans-auth" &&
  "$S/venvs/auth/bin/python" scripts/create_staff.py --email "${local_part}+staff@${domain}" --name "Demo Staff" )
