# Stream Security — GCP agentless volume scanner.
#
# Submodule, so it declares no provider block and no terraform{} version
# constraint of its own beyond versions.tf — the caller configures `google`.
# See infrastructure-manager/volume-scanner for the root Stream drives.

locals {
  sa_account_id = "streamsec-volume-scanner${var.name_suffix}"
  job_name      = "streamsec-volume-scanner-orchestrator${var.name_suffix}"
  scheduler     = "streamsec-volume-scanner-cron${var.name_suffix}"

  scan_cloud_run       = lower(var.scan_cloud_run) == "true"
  scan_cloud_run_jobs  = lower(var.scan_cloud_run_jobs) == "true"
  scan_cloud_functions = lower(var.scan_cloud_functions) == "true"
  scan_gke_images      = lower(var.scan_gke_images) == "true"
  scan_data_volumes    = var.name_suffix == "" && lower(var.scan_data_volumes) == "true"
  scan_k8s_volumes     = local.scan_data_volumes && lower(var.scan_kubernetes_volumes) == "true"
  scan_data_stores     = lower(var.scan_data_stores) == "true"

  # A pin swaps scanner_image's tag or digest; a registry port is followed by "/", so it stays.
  scanner_image = var.scanner_version == "latest" ? var.scanner_image : "${replace(replace(var.scanner_image, "/@.*$/", ""), "/:[^/:]+$/", "")}:${var.scanner_version}"

  # The scanner's names for the kinds turned on. Sent as "none" when every one
  # is off: an unset COLLECTOR_WORKLOAD_KINDS means the scanner's defaults.
  workload_kinds = compact([
    local.scan_cloud_run ? "cloudrun" : "",
    local.scan_cloud_run_jobs ? "cloudrunjobs" : "",
    local.scan_cloud_functions ? "cloudfunctions" : "",
    local.scan_gke_images ? "gkeimages" : "",
  ])

  # Granted per kind, so turning a kind off also takes its access away; in
  # particular sourceCodeGet reads every function's source.
  workload_permissions = distinct(concat(
    local.scan_cloud_run || local.scan_cloud_run_jobs ? ["run.locations.list"] : [],
    # GKE images are listed by the Stream inventory, not a GCP API: pulling
    # them is all that kind needs.
    local.scan_cloud_run || local.scan_cloud_run_jobs || local.scan_gke_images ? [
      "artifactregistry.repositories.downloadArtifacts",
    ] : [],
    local.scan_cloud_run ? ["run.services.list", "run.revisions.get"] : [],
    local.scan_cloud_run_jobs ? ["run.jobs.list"] : [],
    local.scan_cloud_functions ? [
      "cloudfunctions.functions.list",
      "cloudfunctions.functions.sourceCodeGet",
    ] : [],
  ))

  # Launching and logging the Batch jobs every instance runs. batch.tasks.list
  # reads a failed job's tasks, which say why it failed.
  runtime_permissions = [
    "compute.subnetworks.use",
    "batch.jobs.create",
    "batch.jobs.get",
    "batch.jobs.delete",
    "batch.tasks.list",
    "logging.logEntries.create",
  ]

  # Disk scanning, and the snapshot sweep the orchestrator runs after every
  # cycle. A suffixed instance gets none of them: the sweep selects every
  # scanner snapshot in the project, so with them it would delete the default
  # instance's snapshots. Without them its sweep fails with a warning.
  disk_permissions = [
    "compute.instances.list",
    "compute.instances.get",
    "compute.instances.attachDisk",
    "compute.instances.detachDisk",
    "compute.disks.create",
    "compute.disks.get",
    "compute.disks.use",
    "compute.disks.useReadOnly",
    "compute.disks.delete",
    "compute.disks.list",
    "compute.disks.createSnapshot",
    "compute.snapshots.create",
    "compute.snapshots.setLabels",
    "compute.snapshots.get",
    "compute.snapshots.useReadOnly",
    "compute.snapshots.delete",
    "compute.snapshots.list",
    "compute.zoneOperations.get",
    "compute.globalOperations.get",
    "compute.regionOperations.get",
  ]

  # Batch requires a job's subnet in the job's region, so each region with VMs
  # needs its own. A hash of the name keeps a region's range fixed as others come and go.
  install_worker_cidr = "10.61.0.0/24"
  worker_cidrs = lower(var.scan_workload_only) == "true" ? {} : {
    for r in distinct([for r in split(",", lower(var.worker_regions)) : trimspace(r)]) :
    r => cidrsubnet("10.0.0.0/8", 16, parseint(substr(sha256(r), 0, 4), 16))
    if r != "" && r != lower(var.region)
  }
}

