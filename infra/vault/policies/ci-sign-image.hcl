# Policy for the GitLab CI job that signs the container image with cosign (hashivault:// KMS).
# Minimal set, taken from the Vault audit log of a real `cosign sign`:
#   read   keys/cosign            cosign fetches the PUBLIC key to build the signer
#   update sign/cosign/sha2-256   cosign sends the SHA-256 of the payload, Vault signs it
# Not granted: export, rotate, config, other keys, verify, hmac.
path "transit/keys/cosign" {
  capabilities = ["read"]
}
path "transit/sign/cosign/sha2-256" {
  capabilities = ["update"]
}
