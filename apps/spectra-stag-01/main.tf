# ---- Isolated per-env compute: own ECS cluster + ASG + capacity provider ----
module "ecs" {
  source = "../../modules/ecs-cluster"

  name                  = local.name
  private_subnet_ids    = local.net.private_subnet_ids
  ecs_security_group_id = local.net.ecs_security_group_id
  instance_type         = var.instance_type
  min_size              = var.ecs_min_size
  max_size              = var.ecs_max_size
  desired_capacity      = var.ecs_desired_capacity
}

# ---- Per-env image registry ----
module "ecr" {
  source = "../../modules/ecr"
  name   = local.name
}

# ---- Per-env screenshots bucket ----
module "screenshots" {
  source      = "../../modules/screenshots-bucket"
  name        = local.name
  kms_key_arn = local.net.kms_key_arn
}

# ---- Per-env Cognito user pool for the portal ----
module "cognito" {
  source        = "../../modules/cognito"
  name          = local.name
  region        = var.region
  domain_suffix = data.aws_caller_identity.current.account_id
  # /oauth2/idpresponse is the ALB's own reserved callback path - authentication
  # is completed by the load balancer, not by an app route.
  callback_urls = var.domain_portal == "" ? ["https://localhost/oauth2/idpresponse"] : ["https://${var.domain_portal}/oauth2/idpresponse"]
  logout_urls   = var.domain_portal == "" ? ["https://localhost"] : ["https://${var.domain_portal}"]
}

# ---- Per-env ingest queue (agent-api sends, worker drains) ----
module "events_queue" {
  source                     = "../../modules/sqs"
  name                       = local.name
  visibility_timeout_seconds = var.events_visibility_timeout_seconds
}

# ---- App IAM roles for the ECS tasks (shared module) ----
# ---- Audit vault: a WORM copy of the audit log ----
# Migration 0014 makes audit_log append-only for the application role, but the
# RDS master still owns the table. Nothing inside a database can defend it
# against its own owner, so the worker seals new audit rows into this bucket,
# where Object Lock refuses a delete from anyone at all. See the module header
# for why COMPLIANCE rather than GOVERNANCE, and why the retention window
# starts short.
module "audit_vault" {
  source      = "../../modules/audit-vault"
  name        = local.name
  kms_key_arn = local.net.kms_key_arn
}

module "task_iam" {
  source                 = "../../modules/task-iam"
  name                   = local.name
  screenshots_bucket_arn = module.screenshots.bucket_arn
  kms_key_arn            = local.net.kms_key_arn
  region                 = var.region
  account_id             = data.aws_caller_identity.current.account_id
  db_resource_id         = local.dat.db_resource_id
  db_name                = var.db_name
  events_queue_arn       = module.events_queue.queue_arn
  app_secret_arns        = [module.app_secrets.jwt_secret_arn]
  audit_vault_bucket_arn = module.audit_vault.bucket_arn
}

# ---- Per-env app secrets (container only; value set out-of-band) ----
module "app_secrets" {
  source      = "../../modules/app-secrets"
  name        = local.name
  kms_key_arn = local.net.kms_key_arn
}

# ---- agent-api: the only internet-facing service ----
module "agent_api" {
  source = "../../modules/ecs-service"

  name                   = "${local.name}-agent-api"
  service_name           = "agent-api"
  cluster_arn            = module.ecs.cluster_arn
  capacity_provider_name = module.ecs.capacity_provider_name
  image                  = "${module.ecr.repository_urls["agent-api"]}:${var.agent_api_image_tag}"
  task_role_arn          = module.task_iam.task_role_arn
  execution_role_arn     = module.task_iam.task_execution_role_arn
  region                 = var.region
  desired_count          = var.agent_api_desired_count
  container_port         = 8080

  attach_to_alb     = true
  vpc_id            = local.net.vpc_id
  listener_arn      = local.edge.https_listener_arn
  host_header       = var.domain_agent
  rule_priority     = var.agent_api_rule_priority
  health_check_path = "/healthz"