# Required APIs. Resource Manager serves a hub scanner's projects.get on the
# projects it covers, and is client-based: it counts against the caller's
# project, this one, not the project read.
resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",
    "batch.googleapis.com",
    "run.googleapis.com",
    "cloudscheduler.googleapis.com",
    "secretmanager.googleapis.com",
    "cloudresourcemanager.googleapis.com",
  ])
  project            = var.project_id
  service            = each.key
  disable_on_destroy = false
}

# Apart from the shared set, so turning data store scanning on or off leaves that set alone.
resource "google_project_service" "data_apis" {
  count              = local.scan_data_stores ? 1 : 0
  project            = var.project_id
  service            = "storage.googleapis.com"
  disable_on_destroy = false
}

# Single service account for orchestrator + worker; data store scanning has its own below.
resource "google_service_account" "scanner" {
  project      = var.project_id
  account_id   = local.sa_account_id
  display_name = "Stream Security volume scanner${var.name_suffix == "" ? "" : " (${var.name_suffix})"}"
}

# Least-privilege custom role: discover VMs, snapshot/attach disks, run Batch workers.
resource "google_project_iam_custom_role" "scanner" {
  project     = var.project_id
  role_id     = "streamsecVolumeScanner${replace(var.name_suffix, "-", "_")}"
  title       = "Stream Security Volume Scanner${var.name_suffix == "" ? "" : " (${var.name_suffix})"}"
  description = "Agentless scanning: discover VMs, snapshot/attach disks, run Batch workers, and read or pull the workloads whose kinds are on."
  permissions = concat(
    local.runtime_permissions,
    var.name_suffix == "" ? local.disk_permissions : [],
    local.workload_permissions,
    # Finds the buckets to sample, and skips a cycle while the last one's data jobs still run.
    local.scan_data_stores ? ["storage.buckets.list", "batch.jobs.list"] : [],
  )
}

resource "google_project_iam_member" "scanner" {
  project = var.project_id
  role    = google_project_iam_custom_role.scanner.id
  member  = "serviceAccount:${google_service_account.scanner.email}"
}

# actAs scoped to the scanner's OWN service account, not granted project-wide
# through the custom role. Project-wide, this plus batch.jobs.create lets a
# compromised scanner launch a Batch job as any service account in the project.
resource "google_service_account_iam_member" "scanner_act_as_self" {
  service_account_id = google_service_account.scanner.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.scanner.email}"
}

# Cloud Scheduler POSTs to the Cloud Run admin API as this service account, so
# it needs run.invoker ON THE JOB. Without it every scheduled trigger is
# rejected 403 and the scanner only ever runs if something else invokes it.
resource "google_cloud_run_v2_job_iam_member" "scanner_invoker" {
  project  = var.project_id
  location = var.region
  name     = google_cloud_run_v2_job.orchestrator.name
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.scanner.email}"
}

resource "google_project_iam_member" "scanner_agent_reporter" {
  project = var.project_id
  role    = "roles/batch.agentReporter"
  member  = "serviceAccount:${google_service_account.scanner.email}"
}

# Collection + acknowledge tokens in Secret Manager, not plaintext Cloud Run env.
resource "google_secret_manager_secret" "collection_token" {
  project   = var.project_id
  secret_id = "streamsec-volume-scanner${var.name_suffix}-collection-token"
  # In var.region: automatic means "global", which gcp.resourceLocations can
  # disallow. Existing secrets keep theirs; it can't change in place.
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }
  lifecycle {
    ignore_changes = [replication]
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "collection_token" {
  secret      = google_secret_manager_secret.collection_token.id
  secret_data = var.stream_collection_token
}

resource "google_secret_manager_secret" "ack_token" {
  project   = var.project_id
  secret_id = "streamsec-volume-scanner${var.name_suffix}-ack-token"
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }
  lifecycle {
    ignore_changes = [replication]
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "ack_token" {
  secret      = google_secret_manager_secret.ack_token.id
  secret_data = var.stream_ack_token
}

resource "google_secret_manager_secret_iam_member" "collection_token_accessor" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.collection_token.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.scanner.email}"
}

