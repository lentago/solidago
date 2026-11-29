terraform {
  required_version = ">= 1.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    # Packaging the ALB-log shipper Lambda: archive_file zips the vendored
    # betula package; the external data source runs the pinned-ref fetch at plan
    # time (see modules/alb-log-shipper).
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
    external = {
      source  = "hashicorp/external"
      version = "~> 2.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Environment = "dev"
      Project     = "solidago"
      ManagedBy   = "terraform"
    }
  }
}

locals {
  # Both Grafana Cloud values must be non-empty to create the cross-account role.
  # Leave either blank in terraform.tfvars to skip the module entirely.
  # nonsensitive() declassifies only the emptiness test, never the external id
  # itself — a sensitive-derived value here would poison module count (a
  # plan-time error) and the grafana_cloudwatch_role_arn output (a validate
  # error: "Output refers to sensitive values").
  grafana_cloud_enabled = var.grafana_cloud_account_id != "" && nonsensitive(var.grafana_cloud_external_id != "")

  # Both Axiom datasets must be non-empty to enable log shipping to Axiom.
  # Leave either blank to skip it: the ingest secrets and the ALB-log shipper
  # are not created, and the ECS task definitions drop the FireLens sidecar and
  # log to their CloudWatch groups via plain awslogs instead (#188).
  axiom_enabled = var.axiom_ecs_dataset != "" && var.axiom_alb_dataset != ""

  # Per-module FireLens inputs: empty strings switch modules/ecs and
  # modules/site to the awslogs fallback.
  axiom_ecs_dataset      = local.axiom_enabled ? var.axiom_ecs_dataset : ""
  axiom_ecs_token_secret = local.axiom_enabled ? module.secrets.axiom_ingest_secret_arn : ""
}

module "vpc" {
  source = "../../modules/vpc"

  project     = var.project
  environment = var.environment

  availability_zones = ["us-east-1a", "us-east-1b"]

  # One NAT gateway (in us-east-1a) for both AZs (#271): saves the second
  # gateway's hours and public IPv4, about $37/month. Dev accepts that losing
  # us-east-1a also cuts us-east-1b's private egress.
  single_nat_gateway = true

  # Using defaults for all CIDRs — override here if needed
}
data "aws_caller_identity" "current" {}

# Dedicated CMK that encrypts the Terraform state bucket. Created outside
# Terraform by scripts/bootstrap/bootstrap-backend.sh (see backend.tf), so we
# look it up by alias rather than manage it here. Its ARN is handed to the IAM
# module so the GitHub Actions roles can read/write the KMS-encrypted state.
data "aws_kms_alias" "tfstate" {
  name = "alias/solidago-tfstate"
}

module "kms" {
  source = "../../modules/kms"

  environment    = var.environment
  project        = var.project
  aws_account_id = data.aws_caller_identity.current.account_id
  aws_region     = var.aws_region

  service_role_arns = [
    module.iam.ecs_task_execution_role_arn,
    module.iam.ecs_task_role_arn,
  ]
}
module "secrets" {
  source = "../../modules/secrets"

  environment = var.environment
  project     = var.project
  kms_key_arn = module.kms.key_arn

  axiom_enabled = local.axiom_enabled
}
module "iam" {
  source = "../../modules/iam"

  environment         = var.environment
  project             = var.project
  aws_account_id      = data.aws_caller_identity.current.account_id
  aws_region          = var.aws_region
  kms_key_arn         = module.kms.key_arn
  tfstate_kms_key_arn = data.aws_kms_alias.tfstate.target_key_arn
  github_org          = "lentago"
  github_repo         = "solidago"                     # Terraform pipeline role's OIDC trust
  app_github_repo     = "site-icecreamtofightwith-com" # App deploy role's OIDC trust (post-#55 split)