  environment = {
    PORT               = "8080"
    AWS_REGION         = var.region
    DB_HOST            = local.dat.db_address
    DB_NAME            = var.db_name
    DB_USER            = "${var.db_name}_app"
    EVENTS_QUEUE_URL   = module.events_queue.queue_url
    SCREENSHOTS_BUCKET = module.screenshots.bucket_name
    JWT_SECRET_ARN     = module.app_secrets.jwt_secret_arn
  }
}

# ---- portal: the human-facing admin + reporting UI ----
# Authentication is done by the ALB (authenticate-cognito on this service's
# listener rule), so the container never sees an anonymous request and holds no
# session secret. It reads Postgres directly with an RDS IAM token - there is no
# separate API tier, because the portal needs database access for the dashboards
# regardless.
module "portal" {
  source = "../../modules/ecs-service"

  name                   = "${local.name}-portal"
  service_name           = "portal"
  cluster_arn            = module.ecs.cluster_arn
  capacity_provider_name = module.ecs.capacity_provider_name
  image                  = "${module.ecr.repository_urls["portal"]}:${var.portal_image_tag}"
  task_role_arn          = module.task_iam.portal_role_arn
  execution_role_arn     = module.task_iam.task_execution_role_arn
  region                 = var.region
  desired_count          = var.portal_desired_count
  container_port         = 3000

  attach_to_alb = true
  vpc_id        = local.net.vpc_id
  listener_arn  = local.edge.https_listener_arn
  host_header   = var.domain_portal
  rule_priority = var.portal_rule_priority
  # Liveness, NOT readiness: /api/readyz touches the database, and a DB blip
  # would otherwise deregister every portal task at once.
  health_check_path = "/api/healthz"

  cognito_user_pool_arn       = module.cognito.user_pool_arn
  cognito_user_pool_client_id = module.cognito.user_pool_client_id
  cognito_user_pool_domain    = module.cognito.user_pool_domain

  environment = {
    PORT       = "3000"
    HOSTNAME   = "0.0.0.0"
    AWS_REGION = var.region
    DB_HOST    = local.dat.db_address
    DB_NAME    = var.db_name
    DB_USER    = "${var.db_name}_app"
    # The portal PROXIES screenshot bytes rather than handing out presigned
    # URLs, so it reads from the bucket itself. Its task role already had
    # s3:GetObject + kms:Decrypt for exactly this; only the bucket NAME was
    # missing. A presigned URL would work without a session and make every
    # fetch after the first invisible to the audit log.
    SCREENSHOTS_BUCKET = module.screenshots.bucket_name
    # The ALB signs the x-amzn-oidc-data header it adds after Cognito auth;
    # the portal checks that header's `signer` equals this ARN, so a token
    # minted by any OTHER load balancer in the region is refused.
    ALB_ARN = local.edge.alb_arn
  }
}

# ---- worker: drains the queue, no load balancer ----
module "worker" {
  source = "../../modules/ecs-service"

  name                   = "${local.name}-worker"
  service_name           = "worker"
  cluster_arn            = module.ecs.cluster_arn
  capacity_provider_name = module.ecs.capacity_provider_name
  image                  = "${module.ecr.repository_urls["worker"]}:${var.worker_image_tag}"
  task_role_arn          = module.task_iam.worker_role_arn
  execution_role_arn     = module.task_iam.task_execution_role_arn
  region                 = var.region
  desired_count          = var.worker_desired_count

  attach_to_alb = false

  environment = {
    AWS_REGION       = var.region
    DB_HOST          = local.dat.db_address
    DB_NAME          = var.db_name
    DB_USER          = "${var.db_name}_app"
    EVENTS_QUEUE_URL = module.events_queue.queue_url
    RETAIN_MONTHS    = "6"

    # Sealing is OFF until this is set, so the bucket exists and is empty until
    # the worker carrying the sealer is deployed. Order of operations, not a
    # feature flag: apply the infrastructure, then ship the code.
    AUDIT_VAULT_BUCKET = module.audit_vault.bucket_name
  }
}

# ---- Alarms, routed to this environment's PagerDuty service ----
# Named <environment>-<component>-<condition>, e.g. spectra-stag-01-portal-5xx-error.
# PagerDuty groups on the alarm name, so one real problem becomes one incident.
#
# The worker appears with an empty target group on purpose: it sits behind no
# load balancer, so it gets CPU and memory alarms and not 5xx or unhealthy-host
# ones, which could never fire for it.
module "alarms" {
  source = "../../modules/app-alarms"

