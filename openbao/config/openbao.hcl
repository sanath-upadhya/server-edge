# The shared OpenBao's server configuration (openbao/docker-compose.yml mounts this folder as
# /openbao/config, and the image loads every .hcl file in it).
#
# A copy of the Hold'em app's infra/openbao/openbao.hcl, where this OpenBao was set up: the same
# Raft storage path and node_id, because the data in holdem_openbao-data was written with them.
# Don't change either.
#
# TLS is off because OpenBao is reached only on this machine: on 127.0.0.1:8200 (for an SSH tunnel)
# and on the Docker network `openbao`. Never publish port 8200 on 0.0.0.0.

storage "raft" {
  path    = "/openbao/file"
  node_id = "openbao-1"
}

listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = true
}

api_addr      = "http://openbao:8200"
cluster_addr  = "http://openbao:8201"
ui            = true
disable_mlock = true
