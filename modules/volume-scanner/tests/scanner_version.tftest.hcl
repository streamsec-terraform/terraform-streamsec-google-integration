mock_provider "google" {}

variables {
  project_id              = "stream-test-123"
  region                  = "us-central1"
  stream_api_url          = "https://tenant.streamsec.io"
  stream_customer_id      = "0123456789abcdef01234567"
  stream_ack_token        = "test-ack-token"
  stream_collection_token = "test-collection-token"
}

# The orchestrator runs the image and hands it to its Batch workers, so both
# must carry the pin.
run "scanner_version_latest_keeps_the_image_as_given" {
  command = plan

  variables {
    scanner_image = "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:v0.5.60"
  }

  assert {
    condition = alltrue([
      google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].image == "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:v0.5.60",
      one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_GCP_WORKER_IMAGE"]) == "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:v0.5.60",
    ])
    error_message = "With scanner_version left at latest, the orchestrator and its workers must run scanner_image unchanged."
  }
}

run "scanner_version_pins_the_default_image" {
  command = plan

  variables {
    scanner_version = "v0.5.62"
  }

  assert {
    condition = alltrue([
      google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].image == "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:v0.5.62",
      one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_GCP_WORKER_IMAGE"]) == "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:v0.5.62",
    ])
    error_message = "A pinned scanner_version must replace the default image's tag for the orchestrator and its workers."
  }
}

run "scanner_version_replaces_a_mirrored_images_tag" {
  command = plan

  variables {
    scanner_image   = "europe-docker.pkg.dev/my-project/mirror/volume-scanner:latest"
    scanner_version = "v0.5.62"
  }

  assert {
    condition = alltrue([
      google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].image == "europe-docker.pkg.dev/my-project/mirror/volume-scanner:v0.5.62",
      one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_GCP_WORKER_IMAGE"]) == "europe-docker.pkg.dev/my-project/mirror/volume-scanner:v0.5.62",
    ])
    error_message = "A pinned scanner_version must replace a mirrored image's tag and keep its registry."
  }
}

run "scanner_version_keeps_a_registry_port" {
  command = plan

  variables {
    scanner_image   = "registry.example.com:5000/scanner:1.0"
    scanner_version = "v0.5.62"
  }

  assert {
    condition = alltrue([
      google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].image == "registry.example.com:5000/scanner:v0.5.62",
      one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_GCP_WORKER_IMAGE"]) == "registry.example.com:5000/scanner:v0.5.62",
    ])
    error_message = "A pinned scanner_version must replace the tag, not the registry's port."
  }
}

run "scanner_version_tags_an_untagged_image_behind_a_port" {
  command = plan

  variables {
    scanner_image   = "registry.example.com:5000/scanner"
    scanner_version = "v0.5.62"
  }

  assert {
    condition = alltrue([
      google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].image == "registry.example.com:5000/scanner:v0.5.62",
      one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_GCP_WORKER_IMAGE"]) == "registry.example.com:5000/scanner:v0.5.62",
    ])
    error_message = "An untagged image behind a registry port must keep the port and gain the pinned tag."
  }
}

run "scanner_version_replaces_a_digest" {
  command = plan

  variables {
    scanner_image   = "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    scanner_version = "v0.5.62"
  }

  assert {
    condition = alltrue([
      google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].image == "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:v0.5.62",
      one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_GCP_WORKER_IMAGE"]) == "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:v0.5.62",
    ])
    error_message = "A pinned scanner_version must replace the image's digest."
  }
}

run "scanner_version_replaces_a_tag_and_digest" {
  command = plan

  variables {
    scanner_image   = "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:latest@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    scanner_version = "v0.5.62"
  }

  assert {
    condition = alltrue([
      google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].image == "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:v0.5.62",
      one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_GCP_WORKER_IMAGE"]) == "us-docker.pkg.dev/stream-secops-project/streamsec-public/volume-scanner:v0.5.62",
    ])
    error_message = "A pinned scanner_version must replace both the image's tag and its digest."
  }
}

run "scanner_version_rejects_a_partial_version" {
  command = plan

  variables {
    scanner_version = "v0.5"
  }

  expect_failures = [var.scanner_version]
}

run "scanner_version_rejects_a_tag_without_v" {
  command = plan

  variables {
    scanner_version = "0.5.62"
  }

  expect_failures = [var.scanner_version]
}

run "scanner_version_rejects_a_pre_release_tag" {
  command = plan

  variables {
    scanner_version = "v0.5.63-rc.1"
  }

  expect_failures = [var.scanner_version]
}

run "scanner_version_rejects_an_empty_value" {
  command = plan

  variables {
    scanner_version = ""
  }

  expect_failures = [var.scanner_version]
}
