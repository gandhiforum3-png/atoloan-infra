#!/usr/bin/env bash
# Local end-to-end stack (see README.md). Idempotent: prepares what's missing, then starts.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ATOLOAN="$(cd "$HERE/../.." && pwd)"                       # ~/Applications/Atoloan
export LOCAL_STATE="${LOCAL_STATE:-$ATOLOAN/.local-stack}"
D=loc.lvh.me
S="$LOCAL_STATE"; SRC="$S/src"; VENV="$S/venvs"; LOGS="$S/logs"; RUN="$S/run"
mkdir -p "$SRC" "$VENV" "$LOGS" "$RUN" "$S/certs" "$S/sites"
say() { printf '\n== %s\n' "$*"; }

for tool in docker python3.12 node npm psql createdb git openssl; do
  command -v "$tool" >/dev/null || { echo "missing: $tool"; exit 1; }
done
docker info >/dev/null 2>&1 || { echo "Docker isn't running: open Docker Desktop first"; exit 1; }

say "source (git worktrees of origin/auth; your checkouts are untouched)"
for r in atoloans-auth atoloan-backend atoloans-rate-sheets atoloans-bank-finder atoloan-dealer-hub-backend atoloan-ui atoloan-dealer-ui; do
  if [ ! -d "$SRC/$r" ]; then
    git -C "$ATOLOAN/$r" fetch -q origin
    git -C "$ATOLOAN/$r" worktree add -q --detach "$SRC/$r" origin/auth
  fi
done

say "certificates for $D and *.$D"
if [ ! -f "$S/certs/local.pem" ]; then
  if command -v mkcert >/dev/null && [ -f "$(mkcert -CAROOT)/rootCA.pem" ]; then
    mkcert -cert-file "$S/certs/local.pem" -key-file "$S/certs/local-key.pem" "$D" "*.$D" >/dev/null 2>&1
    cp "$(mkcert -CAROOT)/rootCA.pem" "$S/certs/ca.pem"
  else
    echo "mkcert isn't set up, so your browser won't trust these (and passkeys need trusted HTTPS)."
    echo "Run:  brew install mkcert && mkcert -install   then:  rm -rf '$S/certs' && $0"
    echo "Using a throwaway CA for now (fine for curl / scripts)."
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=atoloan local CA" \
      -keyout "$S/certs/ca-key.pem" -out "$S/certs/ca.pem" 2>/dev/null
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$D" -keyout "$S/certs/local-key.pem" -out "$S/certs/local.csr" 2>/dev/null
    printf "subjectAltName=DNS:%s,DNS:*.%s\nbasicConstraints=CA:FALSE\n" "$D" "$D" > "$S/certs/ext.cnf"
    openssl x509 -req -in "$S/certs/local.csr" -CA "$S/certs/ca.pem" -CAkey "$S/certs/ca-key.pem" -CAcreateserial \
      -days 30 -extfile "$S/certs/ext.cnf" -out "$S/certs/local.pem" 2>/dev/null
  fi
  chmod 644 "$S/certs/local-key.pem"   # read by nginx in its container
fi

say "secrets ($S/secrets.env, generated once)"
if [ ! -f "$S/secrets.env" ]; then
  rnd() { python3.12 -c "import secrets; print(secrets.token_urlsafe($1)[:$2])"; }
  {
    echo "HYDRA_SYSTEM_SECRET=$(rnd 32 40)"
    echo "CUSTOMER_AUTH_SECRET=$(rnd 32 40)"
    for c in CUSTOMER_WEB DEALER_WEB STAFF_WEB ATOLOAN_API DEALER_HUB BANK_FINDER ATOLOANS_AUTH; do echo "${c}_CLIENT_SECRET=$(rnd 32 40)"; done
    for p in CUSTOMER DEALER STAFF; do echo "${p}_PROXY_COOKIE_SECRET=$(rnd 32 32)"; done
    # 700Credit / Anthropic keys from your own .env files, if you have them (never printed)
    python3.12 - "$ATOLOAN" <<'PY'
import sys, pathlib
root = pathlib.Path(sys.argv[1])
seen = {}
for f in ["atoloans-bank-finder/.env", "atoloans-rate-sheets/.env", "atoloan-backend/atoloan-backend/.env"]:
    p = root / f
    if p.exists():
        for line in p.read_text().splitlines():
            k, _, v = line.partition("=")
            k = k.strip()
            if k.startswith(("SEVENCREDIT_ACCOUNT", "SEVENCREDIT_PASSWORD", "SEVENCREDIT_CLIENT", "ANTHROPIC_API_KEY")) and v.strip() and k not in seen:
                seen[k] = v.strip().strip('"').strip("'")
for k, v in seen.items():
    print(f"{k}={v}")
PY
  } > "$S/secrets.env"
  chmod 600 "$S/secrets.env"
fi
set -a; . "$S/secrets.env"; set +a

say "databases (atoloan_local, dealerhub_local, hydra_local; yours are untouched)"
for db in atoloan_local dealerhub_local hydra_local; do
  psql -h localhost -lqt | cut -d'|' -f1 | tr -d ' ' | grep -qx "$db" || createdb -h localhost "$db"
done

