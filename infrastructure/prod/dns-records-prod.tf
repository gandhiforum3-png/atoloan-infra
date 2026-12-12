# ── DNS records for prod (written into the shared Route 53 zone) ──────────────
# The zone itself lives in infrastructure/dns/ and is looked up via data source
# in provider.tf. These records are owned by the prod module — they are created
# on terraform apply and removed on terraform destroy. The zone survives.

# atoloans.com → prod server (frontend)
resource "aws_route53_record" "atoloans_root" {
  zone_id = data.aws_route53_zone.atoloans.zone_id
  name    = "atoloans.com"
  type    = "A"
  ttl     = 300
  records = [aws_eip.atoloan_k8s_prod.public_ip]
}

# www.atoloans.com → atoloans.com redirect (CNAME)
resource "aws_route53_record" "atoloans_www" {
  zone_id = data.aws_route53_zone.atoloans.zone_id
  name    = "www.atoloans.com"
  type    = "CNAME"
  ttl     = 300
  records = ["atoloans.com"]
}

# api.atoloans.com → prod server (backend)
resource "aws_route53_record" "atoloans_api" {
  zone_id = data.aws_route53_zone.atoloans.zone_id
  name    = "api.atoloans.com"
  type    = "A"
  ttl     = 300
  records = [aws_eip.atoloan_k8s_prod.public_ip]
}

# auth.atoloans.com → the same ingress: Hydra's public endpoints + atoloans-auth's sign-in pages
resource "aws_route53_record" "atoloans_auth" {
  zone_id = data.aws_route53_zone.atoloans.zone_id
  name    = "auth.atoloans.com"
  type    = "A"
  ttl     = 300
  records = [aws_eip.atoloan_k8s_prod.public_ip]
}

# dealer-api.atoloans.com → the same ingress: dealer-hub-backend behind the dealer gateway
# (k8s/aws-prod/gateway-dealer-api-aws-prod.yaml). Hydra sends dealers back to its /oauth2/callback.
resource "aws_route53_record" "atoloans_dealer_api" {
  zone_id = data.aws_route53_zone.atoloans.zone_id
  name    = "dealer-api.atoloans.com"
  type    = "A"
  ttl     = 300
  records = [aws_eip.atoloan_k8s_prod.public_ip]
}

# dealer.atoloans.com → the same ingress: the dealer site (k8s/aws-prod/services-aws-prod.yaml)
resource "aws_route53_record" "atoloans_dealer" {
  zone_id = data.aws_route53_zone.atoloans.zone_id
  name    = "dealer.atoloans.com"
  type    = "A"
  ttl     = 300
  records = [aws_eip.atoloan_k8s_prod.public_ip]
}

# admin.atoloans.com and admin-api.atoloans.com → the same ingress: the staff admin site and
# its API (dealer-hub's /admin behind the staff gateway; auth plan step 5c)
resource "aws_route53_record" "atoloans_admin" {
  for_each = toset(["admin.atoloans.com", "admin-api.atoloans.com"])
  zone_id  = data.aws_route53_zone.atoloans.zone_id
  name     = each.value
  type     = "A"
  ttl      = 300
  records  = [aws_eip.atoloan_k8s_prod.public_ip]
}

# postgres.atoloans.com → RDS endpoint (CNAME alias)
# If RDS is ever recreated, update only this record — nothing else changes.
resource "aws_route53_record" "atoloans_postgres" {
  zone_id = data.aws_route53_zone.atoloans.zone_id
  name    = "postgres.atoloans.com"
  type    = "CNAME"
  ttl     = 300
  records = [aws_db_instance.atoloan_postgres_prod.address]
}