resource "google_secret_manager_secret_iam_member" "ack_token_accessor" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.ack_token.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.scanner.email}"
}

# Data store scanning: its Batch jobs run as their own service account, the
# only one that reads objects.
resource "google_service_account" "data_scanner" {
  count        = local.scan_data_stores ? 1 : 0
  project      = var.project_id
  account_id   = "streamsec-data-scanner${var.name_suffix}"
  display_name = "Stream Security data scanner${var.name_suffix == "" ? "" : " (${var.name_suffix})"}"
}

resource "google_project_iam_custom_role" "data_scanner" {
  count       = local.scan_data_stores ? 1 : 0
  project     = var.project_id
  role_id     = "streamsecDataScanner${replace(var.name_suffix, "-", "_")}"
  title       = "Stream Security Data Scanner${var.name_suffix == "" ? "" : " (${var.name_suffix})"}"
  description = "Data store scanning: read bucket metadata and write the scan job's logs."
  permissions = [
    "storage.buckets.get",
    "logging.logEntries.create",
  ]
}

resource "google_project_iam_member" "data_scanner" {
  count   = local.scan_data_stores ? 1 : 0
  project = var.project_id
  role    = google_project_iam_custom_role.data_scanner[0].id
  member  = "serviceAccount:${google_service_account.data_scanner[0].email}"
}

resource "google_project_iam_member" "data_scanner_object_viewer" {
  count   = local.scan_data_stores ? 1 : 0
  project = var.project_id
  role    = "roles/storage.objectViewer"
  member  = "serviceAccount:${google_service_account.data_scanner[0].email}"
}

resource "google_project_iam_member" "data_scanner_agent_reporter" {
  count   = local.scan_data_stores ? 1 : 0
  project = var.project_id
  role    = "roles/batch.agentReporter"
  member  = "serviceAccount:${google_service_account.data_scanner[0].email}"
}

resource "google_secret_manager_secret_iam_member" "data_scanner_collection_token_accessor" {
  count     = local.scan_data_stores ? 1 : 0
  project   = var.project_id
  secret_id = google_secret_manager_secret.collection_token.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.data_scanner[0].email}"
}

# actAs on the data scanner's account alone, never project-wide, so the
# orchestrator can launch data Batch jobs as it.
resource "google_service_account_iam_member" "scanner_act_as_data_scanner" {
  count              = local.scan_data_stores ? 1 : 0
  service_account_id = google_service_account.data_scanner[0].name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.scanner.email}"
}

# Isolated network + Cloud NAT for the no-external-IP scan workers.
resource "google_compute_network" "scanner" {
  project                 = var.project_id
  name                    = "streamsec-scanner-vpc${var.name_suffix}"
  auto_create_subnetworks = false
  depends_on              = [google_project_service.apis]
}

resource "google_compute_subnetwork" "scanner" {
  project                  = var.project_id
  name                     = "streamsec-scanner-subnet${var.name_suffix}"
  region                   = var.region
  network                  = google_compute_network.scanner.id
  ip_cidr_range            = local.install_worker_cidr
  private_ip_google_access = true
}

resource "google_compute_router" "scanner" {
  project = var.project_id
  name    = "streamsec-scanner-router${var.name_suffix}"
  region  = var.region
  network = google_compute_network.scanner.id
}

