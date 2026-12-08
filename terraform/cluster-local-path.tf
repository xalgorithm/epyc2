# local-path-provisioner (rancher/local-path-provisioner v0.0.38) and node
# placement labels for netscan. The StorageClass is NOT the default
# (nfs-storage remains default). Data lives in /var/lib/local-path-provisioner
# on the node and the reclaim policy is Retain.

locals {
  netscan_labels = {
    environment  = "home"
    project      = "netscan"
    "managed-by" = "terraform"
  }

  local_path_docs = [
    for d in split("\n---\n", file("${path.module}/../configs/local-path/local-path-storage-v0.0.38.yaml")) :
    yamldecode(d) if trimspace(d) != ""
  ]

  local_path_namespace_key = "Namespace/local-path-storage"

  local_path_manifests = {
    for m in local.local_path_docs :
    "${m.kind}/${m.metadata.name}" => merge(m, {
      metadata = merge(m.metadata, {
        labels = merge(try(m.metadata.labels, {}), local.netscan_labels)
      })
    })
  }
}

# The namespace first, so namespaced objects never race its creation.
resource "kubernetes_manifest" "local_path_namespace" {
  manifest = local.local_path_manifests[local.local_path_namespace_key]
}

resource "kubernetes_manifest" "local_path" {
  for_each = {
    for k, m in local.local_path_manifests : k => m if k != local.local_path_namespace_key
  }

  manifest   = each.value
  depends_on = [kubernetes_manifest.local_path_namespace]
}

resource "kubernetes_labels" "netscan_db" {
  api_version   = "v1"
  kind          = "Node"
  field_manager = "terraform-netscan"
  force         = false

  metadata {
    name = "prime"
  }

  labels = {
    "netscan.home/db" = "true"
  }
}

resource "kubernetes_labels" "netscan_scanner" {
  api_version   = "v1"
  kind          = "Node"
  field_manager = "terraform-netscan"
  force         = false

  metadata {
    name = "wheeljack"
  }

  labels = {
    "netscan.home/scanner" = "true"
  }
}
