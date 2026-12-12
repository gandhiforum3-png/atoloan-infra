# Switch-over to the gateway (auth plan step 3d)

Puts the auth stack in the request path and the split-out services in the cluster:
- customers sign in at `auth.<domain>` through the gateway on `api.<domain>`;
- dealers sign in the same way on `dealer-api.<domain>`, from the dealer site at `dealer.<domain>`;
- atoloan-api runs the `auth` branch: `/findback` moves to bank-finder, and rate sheets go
  through rate-sheets.

Do UAT first, then prod (§8). Every image comes from the `auth` branch of its repo.

**One step, not several.** The new atoloan-api no longer serves `/findback`, and on
`api.<domain>` bank-finder is reachable only through the gateway. So the new backend, the
gateway routes and the customer site's gateway build go live together (§5). Rollback is §7.

Run every command with `export KUBECONFIG=~/.kube/config-aws-<env>`. Below, `<env>` is
`uat` or `prod`, and `<domain>` is `uat.atoloan.com` or `atoloans.com`.

## 0. Before you start

- These are merged into `auth`:
  - atoloan-infra: 3b and 3d;
  - atoloan-ui and atoloan-dealer-ui: 3c;
  - atoloans-auth and dealer-hub: 3d (session revocation).
- Record the current revisions, for rollback:

  ```bash
  kubectl -n atoloan-backend-<env> rollout history deploy/atoloan-api    # note the last REVISION
  kubectl -n atoloan-frontend-<env> rollout history deploy/atoloan-ui
  ```

- Docker builds of the Python services need read access to atoloan-auth, for
  atoloans-auth-client: `export AUTH_CLIENT_READ_TOKEN=<the fine-grained read token>`.

## 1. Auth stack

Follow `auth-template/ROLLOUT.md` §1–5:
- External Secrets on the host network, then IMDSv2;
- secrets and DNS;
- Hydra's database;
- the atoloans-auth image and `auth-aws-<env>.yaml`;
- the checks.

The stack serves nobody until §5.

Also:
- DNS for UAT, by hand: `dealer-api.uat.atoloan.com` and `dealer.uat.atoloan.com` → the UAT
  ingress IP. Prod's records are in Terraform.
- Cloudflare Turnstile: the widget's hostnames include `auth.<domain>`.

## 2. Terraform and dealer-hub's database

```bash
cd infrastructure/<env> && terraform plan && terraform apply
```

This creates `atoloan/<env>/service-tokens` and `atoloan/<env>/dealer-hub`. Then, as the RDS
master user, run the SQL at the top of `services-<env>.tf`. It creates the `dealerhub` role
and database.

## 3. Images (tag `:<env>`)

Each command runs from that repo's root, on the `auth` branch.

```bash
B="docker build --secret id=github_token,env=AUTH_CLIENT_READ_TOKEN"
(cd atoloan-backend && $B -t gandhiforum3/atoloan-api:<env> .)        # atoloan-backend repo
$B -t gandhiforum3/atoloan-rate-sheets:<env> .                         # atoloans-rate-sheets
$B -t gandhiforum3/atoloan-bank-finder:<env> .                         # atoloans-bank-finder
$B -t gandhiforum3/atoloan-dealer-hub:<env> .                          # atoloan-dealer-hub-backend
docker build --build-arg VITE_API_URL=https://api.<domain> -t gandhiforum3/atoloan-ui:<env> .  # atoloan-ui
docker build --build-arg VITE_API_URL=https://dealer-api.<domain> \
  -t gandhiforum3/atoloan-dealer-ui:<env> .                                                  # atoloan-dealer-ui
```

Push each with `docker push`. The dealer site's `VITE_CUSTOMER_SITE_URL` comes from its
`.env.production`; for UAT, add `--build-arg VITE_CUSTOMER_SITE_URL=https://uat.atoloan.com`.

## 4. The new services (nothing public changes yet)

```bash
kubectl apply -f k8s/aws-<env>/services-aws-<env>.yaml
kubectl get externalsecrets -A                  # all SecretSynced=True
kubectl -n atoloan-rate-sheets-<env> rollout status deploy/atoloan-rate-sheets
kubectl -n atoloan-bank-finder-<env> rollout status deploy/atoloan-bank-finder
kubectl -n atoloan-dealer-hub-<env> rollout status deploy/atoloan-dealer-hub
```

This also:
- starts the dealer site, which works once §5 applies the dealer gateway;
- adds the ExternalSecret `atoloan-api-auth`, which the new backend needs.

## 5. Switch over

```bash
kubectl apply -f k8s/aws-<env>/backend-aws-<env>.yaml        # auth-branch atoloan-api, gateway token only
kubectl -n atoloan-backend-<env> rollout status deploy/atoloan-api
kubectl apply -f k8s/aws-<env>/gateway-api-aws-<env>.yaml
kubectl apply -f k8s/aws-<env>/gateway-bank-finder-aws-<env>.yaml
kubectl apply -f k8s/aws-<env>/gateway-dealer-api-aws-<env>.yaml
kubectl apply -f k8s/aws-<env>/frontend-aws-<env>.yaml       # customer site, gateway build
```

