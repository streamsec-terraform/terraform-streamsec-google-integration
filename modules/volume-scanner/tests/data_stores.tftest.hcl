mock_provider "google" {}

variables {
  project_id              = "stream-test-123"
  region                  = "us-central1"
  stream_api_url          = "https://tenant.streamsec.io"
  stream_customer_id      = "0123456789abcdef01234567"
  stream_ack_token        = "test-ack-token"
  stream_collection_token = "test-collection-token"
}

# Off by default: nothing for data store scanning exists, and the scanner gets
# no bucket access.
run "data_stores_off_by_default" {
  command = plan

  assert {
    condition = (
      length(google_service_account.data_scanner) == 0
      && length(google_project_iam_custom_role.data_scanner) == 0
      && length(google_project_iam_member.data_scanner_object_viewer) == 0
      && length(google_service_account_iam_member.scanner_act_as_data_scanner) == 0
      && length(google_project_service.data_apis) == 0
    )
    error_message = "With scan_data_stores off, the module must create nothing for data store scanning."
  }

  assert {
    condition     = !contains(google_project_iam_custom_role.scanner.permissions, "storage.buckets.list") && !contains(google_project_iam_custom_role.scanner.permissions, "batch.jobs.list")
    error_message = "With scan_data_stores off, the scanner's role must not list buckets or Batch jobs."
  }

  assert {
    condition = (
      one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_SCAN_DATA_STORES"]) == "false"
      && length([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e if e.name == "COLLECTOR_GCP_DATA_SA"]) == 0
    )
    error_message = "With scan_data_stores off, the orchestrator must get COLLECTOR_SCAN_DATA_STORES=false and no COLLECTOR_GCP_DATA_SA."
  }

  assert {
    condition     = output.data_scanner_service_account_email == null
    error_message = "With scan_data_stores off, there is no data scanner service account to output."
  }
}

# On: only the data scanner's account reads objects, and the scanner may launch
# jobs as that account alone.
run "data_stores_on" {
  command = plan

  variables {
    scan_data_stores = "true"
  }

  override_resource {
    target          = google_service_account.scanner
    override_during = plan
    values = {
      email = "streamsec-volume-scanner@stream-test-123.iam.gserviceaccount.com"
      name  = "projects/stream-test-123/serviceAccounts/streamsec-volume-scanner@stream-test-123.iam.gserviceaccount.com"
    }
  }

  override_resource {
    target          = google_service_account.data_scanner
    override_during = plan
    values = {
      email = "streamsec-data-scanner@stream-test-123.iam.gserviceaccount.com"
      name  = "projects/stream-test-123/serviceAccounts/streamsec-data-scanner@stream-test-123.iam.gserviceaccount.com"
    }
  }

  assert {
    condition     = google_service_account.data_scanner[0].account_id == "streamsec-data-scanner"
    error_message = "Data store scanning must create the data scanner's own service account."
  }

  assert {
    condition = (
      google_project_iam_member.data_scanner_object_viewer[0].project == "stream-test-123"
      && google_project_iam_member.data_scanner_object_viewer[0].role == "roles/storage.objectViewer"
      && google_project_iam_member.data_scanner_object_viewer[0].member == "serviceAccount:streamsec-data-scanner@stream-test-123.iam.gserviceaccount.com"
    )
    error_message = "Object read must be granted on the project to the data scanner's account."
  }

  assert {
    condition = (
      google_service_account_iam_member.scanner_act_as_data_scanner[0].service_account_id == google_service_account.data_scanner[0].name
      && google_service_account_iam_member.scanner_act_as_data_scanner[0].role == "roles/iam.serviceAccountUser"
      && google_service_account_iam_member.scanner_act_as_data_scanner[0].member == "serviceAccount:streamsec-volume-scanner@stream-test-123.iam.gserviceaccount.com"
    )
    error_message = "The scanner's account must get actAs on the data scanner's account, so the orchestrator can launch data jobs as it."
  }

  assert {
    condition     = contains(google_project_iam_custom_role.scanner.permissions, "storage.buckets.list") && contains(google_project_iam_custom_role.scanner.permissions, "batch.jobs.list")
    error_message = "The scanner's role must list buckets to find the ones to sample, and Batch jobs to see the last cycle's data jobs."
  }

  assert {
    condition     = length(google_project_iam_custom_role.scanner.permissions) == 26 + 7 + 2
    error_message = "Data store scanning must add storage.buckets.list and batch.jobs.list alone to the scanner's role."
  }

  assert {
    condition = (
      length(google_project_iam_custom_role.data_scanner[0].permissions) == 2
      && toset(google_project_iam_custom_role.data_scanner[0].permissions) == toset(["storage.buckets.get", "logging.logEntries.create"])
    )
    error_message = "The data scanner's custom role must hold exactly storage.buckets.get and logging.logEntries.create."
  }

  assert {
    condition = (
      google_project_iam_member.data_scanner_agent_reporter[0].role == "roles/batch.agentReporter"
      && google_project_iam_member.data_scanner_agent_reporter[0].member == "serviceAccount:streamsec-data-scanner@stream-test-123.iam.gserviceaccount.com"
    )
    error_message = "The data scanner's account must report its Batch job's state."
  }

  assert {
    condition = (
      google_secret_manager_secret_iam_member.data_scanner_collection_token_accessor[0].secret_id == google_secret_manager_secret.collection_token.secret_id
      && google_secret_manager_secret_iam_member.data_scanner_collection_token_accessor[0].member == "serviceAccount:streamsec-data-scanner@stream-test-123.iam.gserviceaccount.com"
    )
    error_message = "The data scanner's account must read the collection token, and only that secret."
  }

  assert {
    condition = (
      google_project_service.data_apis[0].service == "storage.googleapis.com"
      && google_project_service.data_apis[0].disable_on_destroy == false
    )
    error_message = "Data store scanning must enable the Cloud Storage API and never disable it on removal."
  }

  assert {
    condition = (
      one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_SCAN_DATA_STORES"]) == "true"
      && one([for e in google_cloud_run_v2_job.orchestrator.template[0].template[0].containers[0].env : e.value if e.name == "COLLECTOR_GCP_DATA_SA"]) == google_service_account.data_scanner[0].email
    )
    error_message = "The orchestrator must get COLLECTOR_SCAN_DATA_STORES=true and the data scanner's account as COLLECTOR_GCP_DATA_SA."
  }

  assert {
    condition     = output.data_scanner_service_account_email == google_service_account.data_scanner[0].email
    error_message = "The module must output the data scanner's account."
  }
}

# The longest suffix still fits the 30-character service account id.
run "data_stores_on_a_suffixed_instance" {
  command = plan

  variables {
    name_suffix        = "-abcde"
    scan_workload_only = "true"
    scan_data_stores   = "true"
  }

  assert {
    condition = (
      google_service_account.data_scanner[0].account_id == "streamsec-data-scanner-abcde"
      && length(google_service_account.data_scanner[0].account_id) <= 30
      && google_project_iam_custom_role.data_scanner[0].role_id == "streamsecDataScanner_abcde"
    )
    error_message = "A suffixed instance's data scanner account and role must carry the suffix."
  }
}

run "data_stores_case_insensitive" {
  command = plan

  variables {
    scan_data_stores = "True"
  }

  assert {
    condition     = length(google_service_account.data_scanner) == 1
    error_message = "scan_data_stores = \"True\" must turn data store scanning on."
  }
}

run "data_stores_must_be_a_boolean_string" {
  command = plan

  variables {
    scan_data_stores = "yes"
  }

  expect_failures = [var.scan_data_stores]
}
