# Auth stack rollout (auth plan steps 2e and 3)

Do UAT first, then prod. Nothing user-facing changes: the stack runs beside the current
sign-in. Step 3 puts it in the request path.

## 1. External Secrets on the host network, then IMDSv2

Today any pod can read the node role's AWS credentials through IMDSv1 (SR-10). Requiring
IMDSv2 with a one-hop limit stops that, but only processes on the host network can still
reach the metadata service. So External Secrets, which reads Secrets Manager with the node
role, has to move to the host network **first**:

```bash
export KUBECONFIG=~/.kube/config-aws-<env>
kubectl -n external-secrets patch deployment external-secrets --type merge -p \
  '{"spec":{"template":{"spec":{"hostNetwork":true,"dnsPolicy":"ClusterFirstWithHostNet"}}}}'
kubectl -n external-secrets rollout status deployment external-secrets
kubectl get externalsecrets -A        # all SecretSynced=True before going on
```

Then apply the Terraform (`infrastructure/<env>`, the `metadata_options` blocks). It is an
in-place change, with no instance replacement. Check again:

```bash
kubectl annotate externalsecret -n atoloan-backend-<env> --all force-sync=$(date +%s) --overwrite
kubectl get externalsecrets -A        # still SecretSynced=True
```

The patch isn't in the nodes' boot script. Re-run it after any node rebuild.

## 2. Secrets and DNS

- `terraform apply` in `infrastructure/<env>` also creates `atoloan/<env>/auth`, with every
  secret generated.
- DNS:
  - prod: `auth.atoloans.com` and `dealer-api.atoloans.com` are in Terraform (`dns-records-prod.tf`);
  - UAT: add A records `auth.uat.atoloan.com` and `dealer-api.uat.atoloan.com` → the UAT
    ingress IP wherever `api.uat.atoloan.com` is managed.
- Turnstile: `atoloan/turnstile` must hold `TURNSTILE_SECRET_KEY` and `TURNSTILE_SITE_KEY`,
  and the widget's hostnames in Cloudflare must include `auth.<domain>`.

## 3. Hydra's database (once per environment)

As the RDS master user, with `HYDRA_DB_PASSWORD` from `atoloan/<env>/auth`:

```sql
CREATE ROLE hydra LOGIN PASSWORD '<HYDRA_DB_PASSWORD>';
CREATE DATABASE hydra OWNER hydra;
REVOKE ALL ON DATABASE hydra FROM PUBLIC;
```

## 4. Image and manifests

```bash
# in atoloans-auth
docker build -t gandhiforum3/atoloans-auth:latest . && docker push gandhiforum3/atoloans-auth:latest
# here
python k8s/auth-template/generate.py          # only if the template changed
kubectl apply -f k8s/aws-<env>/auth-aws-<env>.yaml
kubectl -n atoloan-auth-<env> wait --for=condition=complete job/hydra-setup --timeout=5m
```

## 5. Check

```bash
curl -s https://auth.<domain>/.well-known/openid-configuration | jq .issuer   # https://auth.<domain>
curl -s https://auth.<domain>/.well-known/jwks.json | jq '.keys[].alg'       # "ES256" only
curl -s -o /dev/null -w '%{http_code}\n' https://auth.<domain>/admin/clients # 404: admin API not exposed
kubectl -n atoloan-auth-<env> get pods                                        # all Running / Completed
```

**Known before step 3:**
- **Dealer sign-in** answers "unavailable" until dealer-hub is deployed with `TOKEN_FROM_AUTH`
  (= `TOKEN_AUTH_TO_DEALER_HUB` in `atoloan/<env>/auth`).

## 6. Gateway routes (step 3)

The auth stack already puts each proxy's `/oauth2/` routes on its site's API host
(`gateway-oauth2-routes`). That requires no session from anyone. These files do, so each one
is a switch-over: apply it only when the site that calls those routes signs in through the
gateway (step 3c), and the service behind them accepts the access token.

| File | Host and paths | Proxy | Needs first |
|---|---|---|---|
| `gateway-api-aws-<env>.yaml` | `api.<domain>`: `/me…` → atoloan-api | customer | atoloan-api from the `auth` branch with `AUTH_MODE=both` (in `backend-aws-<env>.yaml`) |
| `gateway-bank-finder-aws-<env>.yaml` | `api.<domain>`: `/findback` → bank-finder | customer | bank-finder deployed as `atoloan-bank-finder` in `atoloan-bank-finder-<env>`, `AUTH_MODE=both`; dealer-hub calling it in-cluster |
| `gateway-dealer-api-aws-<env>.yaml` | `dealer-api.<domain>`: everything but `/public/`, `/hello` → dealer-hub | dealer | dealer-hub deployed as `atoloan-dealer-hub` in `atoloan-dealer-hub-<env>`; DNS for `dealer-api.<domain>` |

```bash
kubectl apply -f k8s/aws-<env>/gateway-api-aws-<env>.yaml
# signed out: 401, and a preflight is answered by nginx (204), not the gateway
curl -s -o /dev/null -w '%{http_code}\n' https://api.<domain>/me                                  # 401
curl -s -o /dev/null -w '%{http_code}\n' -X OPTIONS https://api.<domain>/me \
  -H 'Origin: https://<site>' -H 'Access-Control-Request-Method: PATCH'                          # 204
curl -s -o /dev/null -w '%{http_code}\n' https://api.<domain>/oauth2/start                        # 302 to auth.<domain>
curl -s -o /dev/null -w '%{http_code}\n' https://api.<domain>/hello                               # 200: still open
```

How it works:
- ingress-nginx asks the site's proxy (`auth-url`) on each request, and passes on its
  `X-Auth-Request-Access-Token`, replacing any the client sent.
- oauth2-proxy answers 401 to a CORS preflight, which carries no cookie. So these Ingresses
  turn on `enable-cors`: nginx answers `OPTIONS` before asking the proxy, and sets the CORS
  headers itself (the site's origins only, with credentials).
- These Ingresses name no certificate: the host's own Ingress does (`atoloan-api-ingress`,
  or `dealer-api-ingress` for the new host).
- In UAT, `atoloan-api-ingress` has `rewrite-target`, which turns every path on that host into
  a regex. Prefix paths then also match longer names (`/me` matches `/meow`), which routes
  nothing new here.

Rollback: `kubectl delete -f` the file. The routes go back to the open Ingress; services in
`AUTH_MODE=both` still accept the old customer cookie.

## Rollback

`kubectl delete -f k8s/aws-<env>/auth-aws-<env>.yaml` removes the whole stack. Delete the
gateway files first: with the proxies gone, their routes would answer 500.

For IMDSv2, set `http_tokens = "optional"` and apply. The External Secrets patch can stay.