Then run the curl checks in `auth-template/ROLLOUT.md` §6.

## 6. Check

Customer, at `https://<site>`, in a private window:
- Sign in, get a code by email, land on the account page.
- `/loans`:
  - answer the questions, confirm your email at the contact step, come back to the
    contact form with your email filled in;
  - run the soft check, see the match, upload both documents.
- Sign out, then open `/account`: you get the sign-in page.

Dealer, at `https://dealer.<domain>`:
- Sign in.
- Dashboard and applications load.
- Soft pull: dealer-hub → bank-finder → dealer-hub.
- Credit report link.
- Rate sheet upload and confirm: dealer-hub → atoloan-api → rate-sheets.
- Change your password: other browsers signed in as you are signed out within ~5 minutes.

Logs and network:

```bash
# no service still sends or accepts the old shared token
kubectl logs -A -l 'app in (atoloan-api,atoloan-bank-finder,atoloan-dealer-hub,atoloan-rate-sheets)' --since=1h | grep -i 'shared service token'
# the services aren't reachable from anywhere else: this times out
kubectl run np-check --rm -it --restart=Never --image=curlimages/curl -- \
  curl -m 5 http://atoloan-dealer-hub.atoloan-dealer-hub-<env>.svc.cluster.local/hello
```

If a service answers 502 or 504 through the ingress, but works from inside its own namespace:
the NetworkPolicies assume ingress-nginx runs in namespace `ingress-nginx`, without
`hostNetwork`. Check with `kubectl -n ingress-nginx get pods -o wide`.

## 7. Rollback

Customer side:
- Delete `gateway-api-*` and `gateway-bank-finder-*`.
- Go back to the revisions you recorded in §0 (image and env together):

  ```bash
  kubectl -n atoloan-backend-<env> rollout undo deploy/atoloan-api --to-revision=<n>
  kubectl -n atoloan-frontend-<env> rollout undo deploy/atoloan-ui --to-revision=<n>
  ```

- Re-applying `backend-aws-<env>.yaml` or `frontend-aws-<env>.yaml` would bring the new
  images back. Revert those files in git first.

- The old backend serves `/findback` and the old sign-in again.
- The backend's added ConfigMap keys and secrets are harmless to the old image.
- Its migrations only ever add columns and tables.
- The old revision reads `atoloan-sevencredit-secret` and the OpenAI/Anthropic secrets in
  `atoloan-backend-<env>`. The manifests no longer create them, but applying doesn't delete
  them either: keep them until §9.

Dealer side:
- Delete `gateway-dealer-api-*` and `services-*`. Nothing else depends on them.

## 8. Prod

The same steps, with `prod`.

Settle these first:
- `SEVENCREDIT_ENV` is `test` in the bank-finder ConfigMap, as prod's atoloan-api had it.
  Switching to live 700Credit pulls is a separate decision.
- Prod's DNS (`auth`, `dealer-api`, `dealer`) is applied by the Terraform in §2.

## 9. Once rollback is ruled out

The repos have no cookie sign-in any more (auth plan step 3d part 4): the images from §3
take the gateway's token only, and the ConfigMaps' `AUTH_MODE: "token"` matters only to
older images.

When you no longer need §7's way back to the pre-switch images, delete the secrets only
those images read:

```bash
kubectl -n atoloan-backend-<env> get externalsecret     # uat: openai, anthropic, sevencredit; prod: openai, sevencredit
kubectl -n atoloan-backend-<env> delete externalsecret atoloan-openai-secret atoloan-sevencredit-secret
kubectl -n atoloan-backend-uat delete externalsecret atoloan-anthropic-secret   # uat only
```

## 10. Service tokens (auth plan step 4)

Services stop sharing fixed tokens. Each is a Hydra client and calls the others with 5-minute
tokens from `https://auth.<domain>/oauth2/token`, scoped to exactly what the call needs. When
dealer-hub calls for a dealer, it also forwards that dealer's own token
(`X-Dealer-Access-Token`), and the target takes `dealer_id` only from it.

Old and new images can't talk to each other: an old dealer-hub sends `X-Service-Token`, and a new
bank-finder only accepts Hydra tokens. So these five go out together:
- atoloans-auth;
- atoloan-api;
- rate-sheets;
- bank-finder;
- dealer-hub.

Expect a minute of failed service calls while the pods roll.

1. `terraform apply` in `infrastructure/<env>` adds the four client secrets to
   `atoloan/<env>/auth`. Then resync:
   `kubectl -n atoloan-auth-<env> annotate externalsecret auth-secrets force-sync=$(date +%s) --overwrite`
2. Build and push all five images from `auth` (§3 commands; atoloans-auth as in
   `auth-template/ROLLOUT.md` §4). They pin `atoloans-auth-client` tag `client-v0.3.0`.
3. Register the service clients. A Job can't be updated in place, so delete it first:

   ```bash
   kubectl -n atoloan-auth-<env> delete job hydra-setup --ignore-not-found
   kubectl apply -f k8s/aws-<env>/auth-aws-<env>.yaml
   kubectl -n atoloan-auth-<env> wait --for=condition=complete job/hydra-setup --timeout=5m
   ```

