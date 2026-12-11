# netscan application tier: scanner Deployment (hostNetwork on wheeljack), web
# Deployment + Service, TLS Ingress, web NetworkPolicy and the app Secret.
# The namespace, labels, DB/Telegram secrets and the Postgres NetworkPolicy are
# in database-netscan-postgres.tf.
#
# Setup and go-live: docs/netscan/opnsense-setup.md, docs/netscan/go-live.md
#
# NOTE: the flannel CNI does not enforce NetworkPolicy; the web policy below is
# written for when an enforcing CNI is installed.

locals {
  netscan_scanner_image = "${var.registry_node_ip}:${var.registry_node_port}/netscan-scanner:${var.netscan_version}"
  netscan_web_image     = "${var.registry_node_ip}:${var.registry_node_port}/netscan-web:${var.netscan_version}"

  netscan_scanner_labels = merge(local.netscan_labels, { app = "netscan-scanner" })
  netscan_web_labels     = merge(local.netscan_labels, { app = "netscan-web" })
}

# --- App secret (OPNsense API credentials, NVD key, initial admin password) ----

resource "kubernetes_secret" "netscan_app" {
  metadata {
    name      = "netscan-app"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_labels
  }

  data = {
    "opnsense-key"           = var.netscan_opnsense_key
    "opnsense-secret"        = var.netscan_opnsense_secret
    "nvd-api-key"            = var.netscan_nvd_api_key
    "admin-initial-password" = var.netscan_admin_initial_password
  }

  type = "Opaque"
}

# --- Scanner -------------------------------------------------------------------
# Runs on wheeljack (label netscan.home/scanner=true) in the host network so it
# can ARP/nmap the LAN. Strategy Recreate: the scanner holds a Postgres advisory
# lock, so two instances must never overlap. Migrations run at startup as
# netscan_owner.

resource "kubernetes_deployment" "netscan_scanner" {
  metadata {
    name      = "netscan-scanner"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_scanner_labels
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = { app = "netscan-scanner" }
    }

    template {
      metadata {
        labels = local.netscan_scanner_labels
        # hostNetwork pod: the pod IP is the node IP, so the kubernetes-pods
        # job scrapes <wheeljack IP>:9464, where METRICS_ADDR binds.
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9464"
        }
      }

      spec {
        node_selector = { "netscan.home/scanner" = "true" }

        host_network                     = true
        dns_policy                       = "ClusterFirstWithHostNet"
        automount_service_account_token  = false
        enable_service_links             = false
        termination_grace_period_seconds = 60

        container {
          name  = "scanner"
          image = local.netscan_scanner_image

          # File caps on nmap (cap_net_raw,cap_net_admin+eip) need
          # allowPrivilegeEscalation=true to take effect; the added caps must
          # match the image's setcap exactly.
          security_context {
            run_as_user                = 10001
            run_as_non_root            = true
            allow_privilege_escalation = true
            read_only_root_filesystem  = true

            capabilities {
              drop = ["ALL"]
              add  = ["NET_RAW", "NET_ADMIN"]
            }

            seccomp_profile {
              type = "RuntimeDefault"
            }
          }

          env {
            name  = "NETSCAN_NETWORKS"
            value = var.netscan_networks
          }
          env {
            name  = "OPNSENSE_URL"
            value = var.netscan_opnsense_url
          }
          # Only when set. OPNSENSE_CERT_SHA256 is deliberately never set: the
          # OPNsense GUI uses an auto-renewing Let's Encrypt cert verified via
          # webpki, so there is nothing to pin.
          dynamic "env" {
            for_each = var.netscan_opnsense_connect_addr != "" ? [var.netscan_opnsense_connect_addr] : []
            content {
              name  = "OPNSENSE_CONNECT_ADDR"
              value = env.value
            }
          }
          env {
            name  = "LOCAL_INTERFACE"
            value = var.netscan_local_interface
          }
          env {
            name  = "DEEP_EXCLUDE"
            value = var.netscan_deep_exclude
          }
          env {
            name  = "TZ_NAME"
            value = "America/New_York"
          }
          env {
            name  = "BASE_URL"
            value = "https://netscan.home"
          }
          # HOST_IP must be defined before METRICS_ADDR references it.
          env {
            name = "HOST_IP"
            value_from {
              field_ref {
                field_path = "status.hostIP"
              }
            }
          }
          env {
            name  = "METRICS_ADDR"
            value = "$(HOST_IP):9464"
          }
          env {
            name = "DATABASE_URL"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_db.metadata[0].name
                key  = "owner-url"
              }
            }
          }
          env {
            name = "OPNSENSE_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_app.metadata[0].name
                key  = "opnsense-key"
              }
            }
          }
          env {
            name = "OPNSENSE_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_app.metadata[0].name
                key  = "opnsense-secret"
              }
            }
          }
          env {
            name = "TELEGRAM_BOT_TOKEN"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_telegram.metadata[0].name
                key  = "bot-token"
              }
            }
          }
          env {
            name = "TELEGRAM_CHAT_ID"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_telegram.metadata[0].name
                key  = "chat-id"
              }
            }
          }
          # Optional: an empty key means no NVD key (lower rate limit).
          dynamic "env" {
            for_each = var.netscan_nvd_api_key != "" ? [1] : []
            content {
              name = "NVD_API_KEY"
              value_from {
                secret_key_ref {
                  name = kubernetes_secret.netscan_app.metadata[0].name
                  key  = "nvd-api-key"
                }
              }
            }
          }

          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }

          # Memory sized for the first-night NVD full sync, which parses
          # 2000-CVE pages as serde_json::Value and overlaps the deep batch
          # (the nmap child shares this limit).
          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { cpu = "1", memory = "1Gi" }
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = "9464"
            }
            initial_delay_seconds = 120
            period_seconds        = 60
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          readiness_probe {
            http_get {
              path = "/metrics"
              port = "9464"
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
        }

        volume {
          name = "tmp"
          empty_dir {
            size_limit = "1Gi"
          }
        }
      }
    }
  }

  depends_on = [kubernetes_stateful_set.netscan_postgres]
}