  # Additional workload repos that deploy onto this platform via the same app
  # OIDC role. Each site lives in its own repo and deploys via the shared
  # solidago-dev-github-actions role; the role's ECR/ECS permissions are already
  # account-scoped, so onboarding a site is just adding its trust sub here. The
  # rename-era dual-trust entries (ice-cream-book → site-icecreamtofightwith-com,
  # lentagolabs-dev → site-lentago-dev) were pruned in #173 once the renamed
  # repos' deploys were proven green: GitHub mints OIDC subs under a repo's
  # CURRENT name, so the old-name subs could never match and were dead weight.
  # The pitzilabs-dev / site-pitzilabs-dev trust was removed 2026-07-10 (#80)
  # when the retired Pitzi Labs preview site was torn down. The sites ride on
  # the shared ALB — see module.site_lentago below.
  additional_app_github_repos = [
    "site-lentago-dev",
    # pondviewlane.com content — deploys the built Astro site to
    # module.site_pondview below as a hidden, unlisted preview for trustee review
    # before any public launch. The public-record site content was split out of
    # the private cpitzi/essex-crossing-hoa wiki into its own org repo,
    # lentago/site-pondviewlane-com, which owns the deploy; the private wiki
    # publishes to it one-way and no longer deploys (its old trust entry was
    # pruned here once the new repo's deploy was proven on the preview host).
    #
    # lentago/site-pondviewlane-com — trusted via its IMMUTABLE subject claim.
    # GitHub now issues immutable OIDC subs (numeric org/repo IDs) for this
    # repo, and the repo-level use_immutable_subject=false does not override it,
    # so its token sub is
    #   repo:lentago@297986315/site-pondviewlane-com@1304395322:ref:refs/heads/main
    # (org id 297986315 / repo id 1304395322). We trust that immutable form; the
    # plain "repo:lentago/site-pondviewlane-com:ref:refs/heads/main" never matches.
    # The "/" makes the iam module emit it verbatim as
    # repo:<value>:ref:refs/heads/main — which is exactly the sub above. Bonus:
    # immutable IDs survive a repo rename, unlike the plain-name entries the
    # older repos use.
    "lentago@297986315/site-pondviewlane-com@1304395322",
  ]

  # Hand-written SSM slots the apply job's post-apply check reads (#230); keep
  # in step with SSM_SLOTS in .github/workflows/terraform.yml.
  out_of_band_secret_parameter_arns = [module.ask_pondview.api_key_ssm_arn]

  # Observability fabric Phase 2: the execution role reads the FireLens ->
  # Axiom ingest header at container start.
  additional_execution_secret_arns = local.axiom_enabled ? [module.secrets.axiom_ingest_secret_arn] : []
}
module "security_groups" {
  source = "../../modules/security-groups"

  environment = var.environment
  project     = var.project
  vpc_id      = module.vpc.vpc_id
}
# --- Phase 3: Compute & Containers ---
module "ecr" {
  source = "../../modules/ecr"

  project     = var.project
  environment = var.environment
}

module "dns" {
  source = "../../modules/dns"

  project     = var.project
  environment = var.environment
  domain_name = "icecreamtofightwith.com"

  subject_alternative_names = ["*.icecreamtofightwith.com"]

  create_alb_alias = true
  alb_dns_name     = module.alb.alb_dns_name
  alb_zone_id      = module.alb.alb_zone_id

  # The domain sends no email (#167). SPF hard-fails all senders and DMARC
  # rejects anything claiming to be from it, as for pondviewlane.com and
  # essexcrossingatmontserrat.com. No MX. Add mail records here if that changes.
  spf_txt   = "v=spf1 -all"
  dmarc_txt = "v=DMARC1; p=reject; sp=reject; adkim=s; aspf=s;"
}
module "alb" {
  source = "../../modules/alb"

  project           = var.project
  environment       = var.environment
  vpc_id            = module.vpc.vpc_id
  public_subnet_ids = module.vpc.public_subnet_ids
  security_group_id = module.security_groups.alb_security_group_id
  certificate_arn   = module.dns.certificate_arn

  # Deliver per-request access logs to a dedicated S3 bucket — the visitor-
  # source signal (client IP, referer, user-agent) for betula -> Axiom.
  enable_access_logs = true
}

# --- ALB access-log -> Axiom shipper (visitor-source telemetry) ---
# The deployment half of the pipeline module.alb opened above (#108, closing the
# loop on #106/#107). Packages betula's reusable S3->Axiom shipper
# (lentago/betula clients/aws/alb-logs/alb_shipper, pinned) as a Lambda and
# triggers it on ObjectCreated in the access-logs bucket. betula owns the
# shipper code; this repo owns the AWS moving parts (Lambda, IAM, notification),
# mirroring how it owns the ECS FireLens sidecars for the ECS emitter.
module "alb_log_shipper" {
  count  = local.axiom_enabled ? 1 : 0
  source = "../../modules/alb-log-shipper"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region

