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
# here; modules/volume-scanner's tests check the image it builds.
run "a_release_tag_is_accepted" {
  command = plan

  variables {
    scanner_version = "v0.5.62"
  }
}

run "scanner_version_must_be_latest_or_a_release_tag" {
  command = plan

  variables {
    scanner_version = "v0.5.63-rc.1"
  }

  expect_failures = [var.scanner_version]
}