say "python environments"
venv() {  # name, requirements file
  local name=$1 req=$2
  if [ ! -x "$VENV/$name/bin/uvicorn" ]; then
    python3.12 -m venv "$VENV/$name"
    sed -e "s#^atoloans-auth-client.*#$SRC/atoloans-auth/client[fastapi]#" -e "s#^\./client\[fastapi\]#$SRC/atoloans-auth/client[fastapi]#" "$req" > "$RUN/req-$name.txt"
    # greenlet: SQLAlchemy async needs it; not every requirements file pins it for this platform
    "$VENV/$name/bin/pip" -q install -r "$RUN/req-$name.txt" "$SRC/atoloans-auth/client[fastapi]" greenlet
  fi
  # trust the local CA (https://auth.$D) alongside the public roots
  local certifi; certifi=$("$VENV/$name/bin/python" -c "import certifi; print(certifi.where())")
  grep -q "atoloan local" "$certifi" 2>/dev/null || { printf '\n# atoloan local\n' >> "$certifi"; cat "$S/certs/ca.pem" >> "$certifi"; }
}
venv auth "$SRC/atoloans-auth/requirements.txt"
venv backend "$SRC/atoloan-backend/atoloan-backend/requirements.txt"
venv rate-sheets "$SRC/atoloans-rate-sheets/requirements.txt"
venv bank-finder "$SRC/atoloans-bank-finder/requirements.txt"
venv dealer-hub "$SRC/atoloan-dealer-hub-backend/requirements.txt"
cat "$("$VENV/auth/bin/python" -c 'import certifi; print(certifi.where())')" > "$S/certs/bundle.pem"

say "config"
python3.12 "$HERE/render.py"

say "migrations (atoloan_local)"
( set -a; . "$RUN/conf/backend.env"; set +a; cd "$SRC/atoloan-backend/atoloan-backend" && "$VENV/backend/bin/python" scripts/run_migrations.py >"$LOGS/migrations.log" 2>&1 ) \
  || { echo "migrations failed: $LOGS/migrations.log"; exit 1; }

say "sites (customer, dealer, admin builds)"
build() {  # repo, out, env...
  local repo=$1 out=$2; shift 2
  [ -d "$SRC/$repo/node_modules" ] || (cd "$SRC/$repo" && npm ci --silent >/dev/null 2>&1)
  if [ ! -f "$S/sites/$out/index.html" ]; then
    (cd "$SRC/$repo" && env "$@" npx vite build --outDir "$S/sites/$out" --emptyOutDir >"$LOGS/build-$out.log" 2>&1) \
      || { echo "build failed: $LOGS/build-$out.log"; exit 1; }
  fi
}
build atoloan-ui customer VITE_API_URL="https://api.$D"
build atoloan-dealer-ui dealer VITE_API_URL="https://dealer-api.$D" VITE_CUSTOMER_SITE_URL="https://$D"
build atoloan-dealer-ui admin VITE_SITE=admin VITE_API_URL="https://admin-api.$D"

say "containers"
docker compose -f "$HERE/docker-compose.yml" up -d --remove-orphans >"$LOGS/compose.log" 2>&1 \
  || { echo "docker compose failed: $LOGS/compose.log"; exit 1; }

say "services"
start() {  # name, dir, port, extra uvicorn args...
  local name=$1 dir=$2 port=$3; shift 3
  if [ -f "$RUN/$name.pid" ] && kill -0 "$(cat "$RUN/$name.pid")" 2>/dev/null; then return; fi
  # cd on its own line: with "cd && nohup ... &" the & forks the whole list, so $! would be
  # a bash subshell and down.sh would leave uvicorn running.
  ( set -a; . "$RUN/conf/$name.env"; set +a; cd "$dir" || exit 1
    nohup "$VENV/$name/bin/uvicorn" app.main:app --host 127.0.0.1 --port "$port" "$@" >"$LOGS/$name.log" 2>&1 &
    echo $! > "$RUN/$name.pid" )
}
start dealer-hub "$SRC/atoloan-dealer-hub-backend" 9100 --proxy-headers --forwarded-allow-ips '*'
start backend "$SRC/atoloan-backend/atoloan-backend" 9101
start rate-sheets "$SRC/atoloans-rate-sheets" 9102
start bank-finder "$SRC/atoloans-bank-finder" 9103
start auth "$SRC/atoloans-auth" 9104 --proxy-headers --forwarded-allow-ips '*'

say "Hydra keys and clients"
for i in $(seq 1 30); do curl -sf http://127.0.0.1:4445/health/ready >/dev/null && break; sleep 2; done
( set -a; . "$RUN/conf/hydra-setup.env"; set +a; cd "$SRC/atoloans-auth" &&
  "$VENV/auth/bin/python" scripts/hydra_keys.py && "$VENV/auth/bin/python" scripts/hydra_clients.py ) >"$LOGS/hydra-setup.log" 2>&1 \
  || { echo "Hydra setup failed: $LOGS/hydra-setup.log"; exit 1; }
docker compose -f "$HERE/docker-compose.yml" restart oauth2-proxy-customer oauth2-proxy-dealer oauth2-proxy-staff >/dev/null 2>&1

"$HERE/status.sh"
cat <<EOM

Customer site  https://$D
Dealer site    https://dealer.$D
Admin site     https://admin.$D
Codes, passkey setup codes and reset links are logged, not emailed:
  tail -f "$LOGS/auth.log" | grep "DEV email"
Demo users: $HERE/seed.sh you@gmail.com      Stop: $HERE/down.sh
EOM
