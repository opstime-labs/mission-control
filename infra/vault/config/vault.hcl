# Vault server config for the homelab mini PC (single node).
# TLS is mandatory: the CI token and the files to sign travel over the LAN.
ui            = true
disable_mlock = true   # recommended with raft storage; IPC_LOCK is not in the 2.x image anyway
api_addr      = "https://vault.homelab.local:8200"
cluster_addr  = "https://127.0.0.1:8201"

storage "raft" {
  path    = "/vault/file"
  node_id = "homelab-node1"
}

listener "tcp" {
  address         = "0.0.0.0:8200"
  tls_cert_file   = "/vault/tls/vault.crt"
  tls_key_file    = "/vault/tls/vault.key"
  tls_min_version = "tls12"
}
