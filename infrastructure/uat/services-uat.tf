# ── Services split out of atoloan-backend (uat): their secrets (auth plan step 3d) ──
# k8s/aws-uat/services-aws-uat.yaml syncs these into each service's namespace.
#
# One-time database setup for dealer-hub's own database on the existing RDS, run once
# with the master credentials before the first deploy:
#   CREATE ROLE dealerhub LOGIN PASSWORD '<PGPASSWORD from atoloan/uat/dealer-hub>';
#   CREATE DATABASE dealerhub OWNER dealerhub;
#   REVOKE ALL ON DATABASE dealerhub FROM PUBLIC;
# dealer-hub creates its own tables at startup.

# One token per caller -> target pair (step 1). Unused once step 4's service tokens run:
# delete this secret after that rollout (k8s/SWITCHOVER.md §10)
resource "random_password" "service_tokens_uat" {
  for_each = toset([
    "dealer_hub_to_backend",
    "dealer_hub_to_bank_finder",
    "bank_finder_to_dealer_hub",
    "backend_to_rate_sheets",
  ])
  length  = 48
  special = false # sent in headers
}

resource "aws_secretsmanager_secret" "service_tokens_uat" {
  name        = "atoloan/uat/service-tokens"
  description = "Service-to-service tokens for uat, one per caller -> target pair (managed by Terraform)"
  tags = {
    Environment = "uat"
    Project     = "atoloan"
  }
}

resource "aws_secretsmanager_secret_version" "service_tokens_uat" {
  secret_id = aws_secretsmanager_secret.service_tokens_uat.id
  secret_string = jsonencode({
    DEALER_HUB_TO_BACKEND     = random_password.service_tokens_uat["dealer_hub_to_backend"].result
    DEALER_HUB_TO_BANK_FINDER = random_password.service_tokens_uat["dealer_hub_to_bank_finder"].result
    BANK_FINDER_TO_DEALER_HUB = random_password.service_tokens_uat["bank_finder_to_dealer_hub"].result
    BACKEND_TO_RATE_SHEETS    = random_password.service_tokens_uat["backend_to_rate_sheets"].result
  })
}

resource "random_password" "dealer_hub_uat" {
  for_each = toset(["db_password", "jwt_secret_key"])
  length   = 48
  special  = false
}

resource "aws_secretsmanager_secret" "dealer_hub_uat" {
  name        = "atoloan/uat/dealer-hub"
  description = "dealer-hub-backend: its dealerhub database and session signing key for uat (managed by Terraform)"
  tags = {
    Environment = "uat"
    Project     = "atoloan"
    Service     = "dealer-hub"
  }
}

resource "aws_secretsmanager_secret_version" "dealer_hub_uat" {
  secret_id = aws_secretsmanager_secret.dealer_hub_uat.id
  secret_string = jsonencode({
    PGHOST     = aws_db_instance.atoloan_postgres_uat.address
    PGPORT     = tostring(aws_db_instance.atoloan_postgres_uat.port)
    PGDATABASE = "dealerhub"
    PGUSER     = "dealerhub"
    PGPASSWORD = random_password.dealer_hub_uat["db_password"].result
    # Required at startup even when AUTH_MODE=token (no dealerhub_session cookies are issued)
    JWT_SECRET_KEY = random_password.dealer_hub_uat["jwt_secret_key"].result
  })
}
