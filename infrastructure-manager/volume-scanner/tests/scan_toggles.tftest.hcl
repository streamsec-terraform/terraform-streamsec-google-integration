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

run "stopped_vm_toggles_are_accepted" {
  command = plan

  variables {
    scan_stopped_vms    = "True"
    stopped_vm_scan_day = "Saturday"
  }
}

run "kubernetes_volumes_must_be_a_boolean_string" {
  command = plan

  variables {
    scan_kubernetes_volumes = "yes"
  }

  expect_failures = [var.scan_kubernetes_volumes]
}

run "stopped_vm_scan_day_must_be_a_weekday" {
  command = plan

  variables {
    stopped_vm_scan_day = "sat"
  }

  expect_failures = [var.stopped_vm_scan_day]
}
