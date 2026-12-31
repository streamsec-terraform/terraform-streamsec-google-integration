mock_provider "google" {}

variables {
  project_id              = "stream-test-123"
  region                  = "us-central1"
  stream_api_url          = "https://tenant.streamsec.io"
  stream_customer_id      = "0123456789abcdef01234567"
  stream_ack_token        = "test-ack-token"
  stream_collection_token = "test-collection-token"
}

# Infra Manager input values. A test can't read the module's resources from
# here; modules/volume-scanner's tests check the env they set.
run "data_disk_toggles_are_accepted" {
  command = plan

  variables {
    scan_data_volumes       = "False"
    scan_kubernetes_volumes = "TRUE"
  }
}

# No longer used: any value, even one the old validation rejected, is still accepted.
run "stopped_vm_toggles_are_accepted" {
  command = plan

  variables {
    scan_stopped_vms    = "yes"
    stopped_vm_scan_day = "sat"
  }
}

# The module's output shows the input reached it.
run "data_stores_toggle_reaches_the_module" {
  command = plan

  variables {
    scan_data_stores = "true"
  }

  override_resource {
    target          = module.volume_scanner.google_service_account.data_scanner
    override_during = plan
    values = {
      email = "streamsec-data-scanner@stream-test-123.iam.gserviceaccount.com"
      name  = "projects/stream-test-123/serviceAccounts/streamsec-data-scanner@stream-test-123.iam.gserviceaccount.com"
    }
  }

  assert {
    condition     = module.volume_scanner.data_scanner_service_account_email == "streamsec-data-scanner@stream-test-123.iam.gserviceaccount.com"
    error_message = "scan_data_stores must reach the module, which then creates the data scanner's service account."
  }
}

run "data_stores_off_by_default" {
  command = plan

  assert {
    condition     = module.volume_scanner.data_scanner_service_account_email == null
    error_message = "Data store scanning must be off unless scan_data_stores is set."
  }
}

run "kubernetes_volumes_must_be_a_boolean_string" {
  command = plan

  variables {
    scan_kubernetes_volumes = "yes"
  }

  expect_failures = [var.scan_kubernetes_volumes]
}