  access_logs_bucket = module.alb.access_logs_bucket
  access_logs_prefix = module.alb.access_logs_prefix

  # Parallel to the ECS FireLens dataset (cjp-solidago-ecs); a distinct
  # dataset for the S3-based ALB access-log source. The token is the BARE
  # form the Python shipper expects (see modules/secrets), not the FireLens
  # header form used by module.ecs.
  axiom_dataset          = var.axiom_alb_dataset
  axiom_token_secret_arn = module.secrets.axiom_alb_ingest_secret_arn

  # The module resolves the token by reading the secret's current *version*
  # (aws_secretsmanager_secret_version) to inject it into the Lambda env. The
  # ARN input alone only orders against the secret shell, so gate the whole
  # module on module.secrets to guarantee the placeholder version exists first.
  depends_on = [module.secrets]
}

# Adding count to module.alb_log_shipper (#188) shifted its address to [0];
# same no-op state rename as module.grafana_cloud below.
moved {
  from = module.alb_log_shipper
  to   = module.alb_log_shipper[0]
}
module "ecs" {
  source = "../../modules/ecs"

  # Observability fabric Phase 2: container logs -> Axiom via FireLens
  # (betula archive plane; one shared dataset, services distinguished by the
  # ecs metadata FireLens stamps on every event).
  axiom_dataset          = local.axiom_ecs_dataset
  axiom_token_secret_arn = local.axiom_ecs_token_secret

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region

  app_subnet_ids     = module.vpc.app_subnet_ids
  security_group_id  = module.security_groups.app_security_group_id
  target_group_arn   = module.alb.target_group_arn
  ecr_repository_url = module.ecr.repository_url

  task_execution_role_arn = module.iam.ecs_task_execution_role_arn
  task_role_arn           = module.iam.ecs_task_role_arn

  # aws_ecs_service has an implicit dep on the target group ARN but not on
  # the listener that binds the TG to the ALB. On cold starts where ACM
  # validation delays the HTTPS listener, ECS CreateService races and
  # fails with "target group does not have an associated load balancer".
  # Issue #50. The dep lives here because the ordering is between two
  # sibling modules — the ecs module on its own can't express it.
  depends_on = [module.alb]
}
module "ecs_autoscaling" {
  source = "../../modules/ecs-autoscaling"

  project     = var.project
  environment = var.environment

  ecs_cluster_name = module.ecs.cluster_name
  ecs_service_name = module.ecs.service_name

  # One task at rest (#277), scaling out to six under load. Saves about
  # $9/month. One task means no AZ redundancy for the app at rest: a task or
  # AZ failure is a gap until ECS replaces the task, and deploys briefly run
  # two tasks (deployment_maximum_percent = 200) before draining the old one.
  min_capacity = 1
  max_capacity = 6
}

# --- Additional site: Lentago Labs landing (lentagolabs-dev) ---
# The Tidewater (teal+copper+limestone) rebrand of the retired pitzilabs-dev —
# same nginx-on-Fargate static-site shape. Rides on the SHARED ALB + ECS cluster
# behind its own hidden, unguessable subdomain of icecreamtofightwith.com
# (covered by the existing wildcard cert — no new cert). Reuses the app
# security group (already allows ALB->app:8080) and the ECS task roles. A
# host-header listener rule (priority 110) routes only this hostname here;
# everything else still hits the primary app's default action. (Priority 100 is
# now free — it belonged to the torn-down site_pitzilabs preview, #80.)
module "site_lentago" {
  source = "../../modules/site"

  # Observability fabric Phase 2: container logs -> Axiom via FireLens
  # (betula archive plane; one shared dataset, services distinguished by the
  # ecs metadata FireLens stamps on every event).
  axiom_dataset          = local.axiom_ecs_dataset
  axiom_token_secret_arn = local.axiom_ecs_token_secret

