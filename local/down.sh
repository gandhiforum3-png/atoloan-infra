#!/usr/bin/env bash
# Stops what up.sh started: the five services (by their pid files only) and the containers.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
export LOCAL_STATE="${LOCAL_STATE:-$(cd "$HERE/../.." && pwd)/.local-stack}"
for f in "$LOCAL_STATE"/run/*.pid; do
  [ -f "$f" ] || continue
  pid=$(cat "$f"); kill "$pid" 2>/dev/null && echo "stopped $(basename "$f" .pid)"; rm -f "$f"
done
HYDRA_SYSTEM_SECRET=x docker compose -f "$HERE/docker-compose.yml" down >/dev/null 2>&1 && echo "containers down"