resource "google_compute_router_nat" "scanner" {
  project                            = var.project_id
  name                               = "streamsec-scanner-nat${var.name_suffix}"
  router                             = google_compute_router.scanner.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

resource "google_compute_subnetwork" "regional" {
  for_each                 = local.worker_cidrs
  project                  = var.project_id
  name                     = "streamsec-scanner-subnet${var.name_suffix}-${each.key}"
  region                   = each.key
  network                  = google_compute_network.scanner.id
  ip_cidr_range            = each.value
  private_ip_google_access = true

  lifecycle {
    precondition {
      condition     = length(distinct(concat(values(local.worker_cidrs), [local.install_worker_cidr]))) == length(local.worker_cidrs) + 1
      error_message = "Two of worker_regions hash to the same /24, or one to the install region's ${local.install_worker_cidr}, and subnets in one VPC cannot overlap."
    }
  }
}

resource "google_compute_router" "regional" {
  for_each = local.worker_cidrs
  project  = var.project_id
  name     = "streamsec-scanner-router${var.name_suffix}-${each.key}"
  region   = each.key
  network  = google_compute_network.scanner.id
}

resource "google_compute_router_nat" "regional" {
  for_each                           = local.worker_cidrs
  project                            = var.project_id
  name                               = "streamsec-scanner-nat${var.name_suffix}-${each.key}"
  router                             = google_compute_router.regional[each.key].name
  region                             = each.key
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

# Orchestrator Cloud Run Job (workers are created at runtime as Batch jobs).
resource "google_cloud_run_v2_job" "orchestrator" {
  name     = local.job_name
  location = var.region
  project  = var.project_id

  # The provider defaults this to true, which fails `deployments delete` and
  # any change that replaces the job.
  deletion_protection = false

  template {
    template {
      service_account = google_service_account.scanner.email

      # The orchestrator waits while its Batch workers scan, and Cloud Run's
      # default of 600s per attempt killed it mid-wait on every run. 23h is
      # the most a daily job can allow without one run's
      # orchestrator overlapping the next. It covers a first wave of shards
      # plus a retry each, since the scanner caps a worker at no more than
      # 11h. Fleets with more shards than run at once can still reach it, and
      # the workers of a run cut off here keep running on their own.
      timeout = "82800s"
      # No Cloud Run retries: the orchestrator keeps no state between attempts,
      # so a retry rescans the whole fleet, and after a 23h attempt it would
      # overlap the next scheduled run. The orchestrator retries failed shards
      # itself; a run that fails outright waits for the next daily one.
      max_retries = 0

      containers {
        image = local.scanner_image
        env {
          name  = "COLLECTOR_PROVIDER"
          value = "gcp"
        }
        env {
          name  = "COLLECTOR_ROLE"
          value = "orchestrator"
        }
        env {
          name  = "COLLECTOR_GCP_PROJECT"
          value = var.project_id
        }
        env {
          name  = "COLLECTOR_GCP_REGION"
          value = var.region
        }
        env {
          name  = "COLLECTOR_GCP_WORKER_IMAGE"
          value = local.scanner_image
        }
        env {
          name  = "COLLECTOR_GCP_WORKER_SA"
          value = google_service_account.scanner.email
        }
        env {
          name  = "COLLECTOR_GCP_WORKER_NETWORK"
          value = google_compute_network.scanner.id
        }
        env {
          name  = "COLLECTOR_GCP_WORKER_SUBNETWORK"
          value = google_compute_subnetwork.scanner.id
        }
        # Every worker subnet, install region first; the scanner picks the
        # shard's region's. Built from names so it is known at plan.
        env {
          name = "COLLECTOR_GCP_WORKER_SUBNETWORKS"
          value = join(",", [
            for s in concat([google_compute_subnetwork.scanner], [for r in sort(keys(local.worker_cidrs)) : google_compute_subnetwork.regional[r]]) :
            "projects/${var.project_id}/regions/${s.region}/subnetworks/${s.name}"
          ])
        }
        env {
          name  = "COLLECTOR_SCAN_LANGUAGE_PACKAGES"
          value = lower(var.scan_language_packages)
        }
        env {
          name  = "COLLECTOR_SCAN_SECRETS"
          value = lower(var.scan_secrets)
        }
        env {
          name  = "COLLECTOR_SCAN_AI_WORKLOADS"
          value = lower(var.scan_ai_workloads)
        }
        env {
          name  = "COLLECTOR_SCAN_DATA_VOLUMES"
          value = tostring(local.scan_data_volumes)
        }
        env {
          name  = "COLLECTOR_SCAN_KUBERNETES_VOLUMES"
          value = tostring(local.scan_k8s_volumes)
        }
        env {
          name  = "COLLECTOR_WORKLOAD_KINDS"
          value = length(local.workload_kinds) > 0 ? join(",", local.workload_kinds) : "none"
        }
        env {
          name  = "COLLECTOR_WORKLOAD_ONLY"
          value = lower(var.scan_workload_only)
        }
        env {
          name  = "COLLECTOR_SCAN_DATA_STORES"
          value = tostring(local.scan_data_stores)
        }
        # The service account data Batch jobs run as; absent while data store scanning is off.
        dynamic "env" {
          for_each = google_service_account.data_scanner[*].email
          content {
            name  = "COLLECTOR_GCP_DATA_SA"
            value = env.value
          }
        }
        env {
          name  = "COLLECTOR_STREAM_SCAN_URL"
          value = "${var.stream_api_url}/openapi/vulnerabilities/stream_scan/raw"
        }
        env {
          name = "COLLECTOR_STREAM_SCAN_TOKEN"
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.collection_token.secret_id
              version = "latest"
            }
          }
        }
        # Not a secret: the token's exact secret version, which the scanner
        # passes to its Batch workers so the token is not a plain job variable.
        env {
          name  = "COLLECTOR_STREAM_SCAN_TOKEN_SECRET"
          value = google_secret_manager_secret_version.collection_token.name
        }
        env {
          name  = "COLLECTOR_STREAM_SCAN_WORKSPACE"
          value = var.stream_customer_id
        }
        env {
          name  = "COLLECTOR_STREAM_API_URL"
          value = var.stream_api_url
        }
        env {
          name  = "STREAM_API_URL"
          value = var.stream_api_url
        }
        env {
          name  = "STREAM_CUSTOMER_ID"
          value = var.stream_customer_id
        }
        env {
          name = "STREAM_ACK_TOKEN"
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.ack_token.secret_id
              version = "latest"
            }
          }
        }
      }
    }
  }

  lifecycle {
    precondition {
      condition     = !(lower(var.scan_workload_only) == "true" && length(local.workload_kinds) == 0)
      error_message = "scan_workload_only skips VM disks, so it needs at least one of scan_cloud_run, scan_cloud_run_jobs, scan_cloud_functions or scan_gke_images; otherwise the scanner scans nothing."
    }
    precondition {
      condition     = var.name_suffix == "" || lower(var.scan_workload_only) == "true"
      error_message = "A suffixed instance must set scan_workload_only to \"true\": it gets no disk or snapshot permissions, since scanner snapshots are not scoped to an instance and a second disk scanner in the project would delete the first one's."
    }
  }

  depends_on = [
    google_project_service.apis,
    google_secret_manager_secret_version.collection_token,
    google_secret_manager_secret_version.ack_token,
    google_secret_manager_secret_iam_member.collection_token_accessor,
    google_secret_manager_secret_iam_member.ack_token_accessor,
  ]
}

