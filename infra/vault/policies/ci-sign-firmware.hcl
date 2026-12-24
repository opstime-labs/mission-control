# Policy for the GitLab CI job that signs the firmware image header (MCO-80).
# It may ask Vault to SIGN with the firmware key. Nothing else. Its own key, so a leaked or misused
# release-blob token cannot sign something the Raspberry Pi accepts as firmware.
path "transit/sign/firmware" {
  capabilities = ["update"]
}
