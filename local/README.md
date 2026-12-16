# Local end-to-end stack

Every sign-in flow on this Mac, over trusted HTTPS, the same shape as the cluster:

| Site | URL |
|---|---|
| Customer site | https://loc.lvh.me |
| Dealer site | https://dealer.loc.lvh.me |
| Admin site (Atoloan staff) | https://admin.loc.lvh.me |
| Sign-in pages | dealers https://dealer.loc.lvh.me/signin, staff https://admin.loc.lvh.me/signin, customers https://auth.loc.lvh.me |
| Hydra + atoloans-auth | https://auth.loc.lvh.me (dealers and staff only pass through it) |
| APIs behind the gateways | https://api.loc.lvh.me, https://dealer-api.loc.lvh.me, https://admin-api.loc.lvh.me |

`*.lvh.me` is public DNS that points at 127.0.0.1. If your network blocks that (some routers
do), add the hosts above to `/etc/hosts` as `127.0.0.1`.

## What runs where

- **Docker** (`docker-compose.yml`):
  - nginx on port 443, with the ingress rules from `k8s/auth-template/generate.py`;
  - Hydra v26.2.0;
  - the three oauth2-proxy gateways (customer, dealer, staff);
  - Valkey.
- **Natively**, from git worktrees of `origin/auth` in `~/Applications/Atoloan/.local-stack/src`:

  | Service | Port |
  |---|---|
  | dealer-hub | 9100 |
  | atoloan-backend | 9101 |
  | rate-sheets | 9102 |
  | bank-finder | 9103 |
  | atoloans-auth | 9104 |

  Your own checkouts, databases and dev servers (8000/8001/8003) aren't touched.
- **Databases:** `atoloan_local`, `dealerhub_local`, `hydra_local` on your local Postgres.
- **Everything generated** goes in `~/Applications/Atoloan/.local-stack`: secrets, certificates,
  environments, logs, the three site builds. Delete that folder to start from scratch.

## Run it

Once:

```bash
brew install mkcert && mkcert -install   # local HTTPS your browser trusts (passkeys require it)
```

Then, from this folder, with Docker Desktop running:

```bash
./up.sh                         # first run: about 10 minutes (environments, npm, builds); then seconds
./seed.sh you@gmail.com         # demo dealers and a staff member (below)
./status.sh                     # health of everything
./down.sh                       # stop it all
```

`up.sh` builds things only once. After pulling new code into `origin/auth`:
- update a service's worktree: `git -C ~/Applications/Atoloan/.local-stack/src/<repo> checkout --detach origin/auth`;
- for a site, delete its folder in `.local-stack/sites` so it's rebuilt;
- then run `./down.sh && ./up.sh`.

## Emails are logged, not sent

Locally, atoloans-auth writes each message to its log instead of sending it: sign-in codes,
passkey setup codes and password-reset links.

```bash
tail -f ~/Applications/Atoloan/.local-stack/logs/auth.log | grep "DEV email"
```

The addresses still matter: each message is logged with the address it would go to. Use
the plus-addresses `seed.sh` printed.

## Demo users

`./seed.sh you@gmail.com` creates the following and prints each password and the staff invite link:

| Dealership | Role | Email |
|---|---|---|
| Demo Motors A | owner | you+owner-a@gmail.com |
| Demo Motors A | manager | you+manager-a@gmail.com |
| Demo Motors A | staff | you+staff-a@gmail.com |
| Demo Motors B | owner | you+owner-b@gmail.com |
| (Atoloan staff) | staff | you+staff@gmail.com |

Running it again creates nothing new.

## What to check

**Customer** (https://loc.lvh.me):
- **Sign in:** "Continue with email", then the code from the log. You land on your account.
- **Wizard:** `/loans`, answer the questions, sign in at the contact step, and come back to the
  contact form with your email filled in.
- **Sign out:** then open `/account`, which shows the sign-in page.

**Dealer** (https://dealer.loc.lvh.me):
- **Sign in as each demo user,** with their email and password.
  - At the passkey step, try "Later" once.
  - Set one up: the code is in the log; Chrome or Safari creates the passkey.
  - Sign out and back in: the passkey is asked for after the password.
- **Staff user:** only the dashboard, soft pull and applications. Typing `/billing` or `/users`
  sends you to the dashboard.
- **Manager:** also the bank network (rate sheets) and the QR code. No billing, no Users.
- **Owner A, the Users page:**
  - add a user (the one-time password is shown once);
  - change a role;
  - deactivate;
  - reset a passkey;
  - demoting the last owner is refused.
- **Owner B:** sees none of Demo Motors A's users or applications.
- **Forgot password:** on the sign-in page, then the reset link from the log. Set a new password;
  the passkey is still required after.

**Staff** (https://admin.loc.lvh.me):
- **Invite:** open the invite link from `seed.sh` and create a passkey.
- **Sign in:** "Sign in", then the passkey. Your name shows in the header.
- **Pages:** Lenders, Dealers, Applications, Customers and Staff.
  - invite another staff member;
  - deactivating yourself is refused;
  - reset an owner's passkey from Dealers.
- **No crossover:**
  - a dealer's session never shows admin pages;
  - `https://admin-api.loc.lvh.me/admin/me` from the dealer site's browser gives 401.

## Known gaps

- **700Credit soft pulls** work only if your `atoloans-bank-finder/.env` has the 700Credit
  test credentials. `up.sh` copies them into `.local-stack/secrets.env` and never prints them.
- **Rate sheet parsing** needs `ANTHROPIC_API_KEY` in `atoloans-rate-sheets/.env`. Without
  700Credit or Anthropic credentials, those features answer errors; sign-in and roles still work.
- **Document uploads** go to S3, so they fail locally (no AWS credentials).
- **Turnstile is off locally,** as it is for any atoloans-auth run without `APP_ENV`.
- **Hydra runs with `--dev`** (plain HTTP behind nginx). The issuer is still `https://auth.loc.lvh.me`.