# Cloud Scheduler cron: trigger the orchestrator daily.
resource "google_cloud_scheduler_job" "cron" {
  name      = local.scheduler
  project   = var.project_id
  region    = var.region
  schedule  = var.scan_schedule
  time_zone = "Etc/UTC"

  http_target {
    http_method = "POST"
    uri         = "https://${var.region}-run.googleapis.com/apis/run.googleapis.com/v1/namespaces/${var.project_id}/jobs/${local.job_name}:run"
    oauth_token {
      service_account_email = google_service_account.scanner.email
    }
  }

  depends_on = [
    google_cloud_run_v2_job.orchestrator,
    google_cloud_run_v2_job_iam_member.scanner_invoker,
  ]
}

# Acknowledge the install back to Stream Security (best-effort).
#
# jsonencode + stdin rather than shell interpolation: every input arrives from
# --input-values, so a value containing a quote would break out of the JSON
# literal. The environment also keeps the token off the process command line.
# template_version is omitted when unset so the wire format matches what the
# variable documents — absent reads as unknown, never as a wrong version.
locals {
  # Stream's scanner-callback route; the acknowledge token in the body is what
  # authenticates it. The ack below is intentionally non-fatal, so a URL that
  # doesn't answer leaves the apply green while Stream records nothing: the
  # acknowledgement test pins it.
  # trimsuffix, as the palo-alto-waf module does: stream_api_url legitimately
  # arrives with a trailing slash, and "//scanner-callback/..." would 404 —
  # silently, because the ack is non-fatal.
  stream_ack_url = "${trimsuffix(var.stream_api_url, "/")}/scanner-callback/gcp/${var.project_id}/acknowledge"

  stream_ack_payload = jsonencode(merge(
    {
      customer_id       = var.stream_customer_id
      project_id        = var.project_id
      status            = "deployed"
      acknowledge_token = var.stream_ack_token
    },
    var.stream_template_version == "" ? {} : { template_version = var.stream_template_version },
  ))
}

