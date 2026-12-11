# cert-manager and a local CA (home-ca) for netscan TLS.
# Chart v1.16.5: the newest cert-manager line that officially supports
# Kubernetes 1.28 (v1.16 lists 1.25-1.32; v1.17+ start at 1.29).
# Phase 1 applies helm_release.cert_manager so the CRDs exist; phase 2 applies
# the three issuer resources, which are CRD-backed kubernetes_manifest objects.

resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = "v1.16.5"
  namespace        = "cert-manager"
  create_namespace = true

  values = [yamlencode({
    crds = {
      enabled = true
    }
    global = {
      commonLabels = local.netscan_labels
    }
    resources = {
      requests = { cpu = "10m", memory = "32Mi" }
      limits   = { cpu = "100m", memory = "256Mi" }
    }
    webhook = {
      resources = {
        requests = { cpu = "10m", memory = "32Mi" }
        limits   = { cpu = "100m", memory = "128Mi" }
      }
    }
    cainjector = {
      resources = {
        requests = { cpu = "10m", memory = "64Mi" }
        limits   = { cpu = "100m", memory = "256Mi" }
      }
    }
  })]
}

resource "kubernetes_manifest" "selfsigned_bootstrap_issuer" {
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "ClusterIssuer"
    metadata = {
      name   = "selfsigned-bootstrap"
      labels = local.netscan_labels
    }
    spec = {
      selfSigned = {}
    }
  }

  depends_on = [helm_release.cert_manager]
}

resource "kubernetes_manifest" "home_root_ca" {
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "home-root-ca"
      namespace = "cert-manager"
      labels    = local.netscan_labels
    }
    spec = {
      isCA       = true
      commonName = "Home Root CA"
      duration   = "87600h"
      secretName = "home-root-ca"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      issuerRef = {
        name  = "selfsigned-bootstrap"
        kind  = "ClusterIssuer"
        group = "cert-manager.io"
      }
    }
  }

  depends_on = [kubernetes_manifest.selfsigned_bootstrap_issuer]
}

resource "kubernetes_manifest" "home_ca_issuer" {
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "ClusterIssuer"
    metadata = {
      name   = "home-ca"
      labels = local.netscan_labels
    }
    spec = {
      ca = {
        secretName = "home-root-ca"
      }
    }
  }

  depends_on = [kubernetes_manifest.home_root_ca]
}
