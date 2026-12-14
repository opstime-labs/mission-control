# Policy for the GitLab CI job that signs the release tarball.
# It may ask Vault to SIGN with the release-blob key. Nothing else:
# no reading or exporting keys, no rotation, no other key, no secrets.
path "transit/sign/release-blob" {
  capabilities = ["update"]
}