4. Roll out the services:

   ```bash
   kubectl apply -f k8s/aws-<env>/services-aws-<env>.yaml -f k8s/aws-<env>/backend-aws-<env>.yaml
   for d in atoloan-rate-sheets-<env>/atoloan-rate-sheets atoloan-bank-finder-<env>/atoloan-bank-finder \
            atoloan-dealer-hub-<env>/atoloan-dealer-hub atoloan-backend-<env>/atoloan-api atoloan-auth-<env>/atoloans-auth; do
     kubectl -n ${d%/*} rollout restart deploy/${d#*/}; kubectl -n ${d%/*} rollout status deploy/${d#*/}
   done
   ```

5. Check:
   - a dealer soft pull (dealer-hub → bank-finder → dealer-hub);
   - a rate sheet upload (dealer-hub → atoloan-api → rate-sheets);
   - the dealers' admin pages (dealer-hub → atoloan-api);
   - dealer sign-in (atoloans-auth → dealer-hub);
   - a password change (dealer-hub → atoloans-auth).

   Each target logs `service call from <client>`.
   `kubectl logs -A --since=10m | grep -i 'token for .* refused'` shows any scope Hydra refused.
6. The secrets renamed in `services-aws-<env>.yaml` leave their old ExternalSecrets behind. Delete
   them:

   ```bash
   kubectl -n atoloan-dealer-hub-<env> delete externalsecret dealer-hub-tokens
   kubectl -n atoloan-bank-finder-<env> delete externalsecret bank-finder-secrets
   ```

7. Once nothing older runs, delete the step 1 tokens in Terraform:
   - the `service_tokens_<env>` resources in `services-<env>.tf`;
   - `TOKEN_AUTH_TO_DEALER_HUB` and `TOKEN_DEALER_HUB_TO_AUTH` in `auth-<env>.tf`.

   Then `terraform apply`.

Rollback: deploy all five previous images together. They still find their old tokens until
step 7.

## 11. Staff sign-in and the admin site (auth plan step 5c)

Atoloan staff stop signing in as "dealers with `is_admin`":
- they get their own accounts and sign in with a passkey only;
- they use the admin site at `https://admin.<domain>`;
- its API is `https://admin-api.<domain>`: dealer-hub's `/admin/*`, behind a staff gateway.

Dealer tokens no longer carry the admin role.

1. **DNS and secrets:**
   - UAT, by hand: A records `admin.uat.atoloan.com` and `admin-api.uat.atoloan.com` → the
     ingress IP. Prod's records are in Terraform.
   - Run `terraform apply`. It adds `STAFF_WEB_CLIENT_SECRET` and `STAFF_PROXY_COOKIE_SECRET` to
     `atoloan/<env>/auth`. Then force a resync of `auth-secrets`, as in §10 step 1.
2. **Images** (from `auth`; the Python ones pin `client-v0.4.0`):
   - atoloan-api: its migrations add `auth_staff` and `auth_staff_invites`;
   - atoloans-auth and dealer-hub;
   - the dealer site, with no `VITE_SITE`;
   - the admin site:

     ```bash
     docker build --build-arg VITE_SITE=admin --build-arg VITE_API_URL=https://admin-api.<domain> \
       -t gandhiforum3/atoloan-admin-ui:<env> .                                  # atoloan-dealer-ui repo
     ```
3. **Roll out:**
   - `backend-aws-<env>.yaml`: wait for its `db-migrate` init container to finish.
   - `auth-aws-<env>.yaml`: delete and re-run the `hydra-setup` Job as in §10 step 3. This
     registers `staff-web` and dealer-hub's new `staff:*` scopes, and starts `oauth2-proxy-staff`.
   - `services-aws-<env>.yaml` and `gateway-admin-api-aws-<env>.yaml`.
   - Restart atoloans-auth and dealer-hub.
4. **The first staff accounts.** The people with `is_admin` today get invites:

   ```bash
   kubectl -n atoloan-dealer-hub-<env> exec deploy/atoloan-dealer-hub -- python scripts/legacy_admins.py > admins.csv
   # check the list, then:
   kubectl -n atoloan-auth-<env> exec -i deploy/atoloans-auth -- python scripts/create_staff.py --csv /dev/stdin < admins.csv
   ```

   Each person gets an email with a link that works once, for 72 hours, to create their passkey.
   The script prints the links too, so you can hand one over another way if an email doesn't
   arrive. After that they sign in at `https://admin.<domain>` and invite anyone else from its
   Staff page.
5. **Check:**
   - a staff member signs in with their passkey and sees Lenders, Dealers, Applications, Customers
     and Staff;
   - a dealer's sign-in no longer shows any admin page;
   - `curl -s -o /dev/null -w '%{http_code}\n' https://dealer-api.<domain>/admin/dealers` from a
     signed-in dealer browser session gives 401.
6. **Afterwards:**
   - when every staff member has a passkey, drop `dealer_users.is_admin` (a later dealer-hub
     migration);
   - deactivate any dealership that only existed for an admin login.
