# ── Services split out of atoloan-backend (prod): their secrets (auth plan step 3d) ──
# k8s/aws-prod/services-aws-prod.yaml syncs these into each service's namespace.
#
# One-time database setup for dealer-hub's own database on the existing RDS, run once
# with the master credentials before the first deploy:
#   CREATE ROLE dealerhub LOGIN PASSWORD '<PGPASSWORD from atoloan/prod/dealer-hub>';
#   CREATE DATABASE dealerhub OWNER dealerhub;
#   REVOKE ALL ON DATABASE dealerhub FROM PUBLIC;
# dealer-hub creates its own tables at startup.

# One token per caller -> target pair (step 1). Unused once step 4's service tokens run:
# delete this secret after that rollout (k8s/SWITCHOVER.md §10)
resource "random_password" "service_tokens_prod" {
  for_each = toset([
    "dealer_hub_to_backend",
    "dealer_hub_to_bank_finder",
    "bank_finder_to_dealer_hub",
    "backend_to_rate_sheets",
  ])
  length  = 48
  special = false # sent in headers
}

resource "aws_secretsmanager_secret" "service_tokens_prod" {
  name        = "atoloan/prod/service-tokens"
  description = "Service-to-service tokens for prod, one per caller -> target pair (managed by Terraform)"
  tags = {
    Environment = "prod"
    Project     = "atoloan"
  }
}

resource "aws_secretsmanager_secret_version" "service_tokens_prod" {
  secret_id = aws_secretsmanager_secret.service_tokens_prod.id
  secret_string = jsonencode({
    DEALER_HUB_TO_BACKEND     = random_password.service_tokens_prod["dealer_hub_to_backend"].result
    DEALER_HUB_TO_BANK_FINDER = random_password.service_tokens_prod["dealer_hub_to_bank_finder"].result
    BANK_FINDER_TO_DEALER_HUB = random_password.service_tokens_prod["bank_finder_to_dealer_hub"].result
    BACKEND_TO_RATE_SHEETS    = random_password.service_tokens_prod["backend_to_rate_sheets"].result
  })
}

resource "random_password" "dealer_hub_prod" {
  for_each = toset(["db_password", "jwt_secret_key"])
  length   = 48
  special  = false
}

resource "aws_secretsmanager_secret" "dealer_hub_prod" {
  name        = "atoloan/prod/dealer-hub"
  description = "dealer-hub-backend: its dealerhub database and session signing key for prod (managed by Terraform)"
  tags = {
    Environment = "prod"
    Project     = "atoloan"
    Service     = "dealer-hub"
  }
}

resource "aws_secretsmanager_secret_version" "dealer_hub_prod" {
  secret_id = aws_secretsmanager_secret.dealer_hub_prod.id
  secret_string = jsonencode({
    PGHOST     = aws_db_instance.atoloan_postgres_prod.address
    PGPORT     = tostring(aws_db_instance.atoloan_postgres_prod.port)
    PGDATABASE = "dealerhub"
    PGUSER     = "dealerhub"
    PGPASSWORD = random_password.dealer_hub_prod["db_password"].result
    # Required at startup even when AUTH_MODE=token (no dealerhub_session cookies are issued)
    JWT_SECRET_KEY = random_password.dealer_hub_prod["jwt_secret_key"].result
  })
}