  project     = var.project
  environment = var.environment
  name        = "lentago"
  aws_region  = var.aws_region

  hostname               = var.lentago_preview_host
  listener_rule_priority = 110

  vpc_id            = module.vpc.vpc_id
  app_subnet_ids    = module.vpc.app_subnet_ids
  security_group_id = module.security_groups.app_security_group_id
  ecs_cluster_id    = module.ecs.cluster_id

  https_listener_arn = module.alb.https_listener_arn
  alb_dns_name       = module.alb.alb_dns_name
  alb_zone_id        = module.alb.alb_zone_id
  route53_zone_id    = module.dns.zone_id

  task_execution_role_arn = module.iam.ecs_task_execution_role_arn
  task_role_arn           = module.iam.ecs_task_role_arn

  # Promoted to its own apex domain (lentago.dev) via module.lentago_domain
  # below, so the hidden preview DNS record is retired. The host-header rule
  # stays to keep the target group ALB-associated (the ECS service depends on
  # it; it can't depend on the apex-domain rule without a module cycle).
  create_dns_record = false

  # Low-traffic preview: one task is plenty.
  desired_count = 1

  # Fargate Spot (#277, ADR-0010). Spot does not run ARM64, so this site
  # stays x86_64. A Spot interruption is a gap of a few minutes until the
  # replacement task passes the target group's health check.
  capacity_provider_strategy = [{ capacity_provider = "FARGATE_SPOT", weight = 1 }]
}

# --- Promote lentagolabs-dev to its public apex domain: lentago.dev ---
# Brings the registered apex domain lentago.dev online in front of the EXISTING
# site_lentago backend (target group) on the shared ALB. Its own Route 53 zone +
# ACM cert (apex + www, attached to the shared HTTPS listener via SNI) + a
# host-header rule route lentago.dev / www.lentago.dev to that target group.
# Two-phase apply: `terraform apply
# -target=module.lentago_domain.aws_route53_zone.this` first, re-delegate the NS
# at the registrar (Squarespace), then a full apply — otherwise ACM DNS
# validation hangs until the delegation is live. See the module header.
module "lentago_domain" {
  source = "../../modules/apex-domain"

  project     = var.project
  environment = var.environment
  name        = "lentago"
  domain_name = "lentago.dev"

  target_group_arn   = module.site_lentago.target_group_arn
  https_listener_arn = module.alb.https_listener_arn
  alb_dns_name       = module.alb.alb_dns_name
  alb_zone_id        = module.alb.alb_zone_id

  # Unique vs lentago preview (110). (Priority 100 was freed by #80.)
  listener_rule_priority = 120

  # Email is on Fastmail — SPF authorizes Fastmail's senders and hard-fails the
  # rest (lentago.dev sends only via Fastmail).
  spf_txt = "v=spf1 include:spf.messagingengine.com -all"

  # Google Search Console domain-property verification. Shares the apex TXT set
  # with the SPF record above (Route 53 allows one TXT set per name). KEEP —
  # Google periodically re-checks; removing it un-verifies the property.
  apex_txt_extra = [
    "google-site-verification=QSbzH-SgyajmEAlo83Kgs9pm_lqsqp17N6vDtzkqi3g",
  ]

  # Fastmail mail DNS (MX + DKIM + DMARC). SPF is spf_txt above. SRV client-
  # autodiscovery records can be appended here later from the Fastmail admin.
  extra_records = [
    # Inbound mail
    { name = "", type = "MX", ttl = 300, records = ["10 in1-smtp.messagingengine.com", "20 in2-smtp.messagingengine.com"] },
    # DKIM signing keys (Fastmail publishes the actual keys behind these CNAMEs)
    { name = "fm1._domainkey", type = "CNAME", ttl = 300, records = ["fm1.lentago.dev.dkim.fmhosted.com"] },
    { name = "fm2._domainkey", type = "CNAME", ttl = 300, records = ["fm2.lentago.dev.dkim.fmhosted.com"] },
    { name = "fm3._domainkey", type = "CNAME", ttl = 300, records = ["fm3.lentago.dev.dkim.fmhosted.com"] },
    # DMARC — start in monitor mode (p=none); tighten to quarantine/reject later.
    { name = "_dmarc", type = "TXT", ttl = 300, records = ["v=DMARC1; p=none;"] },
    # GitHub org domain verification for github.com/lentago (proves lentago.dev
    # ownership → "Verified" badge). KEEP — GitHub periodically re-checks; removing
    # this record un-verifies the domain.
    { name = "_gh-lentago-o", type = "TXT", ttl = 300, records = ["0db43759c9"] },
    # GitHub Pages custom-domain verification for lentago.dev (guards against
    # domain takeover on Pages). KEEP — same periodic re-check as the org record.
    { name = "_github-pages-challenge-lentago", type = "TXT", ttl = 300, records = ["9eee8470d3efb8d9b52199a9874d03"] },
  ]
}