  name        = local.name
  kms_key_arn = local.net.kms_key_arn

  pagerduty_integration_url = try(local.obs.pagerduty_integration_urls[local.name], "")

  alb_arn_suffix   = local.edge.alb_arn_suffix
  ecs_cluster_name = module.ecs.cluster_name
  ecs_cluster_arn  = module.ecs.cluster_arn

  services = {
    "agent-api" = {
      service_name            = module.agent_api.service_name
      target_group_arn_suffix = module.agent_api.target_group_arn_suffix
      log_group               = module.agent_api.log_group
    }
    "portal" = {
      service_name            = module.portal.service_name
      target_group_arn_suffix = module.portal.target_group_arn_suffix
      log_group               = module.portal.log_group
    }
    "worker" = {
      service_name            = module.worker.service_name
      target_group_arn_suffix = module.worker.target_group_arn_suffix
      log_group               = module.worker.log_group
    }
  }

  events_queue_name = module.events_queue.queue_name
  dlq_name          = element(split(":", module.events_queue.dlq_arn), 5)
}

# ---- CI/CD: GitHub merge -> arm64 build -> ECR -> ECS rollout ----
# The api repo yields TWO images from one source tree, so one pipeline builds
# both and deploys both services together.
module "pipeline_api" {
  source = "../../modules/cicd-pipeline"

  name             = "${local.name}-api"
  region           = var.region
  account_id       = data.aws_caller_identity.current.account_id
  connection_arn   = local.cicd.github_connection_arn
  repository_id    = var.api_repository_id
  branch           = var.pipeline_branch
  require_approval = var.pipeline_require_approval

  ecs_cluster_name    = module.ecs.cluster_name
  artifact_bucket     = local.cicd.artifact_bucket
  artifact_bucket_arn = local.cicd.artifact_bucket_arn
  kms_key_arn         = local.net.kms_key_arn

  task_role_arns = [
    module.task_iam.task_role_arn,
    module.task_iam.worker_role_arn,
    module.task_iam.task_execution_role_arn,
  ]

  images = [
    {
      key            = "agent-api"
      dockerfile     = "Dockerfile"
      ecr_repository = module.ecr.repository_urls["agent-api"]
      container_name = module.agent_api.container_name
      ecs_service    = module.agent_api.service_name
    },
    {
      key            = "worker"
      dockerfile     = "Dockerfile.worker"
      ecr_repository = module.ecr.repository_urls["worker"]
      container_name = module.worker.container_name
      ecs_service    = module.worker.service_name
    },
  ]
}

module "pipeline_portal" {
  source = "../../modules/cicd-pipeline"

  name             = "${local.name}-portal"
  region           = var.region
  account_id       = data.aws_caller_identity.current.account_id
  connection_arn   = local.cicd.github_connection_arn
  repository_id    = var.portal_repository_id
  branch           = var.pipeline_branch
  require_approval = var.pipeline_require_approval

  ecs_cluster_name    = module.ecs.cluster_name
  artifact_bucket     = local.cicd.artifact_bucket
  artifact_bucket_arn = local.cicd.artifact_bucket_arn
  kms_key_arn         = local.net.kms_key_arn

  task_role_arns = [
    module.task_iam.portal_role_arn,
    module.task_iam.task_execution_role_arn,
  ]

  # Replay this repo's SQL against a real Postgres before anything is built.
  # The schema comes from the ops bucket, where spectra-db.sh publish already
  # puts it, so no cross-repo credential is involved. See the sql_checks
  # variable in modules/cicd-pipeline for why this is here and not in GitHub.
  sql_checks = {
    migrations_s3_uri    = "${local.dat.db_artifacts_s3_base}/migrations"
    artifacts_bucket_arn = local.dat.db_artifacts_bucket_arn
  }

  images = [
    {
      key            = "portal"
      dockerfile     = "Dockerfile"
      ecr_repository = module.ecr.repository_urls["portal"]
      container_name = module.portal.container_name
      ecs_service    = module.portal.service_name
    },
  ]
}
