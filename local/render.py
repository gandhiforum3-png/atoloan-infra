"""
Renders the local stack's config into $STATE/run/conf from $STATE/secrets.env:
hydra.yml, the three oauth2-proxy configs, nginx.conf and one env file per service.

    python3 local/render.py        # called by up.sh

The routes mirror k8s/auth-template/generate.py (the cluster's ingresses), with
D = loc.lvh.me standing in for the environment's domain.
"""
import os
import sys
from pathlib import Path

D = os.environ.get("LOCAL_DOMAIN", "loc.lvh.me")
STATE = Path(os.environ.get("LOCAL_STATE", Path.home() / "Applications/Atoloan/.local-stack"))
CONF = STATE / "run" / "conf"
PORTS = {"dealer-hub": 9100, "backend": 9101, "rate-sheets": 9102, "bank-finder": 9103, "auth": 9104}
HOST = "host.docker.internal"  # the native services, seen from the containers


def secrets() -> dict[str, str]:
    out = {}
    for line in (STATE / "secrets.env").read_text().splitlines():
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            out[k] = v
    return out


HYDRA = f"""serve:
  public: {{port: 4444}}
  admin: {{port: 4445}}
  cookies: {{same_site_mode: Lax}}
urls:
  self: {{issuer: "https://auth.{D}"}}
  login: "https://auth.{D}/login"
  consent: "https://auth.{D}/consent"
  logout: "https://auth.{D}/logout"
  error: "https://auth.{D}/error"
  post_logout_redirect: "https://{D}/"
strategies: {{access_token: jwt}}
ttl: {{access_token: 5m, id_token: 5m, auth_code: 5m, refresh_token: 12h, authentication_session: 12h, login_consent_request: 30m}}
oauth2:
  pkce: {{enforced: true}}
  allowed_top_level_claims: [typ, email, name, dealer_id, dealer_role, roles]
  mirror_top_level_claims: false
  expose_internal_errors: false
  grant: {{refresh_token: {{rotation_grace_period: 0s}}}}
log: {{leak_sensitive_values: false}}
"""

PROXIES = {
    # kind: (client, api host, cookie, site hosts, api_routes)
    "customer": ("customer-web", f"api.{D}", "__Host-atoloans", [D], '"^/(me|findback|applications)"'),
    "dealer": ("dealer-web", f"dealer-api.{D}", "__Host-atoloans-dealer", [f"dealer.{D}"], '"^/"'),
    "staff": ("staff-web", f"admin-api.{D}", "__Host-atoloans-staff", [f"admin.{D}"], '"^/"'),
}


def proxy_cfg(kind: str, s: dict) -> str:
    client, api, cookie, sites, routes = PROXIES[kind]
    whitelist = ", ".join(f'"{h}"' for h in sites)
    return f"""provider = "oidc"
client_id = "{client}"
client_secret = "{s[client.upper().replace('-', '_') + '_CLIENT_SECRET']}"
cookie_secret = "{s[kind.upper() + '_PROXY_COOKIE_SECRET']}"
oidc_issuer_url = "https://auth.{D}"
oidc_enabled_signing_algs = ["ES256"]
code_challenge_method = "S256"
scope = "openid offline_access email"
redirect_url = "https://{api}/oauth2/callback"
skip_provider_button = true
email_domains = ["*"]
insecure_oidc_allow_unverified_email = true
http_address = "0.0.0.0:4180"
reverse_proxy = true
upstreams = ["static://202"]
session_store_type = "redis"
redis_connection_url = "redis://valkey:6379"
cookie_name = "{cookie}"
cookie_secure = true
cookie_httponly = true
cookie_samesite = "strict"
cookie_expire = "12h"
cookie_refresh = "4m"
pass_access_token = true
set_xauthrequest = true
set_authorization_header = false
pass_authorization_header = false
api_routes = [{routes}]
whitelist_domains = [{whitelist}]
backend_logout_url = "https://auth.{D}/oauth2/sessions/logout?id_token_hint={{id_token}}"
request_logging = false
"""


def _fwd() -> str:
    return ("    proxy_set_header Host $host;\n    proxy_set_header X-Forwarded-Proto https;\n"
            "    proxy_set_header X-Forwarded-Host $host;\n    proxy_set_header X-Forwarded-For $remote_addr;\n"
            "    proxy_set_header X-Real-IP $remote_addr;\n")


def _lazy(url: str) -> str:
    """proxy_pass through a variable: nginx then resolves the host per request (the
    resolver line) instead of refusing to start. The proxies need nginx up to reach
    auth.<domain> for discovery, so resolving them at start-up deadlocks a cold start."""
    return f'    set $proxy_url "{url}";\n    proxy_pass $proxy_url;'


def _auth_location(kind: str) -> str:
    return f"""  location = /_auth_{kind} {{
    internal;
{_lazy(f"http://oauth2-proxy-{kind}:4180/oauth2/auth")}
    proxy_pass_request_body off;
    proxy_set_header Content-Length "";
    proxy_set_header X-Original-URI $request_uri;
{_fwd()}  }}
"""