# --- Additional site: pondviewlane.com (Pond View Lane public-record site) ---
# A hidden, unlisted preview of the Pond View Lane public-record helper site, for
# the association's trustees to review before any public launch. Same shape as
# module.site_lentago: rides the shared ALB + ECS cluster behind an unguessable
# single-label subdomain of icecreamtofightwith.com (wildcard cert, no new
# cert), reuses the app SG and ECS task roles. create_dns_record stays true —
# unlike site_lentago this one is NOT promoted to an apex domain; the hidden
# preview host IS the delivery surface. Source repo lentago/site-pondviewlane-com
# is public; only the built static site is served, and it holds public-record
# content only (the private cpitzi/essex-crossing-hoa wiki publishes to it
# one-way). Hostname comes from the PONDVIEW_PREVIEW_HOST Actions var (out of
# git), same as the other previews.
module "site_pondview" {
  source = "../../modules/site"

  # Observability fabric Phase 2: container logs -> Axiom via FireLens, same
  # shared dataset as the other sites (distinguished by ECS metadata).
  axiom_dataset          = local.axiom_ecs_dataset
  axiom_token_secret_arn = local.axiom_ecs_token_secret

  project     = var.project
  environment = var.environment
  name        = "pondview"
  aws_region  = var.aws_region

  hostname               = var.pondview_preview_host
  listener_rule_priority = 130

  # Promoted to its own apex (module.pondview_domain) at the 2026-07 public
  # launch: retire the hidden preview host's DNS alias. The host-header listener
  # rule stays so the target group remains associated with the ALB; the apex
  # (pondviewlane.com) is now the sole delivery surface.
  create_dns_record = false

  vpc_id            = module.vpc.vpc_id
  app_subnet_ids    = module.vpc.app_subnet_ids
  security_group_id = module.security_groups.app_security_group_id
  ecs_cluster_id    = module.ecs.cluster_id

  https_listener_arn = module.alb.https_listener_arn
  alb_dns_name       = module.alb.alb_dns_name
  alb_zone_id        = module.alb.alb_zone_id
  route53_zone_id    = module.dns.zone_id

  task_execution_role_arn = module.iam.ecs_task_execution_role_arn
  task_role_arn           = module.iam.ecs_task_role_arn

  # Low-traffic preview: one task is plenty.
  desired_count = 1

  # Fargate Spot (#277, ADR-0010). Spot does not run ARM64, so this site
  # stays x86_64. A Spot interruption is a gap of a few minutes until the
  # replacement task passes the target group's health check.
  capacity_provider_strategy = [{ capacity_provider = "FARGATE_SPOT", weight = 1 }]
}

# --- "Ask the Wiki" answer endpoint for the Essex Crossing HOA wiki ---
# The composed-answer backend for the wiki's prominently-featured "Ask" box: a
# small Node Lambda behind a public function URL that the static site POSTs
# retrieved passages to and gets back a claude-haiku-4-5 answer (see
# modules/ask-lambda). CORS is locked to the site's current delivery origin —
# the hidden preview host — so only the trustee-review site can call it; add the
# public apex here at launch. The Anthropic key is not a Terraform value: the
# function reads it at runtime from an SSM SecureString written out of band
# (output pondview_ask_api_key_ssm_path; see modules/ask-lambda, #230), so it
# never enters tfstate. The site learns this endpoint via
# the PUBLIC_ASK_ENDPOINT Actions variable in lentago/site-pondviewlane-com,
# wired to the module's function_url output.
module "ask_pondview" {
  source = "../../modules/ask-lambda"

