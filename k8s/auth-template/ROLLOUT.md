# Auth stack rollout (auth plan step 2e)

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
  - prod: `auth.atoloans.com` is in Terraform (`dns-records-prod.tf`);
  - UAT: add an A record `auth.uat.atoloan.com` → the UAT ingress IP wherever
    `api.uat.atoloan.com` is managed.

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
- **Customer sign-in** answers "unavailable" until `TURNSTILE_SECRET_KEY` reaches this
  namespace. Add an ExternalSecret `turnstile-secret` for `atoloan/turnstile`.
- **Dealer sign-in** answers "unavailable" until dealer-hub is deployed with `TOKEN_FROM_AUTH`
  (= `TOKEN_AUTH_TO_DEALER_HUB` in `atoloan/<env>/auth`).

## Rollback

`kubectl delete -f k8s/aws-<env>/auth-aws-<env>.yaml` removes the whole stack, which nothing
depends on yet.

For IMDSv2, set `http_tokens = "optional"` and apply. The External Secrets patch can stay.