resource "terraform_data" "acknowledge" {
  # The version too, not just the job uid: bumping the module release changes
  # stream_template_version but nothing about the job, so without this the ack
  # never re-fires and Stream keeps recording the old version - defeating the
  # staleness detection this variable exists for.
  #
  # And the URL, so that changing where the ack is delivered re-delivers it. A
  # deployment re-applied at an unchanged job and version would otherwise keep
  # the old resource and never call the new endpoint - which is this very
  # change, and would have failed silently given the non-fatal provisioner.
  triggers_replace = [
    google_cloud_run_v2_job.orchestrator.uid,
    var.stream_template_version,
    local.stream_ack_url,
  ]

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "-c"]

    environment = {
      STREAM_ACK_URL     = local.stream_ack_url
      STREAM_ACK_PAYLOAD = local.stream_ack_payload
    }

    command = <<-EOT
      printf '%s' "$STREAM_ACK_PAYLOAD" | curl -fsS -X POST "$STREAM_ACK_URL" \
        -H "Content-Type: application/json" \
        --data-binary @- \
        || echo "ack callback failed (non-fatal); console may show 'pending' until first scan"
    EOT
  }
}

# One scan at install, as the AWS and Azure templates start one, instead of the
# first waiting up to a day for the schedule. Read at apply time whenever the
# wait or the job changes, so a token read at plan time can't expire unused.
data "google_client_config" "current" {
  depends_on = [time_sleep.iam_propagation, google_cloud_run_v2_job.orchestrator]
}

# Grants take typically 2 minutes to take effect, and the scanner fails a run
# at its first 403. The wait overlaps creating the job and the network.
resource "time_sleep" "iam_propagation" {
  create_duration = "180s"
  triggers = {
    service_account = google_service_account.scanner.unique_id
  }

  depends_on = [
    google_project_service.apis,
    google_project_iam_member.scanner,
    google_project_iam_member.scanner_agent_reporter,
    google_service_account_iam_member.scanner_act_as_self,
    google_secret_manager_secret_iam_member.collection_token_accessor,
    google_secret_manager_secret_iam_member.ack_token_accessor,
    google_project_iam_member.data_scanner,
    google_project_iam_member.data_scanner_object_viewer,
    google_project_iam_member.data_scanner_agent_reporter,
    google_secret_manager_secret_iam_member.data_scanner_collection_token_accessor,
    google_service_account_iam_member.scanner_act_as_data_scanner,
  ]
}

# Once per job: an Update scanner run keeps the job, so it doesn't scan again.
resource "terraform_data" "initial_scan" {
  triggers_replace = [google_cloud_run_v2_job.orchestrator.uid]
  input            = "https://run.googleapis.com/v2/projects/${var.project_id}/locations/${var.region}/jobs/${local.job_name}"

  # The token is sensitive, so Terraform suppresses the script's output.
  provisioner "local-exec" {
    interpreter = ["/bin/sh"]
    command     = "${path.module}/initial-scan.sh"
    on_failure  = continue

    environment = {
      RUN_JOB_URL      = self.input
      RUN_ACCESS_TOKEN = data.google_client_config.current.access_token
    }
  }

  # Last: after the ack, so Stream has the install before its first report, and
  # after the rest, so a failed apply leaves no scan running on its subnet.
  depends_on = [
    time_sleep.iam_propagation,
    terraform_data.acknowledge,
    google_compute_router_nat.scanner,
    google_compute_router_nat.regional,
    google_cloud_scheduler_job.cron,
    google_cloud_run_v2_job_iam_member.scanner_invoker,
  ]
}
