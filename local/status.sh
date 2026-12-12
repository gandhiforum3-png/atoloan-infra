#!/usr/bin/env bash
# Health of everything up.sh starts.
HERE="$(cd "$(dirname "$0")" && pwd)"
D=loc.lvh.me
CA="${LOCAL_STATE:-$(cd "$HERE/../.." && pwd)/.local-stack}/certs/ca.pem"
check() { printf '%-28s %s\n' "$1" "$(curl -s -o /dev/null -m 5 --cacert "$CA" -w '%{http_code}' "$2")"; }
check "dealer-hub   :9100" http://127.0.0.1:9100/hello
check "backend      :9101" http://127.0.0.1:9101/hello
check "rate-sheets  :9102" http://127.0.0.1:9102/health
check "bank-finder  :9103" http://127.0.0.1:9103/health
check "atoloans-auth:9104" http://127.0.0.1:9104/health
check "hydra admin  :4445" http://127.0.0.1:4445/health/ready
check "auth.$D discovery" "https://auth.$D/.well-known/openid-configuration"
check "customer site" "https://$D/"
check "dealer site" "https://dealer.$D/"
check "admin site" "https://admin.$D/"
check "api /me (401 signed out)" "https://api.$D/me"