# --- Web -----------------------------------------------------------------------

resource "kubernetes_deployment" "netscan_web" {
  metadata {
    name      = "netscan-web"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_web_labels
  }

  spec {
    replicas = 2

    selector {
      match_labels = { app = "netscan-web" }
    }

    template {
      metadata {
        labels = local.netscan_web_labels
      }

      spec {
        automount_service_account_token = false
        enable_service_links            = false

        container {
          name  = "web"
          image = local.netscan_web_image

          port {
            name           = "http"
            container_port = 8080
            protocol       = "TCP"
          }

          security_context {
            run_as_user                = 65532
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true

            capabilities {
              drop = ["ALL"]
            }

            seccomp_profile {
              type = "RuntimeDefault"
            }
          }

          env {
            name = "DATABASE_URL"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_db.metadata[0].name
                key  = "web-url"
              }
            }
          }
          env {
            name = "ADMIN_INITIAL_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_app.metadata[0].name
                key  = "admin-initial-password"
              }
            }
          }
          env {
            name  = "COOKIE_SECURE"
            value = "true"
          }
          env {
            name  = "WEB_ADDR"
            value = "0.0.0.0:8080"
          }

          resources {
            requests = { cpu = "50m", memory = "64Mi" }
            limits   = { cpu = "500m", memory = "256Mi" }
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            initial_delay_seconds = 10
            period_seconds        = 20
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          readiness_probe {
            http_get {
              path = "/readyz"
              port = "http"
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 3
          }
        }
      }
    }
  }

  depends_on = [kubernetes_stateful_set.netscan_postgres]
}

resource "kubernetes_service" "netscan_web" {
  metadata {
    name      = "netscan-web"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_web_labels
  }

  spec {
    type     = "ClusterIP"
    selector = { app = "netscan-web" }

    port {
      name        = "http"
      port        = 80
      target_port = "http"
      protocol    = "TCP"
    }
  }
}

# --- Ingress (TLS from the home-ca ClusterIssuer) --------------------------------

resource "kubernetes_ingress_v1" "netscan" {
  metadata {
    name      = "netscan"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_labels
    annotations = {
      "cert-manager.io/cluster-issuer"               = "home-ca"
      "nginx.ingress.kubernetes.io/ssl-redirect"     = "true"
      "nginx.ingress.kubernetes.io/backend-protocol" = "HTTP"
    }
  }

  spec {
    ingress_class_name = "nginx"

    tls {
      hosts       = ["netscan.home"]
      secret_name = "netscan-tls"
    }

    rule {
      host = "netscan.home"

      http {
        path {
          path      = "/"
          path_type = "Prefix"

          backend {
            service {
              name = kubernetes_service.netscan_web.metadata[0].name
              port {
                number = 80
              }
            }
          }
        }
      }
    }
  }

  depends_on = [helm_release.ingress_nginx]
}

# --- NetworkPolicy for web -------------------------------------------------------
# Not enforced on flannel (see header); written for a future enforcing CNI.

resource "kubernetes_network_policy" "netscan_web" {
  metadata {
    name      = "netscan-web"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_labels
  }

  spec {
    pod_selector {
      match_labels = { app = "netscan-web" }
    }

    policy_types = ["Ingress", "Egress"]

    ingress {
      ports {
        port     = "8080"
        protocol = "TCP"
      }

      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "ingress-nginx" }
        }
      }
    }

    egress {
      ports {
        port     = "5432"
        protocol = "TCP"
      }

      to {
        pod_selector {
          match_labels = { app = "netscan-postgres" }
        }
      }
    }

    egress {
      ports {
        port     = "53"
        protocol = "UDP"
      }
      ports {
        port     = "53"
        protocol = "TCP"
      }

      to {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "kube-system" }
        }
        pod_selector {
          match_labels = { "k8s-app" = "kube-dns" }
        }
      }
    }
  }
}