  project     = var.project
  environment = var.environment
  name        = "pondview"
  aws_region  = var.aws_region

  # The site's public delivery origins the browser sends. Two apex domains now
  # share this one Lambda (identical content → identical RAG index): pondviewlane.com
  # and essexcrossingatmontserrat.com. Comma-separated allow-list — the handler
  # matches the request Origin against it and echoes the match back (with
  # `vary: origin`). Apex-only: www hosts are 301-redirected to their apex at the
  # container (nginx) layer, so no www Origin ever reaches here. Scheme-qualified,
  # no trailing slash, to match the Origin header.
  allowed_origin = "https://pondviewlane.com,https://essexcrossingatmontserrat.com"

  # The answer model (MODEL in modules/ask-lambda/src/handler.mjs, currently
  # claude-sonnet-5 with adaptive thinking) can run tens of seconds per turn,
  # well past the 30s module default. Give it room; the handler aborts the
  # model call at 110s and answers 504.
  lambda_timeout = 120

  # Errors, Throttles and URL 5xx alarms (#241) go to the platform alert topic.
  alarm_topic_arn = module.monitoring.sns_topic_arn

  # The log holds visitors' question text: the one log group on the platform
  # CMK (docs/decisions/0009, #246).
  log_kms_key_arn = module.kms.key_arn
}

# --- Apex domain: pondviewlane.com (public launch) ---
# Brings the registered apex domain online in front of the existing
# module.site_pondview backend on the shared ALB — its own Route 53 zone, ACM
# cert (apex + www) attached to the shared HTTPS listener via SNI, and a host-
# header rule. Same pattern as module.lentago_domain. Two-phase apply: create
# the zone, re-delegate the nameservers at the registrar (Squarespace), then
# apply the rest, or ACM DNS validation hangs (~75 min). The hidden preview host
# is retired at cutover (module.site_pondview create_dns_record = false) and the
# Ask CORS origin flips to the apex (module.ask_pondview allowed_origin).
module "pondview_domain" {
  source = "../../modules/apex-domain"

  project     = var.project
  environment = var.environment
  name        = "pondview"
  domain_name = "pondviewlane.com"

  target_group_arn   = module.site_pondview.target_group_arn
  https_listener_arn = module.alb.https_listener_arn
  alb_dns_name       = module.alb.alb_dns_name
  alb_zone_id        = module.alb.alb_zone_id

  # Unique across the shared listener: 110 lentago-preview, 120 lentago.dev,
  # 130 pondview-preview, 140 pondviewlane.com.
  listener_rule_priority = 140

  # The site sends no email. Declare it: SPF hard-fails all senders and DMARC
  # rejects anything claiming to be from pondviewlane.com — anti-spoofing for a
  # no-mail domain. No MX. Add mail records here later if that ever changes.
  spf_txt = "v=spf1 -all"

  # Google Search Console domain-property verification. Route 53 is
  # authoritative for pondviewlane.com (the domain is registered at Squarespace
  # but delegated here), so the token must live in this zone — a token added in
  # the Squarespace DNS panel is inert. It shares the apex TXT set with the SPF
  # record above (one TXT set per name).
  apex_txt_extra = [
    "google-site-verification=dFG66cvAe6gjMPiDqX7Tx6SUvycoRf_Sr8u0gBFnXVo",
  ]

  extra_records = [
    { name = "_dmarc", type = "TXT", ttl = 300, records = ["v=DMARC1; p=reject; sp=reject; adkim=s; aspf=s;"] },
  ]
}

# --- Apex domain: essexcrossingatmontserrat.com (sister of pondviewlane.com) ---
# A second registered apex fronting the SAME existing module.site_pondview backend
# on the shared ALB — no new ECR repo, ECS service, or target group. The site
# container serves a second build "skin" for this Host via nginx vhost switching
# (companion work in lentago/site-pondviewlane-com); both apexes route to
# module.site_pondview's target group. Same pattern as module.pondview_domain:
# own Route 53 zone, ACM cert (apex + www) attached to the shared HTTPS listener
# via SNI, host-header rule. Two-phase apply: create the zone, re-delegate the
# nameservers at the registrar, then apply the rest, or ACM DNS validation hangs.
# The Ask CORS origin (module.ask_pondview allowed_origin) already lists this apex.
module "essexcrossing_domain" {
  source = "../../modules/apex-domain"

