# ── atoloans-auth (prod): Ory Hydra + atoloans-auth + oauth2-proxy (auth plan step 2e) ──
# Every secret the auth stack needs, generated here and stored in one Secrets
# Manager secret that k8s/aws-prod/auth-aws-prod.yaml syncs into the cluster.
#
# One-time database setup on the existing RDS (Terraform has no Postgres provider
# here), run once with the master credentials before the first deploy:
#   CREATE ROLE hydra LOGIN PASSWORD '<HYDRA_DB_PASSWORD from atoloan/prod/auth>';
#   CREATE DATABASE hydra OWNER hydra;
#   REVOKE ALL ON DATABASE hydra FROM PUBLIC;

resource "random_password" "auth_prod" {
  for_each = toset([
    "hydra_db_password",
    "hydra_system_secret",
    "customer_web_client_secret",
    "dealer_web_client_secret",
    "customer_auth_secret",
    "auth_to_dealer_hub",
    "dealer_hub_to_auth",
    # each service's own Hydra client (client credentials, auth plan step 4)
    "atoloan_api_client",
    "dealer_hub_client",
    "bank_finder_client",
    "atoloans_auth_client",
    "staff_web_client_secret",
  ])
  length  = 48
  special = false # they go into URLs (the DSN) and headers
}

# oauth2-proxy cookie secrets must be exactly 32 bytes (AES-256): 32 random characters
resource "random_password" "auth_prod_cookie" {
  for_each = toset(["customer", "dealer", "staff"])
  length   = 32
  special  = false
}

resource "aws_secretsmanager_secret" "auth_prod" {
  name        = "atoloan/prod/auth"
  description = "atoloans-auth, Hydra and oauth2-proxy secrets for prod (managed by Terraform)"
  tags = {
    Environment = "prod"
    Project     = "atoloan"
    Service     = "auth"
  }
}

resource "aws_secretsmanager_secret_version" "auth_prod" {
  secret_id = aws_secretsmanager_secret.auth_prod.id
  secret_string = jsonencode({
    HYDRA_DB_PASSWORD            = random_password.auth_prod["hydra_db_password"].result
    HYDRA_DSN                    = "postgres://hydra:${random_password.auth_prod["hydra_db_password"].result}@postgres.atoloans.com:5432/hydra?sslmode=require"
    HYDRA_SYSTEM_SECRET          = random_password.auth_prod["hydra_system_secret"].result
    CUSTOMER_WEB_CLIENT_SECRET   = random_password.auth_prod["customer_web_client_secret"].result
    DEALER_WEB_CLIENT_SECRET     = random_password.auth_prod["dealer_web_client_secret"].result
    CUSTOMER_PROXY_COOKIE_SECRET = random_password.auth_prod_cookie["customer"].result
    DEALER_PROXY_COOKIE_SECRET   = random_password.auth_prod_cookie["dealer"].result
    # Atoloan staff: the admin site's Hydra client and its gateway (auth plan step 5c)
    STAFF_WEB_CLIENT_SECRET   = random_password.auth_prod["staff_web_client_secret"].result
    STAFF_PROXY_COOKIE_SECRET = random_password.auth_prod_cookie["staff"].result
    # Keys the HMAC of emailed sign-in codes (customer_login_codes); only atoloans-auth uses it
    CUSTOMER_AUTH_SECRET = random_password.auth_prod["customer_auth_secret"].result
    # atoloans-auth's TOKEN_TO_DEALER_HUB = dealer-hub's TOKEN_FROM_AUTH
    TOKEN_AUTH_TO_DEALER_HUB = random_password.auth_prod["auth_to_dealer_hub"].result
    # dealer-hub's TOKEN_TO_AUTH = atoloans-auth's TOKEN_FROM_DEALER_HUB (ending a dealer's sessions)
    TOKEN_DEALER_HUB_TO_AUTH = random_password.auth_prod["dealer_hub_to_auth"].result
    # The two tokens above: unused once step 4 runs; delete after its rollout (SWITCHOVER.md §10)
    # Service clients: hydra-setup registers them; each service reads only its own as AUTH_CLIENT_SECRET
    ATOLOAN_API_CLIENT_SECRET   = random_password.auth_prod["atoloan_api_client"].result
    DEALER_HUB_CLIENT_SECRET    = random_password.auth_prod["dealer_hub_client"].result
    BANK_FINDER_CLIENT_SECRET   = random_password.auth_prod["bank_finder_client"].result
    ATOLOANS_AUTH_CLIENT_SECRET = random_password.auth_prod["atoloans_auth_client"].result
  })
}
