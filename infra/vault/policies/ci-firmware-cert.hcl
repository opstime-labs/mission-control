# Policy for the GitLab CI job that signs firmware with a short-lived certificate (MCO-97).
# It may send a certificate request to ONE role, which fixes the name, the purpose and the lifetime.
# Not "issue": then Vault would create the private key and send it over the network.
path "pki-firmware/sign/firmware-release" {
  capabilities = ["update"]
}