  project     = var.project
  environment = var.environment
  name        = "essexcrossing"
  domain_name = "essexcrossingatmontserrat.com"

  target_group_arn   = module.site_pondview.target_group_arn
  https_listener_arn = module.alb.https_listener_arn
  alb_dns_name       = module.alb.alb_dns_name
  alb_zone_id        = module.alb.alb_zone_id

  # Unique across the shared listener: 110 lentago-preview, 120 lentago.dev,
  # 130 pondview-preview, 140 pondviewlane.com, 150 essexcrossingatmontserrat.com.
  listener_rule_priority = 150

  # The site sends no email. SPF hard-fails all senders; DMARC rejects anything
  # claiming to be from the domain — anti-spoofing for a no-mail domain. No MX.
  spf_txt = "v=spf1 -all"

  # Google Search Console domain-property verification. Route 53 is authoritative
  # for essexcrossingatmontserrat.com (registrar-delegated here), so the token
  # must live in this zone. It shares the apex TXT set with the SPF record above
  # (one TXT set per name).
  apex_txt_extra = [
    "google-site-verification=5cEUUNNPjGAWMaBvUL5Uan9b7uA7AE7rvwK8oRxhrZE",
  ]

  extra_records = [
    { name = "_dmarc", type = "TXT", ttl = 300, records = ["v=DMARC1; p=reject; sp=reject; adkim=s; aspf=s;"] },
  ]
}

# --- Phase 4: Data Layer ---
module "rds" {
  source = "../../modules/rds"

  project     = var.project
  environment = var.environment

  data_subnet_ids       = module.vpc.data_subnet_ids
  rds_security_group_id = module.security_groups.rds_security_group_id
  kms_key_arn           = module.kms.key_arn

  # Single-AZ for dev (#271): halves the instance and storage cost (about
  # $14/month). Backups and point-in-time recovery are unchanged; what is
  # lost is the standby, so an AZ outage or instance failure means a
  # restore, not a failover. The module default stays Multi-AZ for any
  # other environment.
  multi_az = false

  # Dev applies modifications at apply time rather than in the Sunday
  # maintenance window, so a merged change is live when the apply finishes
  # and later plans do not keep showing it.
  apply_immediately = true
}

module "s3" {
  source = "../../modules/s3"

  project     = var.project
  environment = var.environment
  kms_key_arn = module.kms.key_arn

  # Phase 5: Service access for log delivery
  aws_account_id           = data.aws_caller_identity.current.account_id
  enable_cloudtrail_access = true
  cloudtrail_key_prefix    = "cloudtrail"
  enable_config_access     = true
  config_key_prefix        = "config"
}

module "elasticache" {
  source = "../../modules/elasticache"

  project     = var.project
  environment = var.environment

  data_subnet_ids         = module.vpc.data_subnet_ids
  redis_security_group_id = module.security_groups.redis_security_group_id
  kms_key_arn             = module.kms.key_arn
}

# --- Phase 5: Observability ---
module "monitoring" {
  source = "../../modules/monitoring"

  project     = var.project
  environment = var.environment

  alert_email = "cpitzi@gmail.com"

  # ECS dimensions
  ecs_cluster_name = module.ecs.cluster_name
  ecs_service_name = module.ecs.service_name

  # ALB dimensions
  alb_arn_suffix          = module.alb.alb_arn_suffix
  target_group_arn_suffix = module.alb.target_group_arn_suffix

  # RDS dimensions
  rds_instance_id = module.rds.instance_id

  # ElastiCache dimensions
  elasticache_replication_group_id = module.elasticache.replication_group_id
}

module "dashboard" {
  source = "../../modules/dashboard"

  project     = var.project
  environment = var.environment

  ecs_cluster_name                 = module.ecs.cluster_name
  ecs_service_name                 = module.ecs.service_name
  alb_arn_suffix                   = module.alb.alb_arn_suffix
  target_group_arn_suffix          = module.alb.target_group_arn_suffix
  db_instance_identifier           = module.rds.instance_id
  elasticache_replication_group_id = module.elasticache.replication_group_id
  waf_web_acl_name                 = module.waf.web_acl_name
  nat_gateway_ids                  = module.vpc.nat_gateway_ids
}