def _gated(path: str, kind: str, origin: str, upstream: str, exact: bool = False, body: str = "1m") -> str:
    """auth_request + CORS answered by nginx (preflights never reach the gateway), like the ingress."""
    cors = (f'    add_header Access-Control-Allow-Origin "{origin}" always;\n'
            '    add_header Access-Control-Allow-Credentials "true" always;\n'
            '    add_header Vary Origin always;\n')
    return f"""  location {'= ' if exact else ''}{path} {{
    if ($request_method = OPTIONS) {{
      add_header Access-Control-Allow-Origin "{origin}";
      add_header Access-Control-Allow-Credentials "true";
      add_header Access-Control-Allow-Methods "GET, POST, PUT, PATCH, DELETE, OPTIONS";
      add_header Access-Control-Allow-Headers "Content-Type";
      add_header Access-Control-Max-Age 600;
      return 204;
    }}
    auth_request /_auth_{kind};
    auth_request_set $access_token $upstream_http_x_auth_request_access_token;
    proxy_set_header X-Auth-Request-Access-Token $access_token;
    proxy_hide_header Access-Control-Allow-Origin;
    proxy_hide_header Access-Control-Allow-Credentials;
{cors}{_fwd()}    client_max_body_size {body};
    proxy_read_timeout 300;
    proxy_pass {upstream};
  }}
"""


def _plain(path: str, upstream: str, exact: bool = False, body: str = "1m") -> str:
    return f"""  location {'= ' if exact else ''}{path} {{
{_fwd()}    client_max_body_size {body};
    proxy_read_timeout 300;
{_lazy(upstream) if "oauth2-proxy" in upstream else f"    proxy_pass {upstream};"}
  }}
"""


def _server(host: str, body: str) -> str:
    return f"""server {{
  listen 443 ssl;
  server_name {host};
  ssl_certificate /certs/local.pem;
  ssl_certificate_key /certs/local-key.pem;
{body}}}
"""


def _static(host: str, root: str, extra: str = "") -> str:
    return _server(host, f"""  root /sites/{root};
  location / {{ try_files $uri /index.html; }}
{extra}""")


def _signin(upstream: str) -> str:
    """The site's own sign-in address: /signin goes to atoloans-auth with the site's Host,
    which serves its sign-in pages there (DEALER_SIGNIN_URL / STAFF_SIGNIN_URL)."""
    return _plain("/signin", upstream, exact=True, body="64k") + _plain("/signin/", upstream, body="64k")


def nginx() -> str:
    up = {k: f"http://{HOST}:{p}" for k, p in PORTS.items()}
    site, dealer, admin = f"https://{D}", f"https://dealer.{D}", f"https://admin.{D}"
    servers = [
        _server(f"auth.{D}", _plain("/oauth2/", "http://hydra:4444") + _plain("/.well-known/", "http://hydra:4444")
                + _plain("/userinfo", "http://hydra:4444", exact=True) + _plain("/", up["auth"], body="64k")),
        _server(f"api.{D}", _auth_location("customer") + _plain("/oauth2/", "http://oauth2-proxy-customer:4180")
                + _gated("/me", "customer", site, up["backend"], body="25m")
                + _gated("/findback", "customer", site, up["bank-finder"], exact=True)
                + _plain("/", up["backend"])),
        _server(f"dealer-api.{D}", _auth_location("dealer") + _plain("/oauth2/", "http://oauth2-proxy-dealer:4180")
                + _plain("/public/", up["dealer-hub"]) + _plain("/hello", up["dealer-hub"], exact=True)
                + _gated("/", "dealer", dealer, up["dealer-hub"], body="25m")),
        _server(f"admin-api.{D}", _auth_location("staff") + _plain("/oauth2/", "http://oauth2-proxy-staff:4180")
                + _gated("/admin/", "staff", admin, up["dealer-hub"])),
        _static(D, "customer"),
        _static(f"dealer.{D}", "dealer", _signin(up["auth"])),
        _static(f"admin.{D}", "admin", _signin(up["auth"])),
    ]
    return ("events {}\nhttp {\n  include /etc/nginx/mime.types;\n  resolver 127.0.0.11 valid=10s;\n"
            "  server_names_hash_bucket_size 128;\n  proxy_buffer_size 16k;\n  proxy_buffers 8 16k;\n"
            + "".join("  " + line + "\n" if line else "\n" for s in servers for line in s.splitlines()) + "}\n")