module "grafana_cloud" {
  count  = local.grafana_cloud_enabled ? 1 : 0
  source = "../../modules/grafana-cloud"

  project     = var.project
  environment = var.environment

  grafana_cloud_account_id  = var.grafana_cloud_account_id
  grafana_cloud_external_id = var.grafana_cloud_external_id
}

# State migration: adding count to module.grafana_cloud shifts its address from
# module.grafana_cloud to module.grafana_cloud[0]. This moved block tells
# Terraform to treat the existing instance as already at [0] — no resource
# changes, just an address rename in state.
moved {
  from = module.grafana_cloud
  to   = module.grafana_cloud[0]
}

module "cloudtrail" {
  source = "../../modules/cloudtrail"

  project     = var.project
  environment = var.environment

  s3_bucket_name = module.s3.bucket_id
  kms_key_arn    = module.kms.key_arn

  # CIS 3.x metric-filter alarms (#244) go to the platform alert topic.
  alarm_topic_arn = module.monitoring.sns_topic_arn
}

module "aws_config" {
  source = "../../modules/aws-config"

  project     = var.project
  environment = var.environment

  s3_bucket_name = module.s3.bucket_id
  s3_key_prefix  = "config"
  sns_topic_arn  = module.monitoring.sns_topic_arn
}

module "budgets" {
  source = "../../modules/budgets"

  project     = var.project
  environment = var.environment

  # Set above the expected run rate after #271 (about $150/month including
  # GuardDuty), so the 100% notification means an anomaly rather than an
  # ordinary month.
  monthly_budget_amount = "175"
  sns_topic_arn         = module.monitoring.sns_topic_arn

  # GuardDuty's alarm (#243): about $6 a month expected (modules/guardduty
  # header), so $10 means well past the estimate.
  service_budgets = {
    guardduty = {
      limit    = "10"
      services = ["Amazon GuardDuty"]
    }
  }
}

# --- uvularia demo sandbox (issue #195) ---
# Fences the lentago/uvularia demonstration "Ask" function off inside this one
# account: a single OIDC deploy role trusting only lentago/uvularia-demo-ask-rules,
# a permissions boundary + uvularia-demo- name prefix capping it to Lambda / IAM
# / DynamoDB / SSM-read / CloudWatch Logs, state access limited to one key, and a
# $5 budget + error alarm on their own SNS topic. The demo itself is Terraformed
# from the rules repo through this role — this module only builds the fence. See
# modules/uvularia-demo-sandbox/README.md (what it isolates, what it cannot, and
# one-apply teardown). Reuses the account-level GitHub OIDC provider and the
# bootstrap-managed state CMK; touches no other module's permissions.
module "uvularia_demo_sandbox" {
  source = "../../modules/uvularia-demo-sandbox"

  project     = var.project
  environment = var.environment

  aws_account_id = data.aws_caller_identity.current.account_id
  aws_region     = var.aws_region

  # Created 2026-10-03, so GitHub issues this repo the immutable numeric-ID OIDC
  # subject; the role trusts repo:lentago@<org-id>/uvularia-demo-ask-rules@<id>:...
  rules_repo_id = 1403723366 # gh api repos/lentago/uvularia-demo-ask-rules --jq .id

  oidc_provider_arn   = module.iam.github_oidc_provider_arn
  tfstate_kms_key_arn = data.aws_kms_alias.tfstate.target_key_arn
}

# --- Phase 7: Security Hardening ---
module "waf" {
  source = "../../modules/waf"

  project     = var.project
  environment = var.environment
  alb_arn     = module.alb.alb_arn
}

# Threat detection (#243): findings of severity 4+ email the alert topic.
module "guardduty" {
  source = "../../modules/guardduty"

  project         = var.project
  environment     = var.environment
  alarm_topic_arn = module.monitoring.sns_topic_arn
}

moved {
  from = module.cloudtrail.aws_s3_bucket_policy.cloudtrail
  to   = module.s3.aws_s3_bucket_policy.this[0]
}