def service_envs(s: dict) -> dict[str, dict[str, str]]:
    common = {"AUTH_ISSUER": f"https://auth.{D}", "PGHOST": "localhost", "PGPORT": "5432",
              "PGUSER": os.environ.get("USER", "postgres"), "PGPASSWORD": "", "DATABASE_URL": "", "APP_ENV": "",
              "ENABLE_DOCS": "false"}
    passthrough = {k: v for k, v in s.items() if k.startswith(("SEVENCREDIT_", "ANTHROPIC_"))}
    return {
        "backend": {**common, "PGDATABASE": "atoloan_local", "CORS_ORIGINS": f"https://{D}",
                    "AUTH_CLIENT_ID": "atoloan-api", "AUTH_CLIENT_SECRET": s["ATOLOAN_API_CLIENT_SECRET"],
                    "RATE_SHEET_SERVICE_URL": f"http://127.0.0.1:{PORTS['rate-sheets']}"},
        "rate-sheets": {**common, "PGDATABASE": "atoloan_local",
                        **{k: v for k, v in passthrough.items() if k.startswith("ANTHROPIC_")}},
        "bank-finder": {**common, "PGDATABASE": "atoloan_local", "CORS_ORIGINS": f"https://{D}",
                        "AUTH_CLIENT_ID": "bank-finder", "AUTH_CLIENT_SECRET": s["BANK_FINDER_CLIENT_SECRET"],
                        "DEALER_HUB_BASE_URL": f"http://127.0.0.1:{PORTS['dealer-hub']}", "SEVENCREDIT_ENV": "test",
                        # Testing re-uses 700Credit's fixed test applicants, so the 3-a-day cap trips at once.
                        # The bank finder honours this only with SEVENCREDIT_ENV=test (never real pulls).
                        "SKIP_PULL_LIMITS": "true",
                        **{k: v for k, v in passthrough.items() if k.startswith("SEVENCREDIT_")}},
        "dealer-hub": {**common, "PGDATABASE": "dealerhub_local",
                       "CORS_ORIGINS": f"https://dealer.{D},https://admin.{D}",
                       "AUTH_CLIENT_ID": "dealer-hub", "AUTH_CLIENT_SECRET": s["DEALER_HUB_CLIENT_SECRET"],
                       "AUTH_SERVICE_URL": f"http://127.0.0.1:{PORTS['auth']}",
                       "ATOLOAN_BACKEND_BASE_URL": f"http://127.0.0.1:{PORTS['backend']}",
                       "BANK_FINDER_BASE_URL": f"http://127.0.0.1:{PORTS['bank-finder']}",
                       "FRONTEND_PUBLIC_BASE_URL": f"https://dealer.{D}"},
        "auth": {**common, "PGDATABASE": "atoloan_local", "HYDRA_ADMIN_URL": "http://127.0.0.1:4445",
                 "PUBLIC_URL": f"https://auth.{D}", "DEALER_HUB_URL": f"http://127.0.0.1:{PORTS['dealer-hub']}",
                 "AUTH_CLIENT_ID": "atoloans-auth", "AUTH_CLIENT_SECRET": s["ATOLOANS_AUTH_CLIENT_SECRET"],
                 "ADMIN_SITE_URL": f"https://admin.{D}",
                 # Dealers and staff sign in on their site's address, never seeing auth.<domain>;
                 # passkeys then belong to the domain all three share
                 "DEALER_SIGNIN_URL": f"https://dealer.{D}/signin", "STAFF_SIGNIN_URL": f"https://admin.{D}/signin",
                 "WEBAUTHN_RP_ID": D,
                 "CUSTOMER_AUTH_SECRET": s["CUSTOMER_AUTH_SECRET"],
                 "TURNSTILE_SITE_KEY": "", "TURNSTILE_SECRET_KEY": "", "SES_FROM_EMAIL": ""},
        # hydra_keys.py + hydra_clients.py (registration, run by up.sh). Hydra v26 requires a
        # post-logout URI to share scheme, host and port with one of the client's redirect URIs,
        # so they're on the API hosts; sign-out itself goes through oauth2-proxy (rd= the site).
        "hydra-setup": {"HYDRA_ADMIN_URL": "http://127.0.0.1:4445",
                        **{k: v for k, v in s.items() if k.endswith("_CLIENT_SECRET")},
                        "CUSTOMER_WEB_REDIRECT_URI": f"https://api.{D}/oauth2/callback",
                        "CUSTOMER_WEB_POST_LOGOUT_URI": f"https://api.{D}/",
                        "DEALER_WEB_REDIRECT_URI": f"https://dealer-api.{D}/oauth2/callback",
                        "DEALER_WEB_POST_LOGOUT_URI": f"https://dealer-api.{D}/",
                        "STAFF_WEB_REDIRECT_URI": f"https://admin-api.{D}/oauth2/callback",
                        "STAFF_WEB_POST_LOGOUT_URI": f"https://admin-api.{D}/"},
    }


def main() -> None:
    s = secrets()
    CONF.mkdir(parents=True, exist_ok=True)
    (CONF / "hydra.yml").write_text(HYDRA)
    for kind in PROXIES:
        path = CONF / f"oauth2-proxy-{kind}.cfg"
        path.write_text(proxy_cfg(kind, s))
        path.chmod(0o644)  # read by the container's own user; the state dir itself is private
    (CONF / "nginx.conf").write_text(nginx())
    for name, env in service_envs(s).items():
        path = CONF / f"{name}.env"
        path.write_text("".join(f"{k}={v}\n" for k, v in env.items()))
        path.chmod(0o600)
    print(f"rendered {CONF}", file=sys.stderr)


if __name__ == "__main__":
    main()
