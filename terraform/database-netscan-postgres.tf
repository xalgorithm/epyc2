# netscan Postgres: namespace, secrets, pgBackRest config, StatefulSet with
# backup-agent and pgbackrest_exporter sidecars, Service and NetworkPolicy.
#
# Data lives on local-path (node prime, label netscan.home/db=true). Only
# backups go to NFS: 192.168.0.7:/data/kubernetes/backups/netscan-postgres,
# which must exist, owned 999:999, mode 0700, before the pod starts.
# WAL is archived continuously by pgBackRest (archive-async, queue capped at
# 4GiB so an NFS outage never fills the data disk).
#
# Restore procedures: docs/netscan/restore.md

locals {
  netscan_namespace = "netscan"

  netscan_postgres_image    = "${var.registry_node_ip}:${var.registry_node_port}/netscan-postgres:${var.netscan_postgres_image_tag}"
  netscan_pgbr_exporter_img = "woblerr/pgbackrest_exporter:v0.25.0@sha256:6d8182f96020d8713caa365b743d3a39e1639ac759920aa5a2ee23bffc4f479d"
  netscan_busybox_image     = "busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"

  netscan_postgres_labels = merge(local.netscan_labels, { app = "netscan-postgres" })

  netscan_db_host = "netscan-postgres.${local.netscan_namespace}.svc"
  netscan_pgdata  = "/var/lib/postgresql/data/pgdata"

  # Same [global] settings as docker/postgres/test/pgbackrest.conf in netscan2,
  # except pg1-path: it is intentionally .../data/pgdata here (PGDATA is a
  # subdirectory of the PVC mount), not /var/lib/postgresql/data as in the test.
  # The cipher passphrase is never in this file: it comes only from
  # PGBACKREST_REPO1_CIPHER_PASS.
  netscan_pgbackrest_conf = <<-EOT
    [global]
    repo1-path=/backup-repo/pgbackrest
    repo1-retention-full=4
    repo1-cipher-type=aes-256-cbc
    archive-async=y
    spool-path=/var/spool/pgbackrest
    archive-push-queue-max=4GiB
    process-max=2
    start-fast=y
    log-level-console=info

    [netscan]
    pg1-path=${local.netscan_pgdata}
    pg1-socket-path=/var/run/postgresql
  EOT
}

# --- Namespace ----------------------------------------------------------------

resource "kubernetes_namespace" "netscan" {
  metadata {
    name   = local.netscan_namespace
    labels = merge(local.netscan_labels, { name = local.netscan_namespace })
  }
}

# --- Secrets -------------------------------------------------------------------

resource "kubernetes_secret" "netscan_db" {
  metadata {
    name      = "netscan-db"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_labels
  }

  # In-cluster only; the NetworkPolicy restricts who can reach 5432.
  data = {
    "superuser-password" = var.netscan_db_superuser_password
    "owner-password"     = var.netscan_db_owner_password
    "web-password"       = var.netscan_db_web_password
    "backup-password"    = var.netscan_db_backup_password
    "owner-url"          = "postgres://netscan_owner:${urlencode(var.netscan_db_owner_password)}@${local.netscan_db_host}:5432/netscan?sslmode=disable"
    "web-url"            = "postgres://netscan_web:${urlencode(var.netscan_db_web_password)}@${local.netscan_db_host}:5432/netscan?sslmode=disable"
  }

  type = "Opaque"
}

resource "kubernetes_secret" "netscan_backup" {
  metadata {
    name      = "netscan-backup"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_labels
  }

  data = {
    "cipher-pass" = var.netscan_pgbackrest_cipher_pass
  }

  type = "Opaque"
}

resource "kubernetes_secret" "netscan_telegram" {
  metadata {
    name      = "netscan-telegram"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_labels
  }

  data = {
    "bot-token" = var.netscan_telegram_bot_token
    "chat-id"   = var.netscan_telegram_chat_id
  }

  type = "Opaque"
}

# --- pgBackRest config ---------------------------------------------------------

resource "kubernetes_config_map" "pgbackrest_conf" {
  metadata {
    name      = "pgbackrest-conf"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_labels
  }

  data = {
    "pgbackrest.conf" = local.netscan_pgbackrest_conf
  }
}

# --- Service -------------------------------------------------------------------

resource "kubernetes_service" "netscan_postgres" {
  metadata {
    name      = "netscan-postgres"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_postgres_labels
  }

  spec {
    type     = "ClusterIP"
    selector = { app = "netscan-postgres" }

    port {
      name        = "postgres"
      port        = 5432
      target_port = "postgres"
      protocol    = "TCP"
    }
  }
}

# --- StatefulSet ---------------------------------------------------------------

resource "kubernetes_stateful_set" "netscan_postgres" {
  metadata {
    name      = "netscan-postgres"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_postgres_labels
  }

  spec {
    replicas     = 1
    service_name = kubernetes_service.netscan_postgres.metadata[0].name

    selector {
      match_labels = { app = "netscan-postgres" }
    }

    update_strategy {
      type = "RollingUpdate"
    }

    template {
      metadata {
        labels = local.netscan_postgres_labels
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9854"
          "prometheus.io/path"   = "/metrics"
          # Roll the pod when the pgBackRest config changes.
          "netscan.home/pgbackrest-conf-sha" = sha256(local.netscan_pgbackrest_conf)
        }
      }

      spec {
        node_selector = { "netscan.home/db" = "true" }

        # Give postgres time for a fast shutdown (see pre_stop below).
        termination_grace_period_seconds = 90
        enable_service_links             = false

        security_context {
          run_as_user            = 999
          run_as_group           = 999
          run_as_non_root        = true
          fs_group               = 999
          fs_group_change_policy = "OnRootMismatch"
          # The exporter image keeps its binary in /etc/pgbackrest (0750,
          # group 2001); this group lets UID 999 execute it.
          supplemental_groups = [2001]

          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        # local-path volumes are hostPath-backed, so kubelet does not apply
        # fsGroup; chown only the mount root (non-recursive, so CHOWN alone is
        # enough). The entrypoint then creates PGDATA (0700) as 999.
        init_container {
          name    = "fix-perms"
          image   = local.netscan_busybox_image
          command = ["chown", "999:999", "/var/lib/postgresql/data"]

          security_context {
            run_as_user                = 0
            run_as_group               = 0
            run_as_non_root            = false
            allow_privilege_escalation = false
            read_only_root_filesystem  = true

            capabilities {
              drop = ["ALL"]
              add  = ["CHOWN"]
            }
          }

          resources {
            requests = { cpu = "10m", memory = "8Mi" }
            limits   = { cpu = "50m", memory = "32Mi" }
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/lib/postgresql/data"
          }
        }

        # --- postgres -----------------------------------------------------------
        container {
          name  = "postgres"
          image = local.netscan_postgres_image

          # ENTRYPOINT is tini -- docker-entrypoint.sh; these replace CMD.
          args = [
            "postgres",
            "-c", "archive_mode=on",
            "-c", "archive_command=pgbackrest --stanza=netscan archive-push %p",
            "-c", "wal_level=replica",
            "-c", "max_wal_size=1GB",
            # Archive at least every 5 min so a quiet DB still has a bounded RPO.
            "-c", "archive_timeout=300",
          ]

          port {
            name           = "postgres"
            container_port = 5432
            protocol       = "TCP"
          }

          env {
            name  = "PGDATA"
            value = local.netscan_pgdata
          }
          env {
            name  = "POSTGRES_DB"
            value = "netscan"
          }
          env {
            name  = "TZ"
            value = "America/New_York"
          }
          env {
            name = "POSTGRES_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_db.metadata[0].name
                key  = "superuser-password"
              }
            }
          }
          env {
            name = "NETSCAN_OWNER_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_db.metadata[0].name
                key  = "owner-password"
              }
            }
          }
          env {
            name = "NETSCAN_WEB_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_db.metadata[0].name
                key  = "web-password"
              }
            }
          }
          env {
            name = "NETSCAN_BACKUP_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_db.metadata[0].name
                key  = "backup-password"
              }
            }
          }
          # archive_command runs pgbackrest inside this container.
          env {
            name = "PGBACKREST_REPO1_CIPHER_PASS"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_backup.metadata[0].name
                key  = "cipher-pass"
              }
            }
          }

          resources {
            requests = { cpu = "250m", memory = "512Mi" }
            limits   = { cpu = "2", memory = "2Gi" }
          }

          # Long crash recovery must not be killed by liveness.
          startup_probe {
            exec {
              command = ["pg_isready", "-U", "netscan_owner", "-d", "netscan"]
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 60
          }

          # TCP, so the init-phase temporary server (socket only) is not
          # reported ready.
          readiness_probe {
            exec {
              command = ["pg_isready", "-h", "127.0.0.1", "-U", "netscan_owner", "-d", "netscan"]
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 3
          }

          liveness_probe {
            exec {
              command = ["pg_isready", "-U", "netscan_owner", "-d", "netscan"]
            }
            period_seconds    = 30
            timeout_seconds   = 5
            failure_threshold = 6
          }

          # Kubernetes sends SIGTERM (smart shutdown, waits for clients);
          # ask for a fast shutdown instead so the grace period is not hit.
          lifecycle {
            pre_stop {
              exec {
                command = ["/bin/sh", "-c", "pg_ctl -D \"$PGDATA\" -m fast -w -t 60 stop"]
              }
            }
          }

          security_context {
            run_as_user                = 999
            run_as_group               = 999
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true

            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/lib/postgresql/data"
          }
          volume_mount {
            name       = "run"
            mount_path = "/var/run/postgresql"
          }
          volume_mount {
            name       = "tmp-postgres"
            mount_path = "/tmp"
          }
          volume_mount {
            name       = "shm"
            mount_path = "/dev/shm"
          }
          volume_mount {
            name       = "pgbackrest-conf"
            mount_path = "/etc/pgbackrest"
            read_only  = true
          }
          volume_mount {
            name       = "pgbackrest-spool"
            mount_path = "/var/spool/pgbackrest"
          }
          volume_mount {
            name       = "pgbackrest-lock"
            mount_path = "/tmp/pgbackrest"
          }
          volume_mount {
            name       = "pgbackrest-log-postgres"
            mount_path = "/var/log/pgbackrest"
          }
          # archive-push (async) writes WAL to the repo from this container.
          volume_mount {
            name       = "backup-repo"
            mount_path = "/backup-repo"
          }
        }

        # --- backup-agent -------------------------------------------------------
        # Scheduled pgBackRest full/diff and pg_dump via supercronic. The image
        # has no backup-agent.sh wrapper; supercronic runs the baked crontab
        # (schedule in America/New_York via TZ).
        container {
          name    = "backup-agent"
          image   = local.netscan_postgres_image
          command = ["/usr/local/bin/supercronic", "/opt/netscan/crontab.tmpl"]

          env {
            name  = "TZ"
            value = "America/New_York"
          }
          env {
            name  = "PGDATA"
            value = local.netscan_pgdata
          }
          env {
            name  = "PGHOST"
            value = "127.0.0.1"
          }
          env {
            name  = "PGPORT"
            value = "5432"
          }
          env {
            name = "PGBACKREST_REPO1_CIPHER_PASS"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_backup.metadata[0].name
                key  = "cipher-pass"
              }
            }
          }
          env {
            name = "PGPASSWORD_BACKUP"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_db.metadata[0].name
                key  = "backup-password"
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

          resources {
            requests = { cpu = "20m", memory = "32Mi" }
            limits   = { cpu = "200m", memory = "256Mi" }
          }

          readiness_probe {
            exec {
              command = ["pgrep", "supercronic"]
            }
            period_seconds    = 30
            timeout_seconds   = 5
            failure_threshold = 3
          }

          liveness_probe {
            exec {
              command = ["pgrep", "supercronic"]
            }
            initial_delay_seconds = 10
            period_seconds        = 60
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          security_context {
            run_as_user                = 999
            run_as_group               = 999
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true

            capabilities {
              drop = ["ALL"]
            }
          }

          # pgBackRest reads PGDATA (pg1-path) and talks to postgres over the
          # shared socket directory.
          volume_mount {
            name       = "data"
            mount_path = "/var/lib/postgresql/data"
          }
          volume_mount {
            name       = "run"
            mount_path = "/var/run/postgresql"
          }
          volume_mount {
            name       = "tmp-backup-agent"
            mount_path = "/tmp"
          }
          volume_mount {
            name       = "pgbackrest-conf"
            mount_path = "/etc/pgbackrest"
            read_only  = true
          }
          volume_mount {
            name       = "pgbackrest-spool"
            mount_path = "/var/spool/pgbackrest"
          }
          volume_mount {
            name       = "pgbackrest-lock"
            mount_path = "/tmp/pgbackrest"
          }
          volume_mount {
            name       = "pgbackrest-log-backup-agent"
            mount_path = "/var/log/pgbackrest"
          }
          volume_mount {
            name       = "backup-repo"
            mount_path = "/backup-repo"
          }
        }

        # --- exporter -----------------------------------------------------------
        # pgbackrest_exporter runs `pgbackrest info` against the repo. Its
        # binary lives in /etc/pgbackrest, so the config is mounted elsewhere
        # and passed with --backrest.config. Running non-root, the image
        # entrypoint just execs the args.
        container {
          name  = "exporter"
          image = local.netscan_pgbr_exporter_img
          args = [
            "/etc/pgbackrest/pgbackrest_exporter",
            "--web.listen-address=:9854",
            "--web.telemetry-path=/metrics",
            "--collect.interval=300",
            "--backrest.config=/etc/pgbackrest-netscan/pgbackrest.conf",
            "--backrest.stanza-include=netscan",
          ]

          port {
            name           = "metrics"
            container_port = 9854
            protocol       = "TCP"
          }

          env {
            name  = "TZ"
            value = "America/New_York"
          }
          env {
            name = "PGBACKREST_REPO1_CIPHER_PASS"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.netscan_backup.metadata[0].name
                key  = "cipher-pass"
              }
            }
          }

          resources {
            requests = { cpu = "20m", memory = "32Mi" }
            limits   = { cpu = "200m", memory = "256Mi" }
          }

          readiness_probe {
            http_get {
              path = "/metrics"
              port = "metrics"
            }
            period_seconds    = 30
            timeout_seconds   = 10
            failure_threshold = 3
          }

          liveness_probe {
            http_get {
              path = "/metrics"
              port = "metrics"
            }
            initial_delay_seconds = 30
            period_seconds        = 60
            timeout_seconds       = 10
            failure_threshold     = 3
          }

          security_context {
            run_as_user                = 999
            run_as_group               = 999
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true

            capabilities {
              drop = ["ALL"]
            }
          }

          volume_mount {
            name       = "pgbackrest-conf"
            mount_path = "/etc/pgbackrest-netscan"
            read_only  = true
          }
          volume_mount {
            name       = "backup-repo"
            mount_path = "/backup-repo"
            read_only  = true
          }
          volume_mount {
            name       = "tmp-exporter"
            mount_path = "/tmp"
          }
          volume_mount {
            name       = "pgbackrest-log-exporter"
            mount_path = "/var/log/pgbackrest"
          }
        }

        # --- volumes ------------------------------------------------------------
        volume {
          name = "backup-repo"
          nfs {
            server = "192.168.0.7"
            path   = "/data/kubernetes/backups/netscan-postgres"
          }
        }

        volume {
          name = "pgbackrest-conf"
          config_map {
            name         = kubernetes_config_map.pgbackrest_conf.metadata[0].name
            default_mode = "0444"
          }
        }

        # Async archive queue, shared by postgres (archive-push) and the agent.
        volume {
          name = "pgbackrest-spool"
          empty_dir {
            size_limit = "5Gi"
          }
        }

        # Shared lock dir so pgBackRest commands in both containers see each
        # other's locks, as they would on a single host.
        volume {
          name = "pgbackrest-lock"
          empty_dir {
            size_limit = "16Mi"
          }
        }

        volume {
          name = "run"
          empty_dir {
            size_limit = "16Mi"
          }
        }

        volume {
          name = "shm"
          empty_dir {
            medium     = "Memory"
            size_limit = "128Mi"
          }
        }

        dynamic "volume" {
          for_each = toset(["tmp-postgres", "tmp-backup-agent", "tmp-exporter"])
          content {
            name = volume.value
            empty_dir {
              size_limit = "1Gi"
            }
          }
        }

        dynamic "volume" {
          for_each = toset(["pgbackrest-log-postgres", "pgbackrest-log-backup-agent", "pgbackrest-log-exporter"])
          content {
            name = volume.value
            empty_dir {
              size_limit = "256Mi"
            }
          }
        }
      }
    }

    volume_claim_template {
      metadata {
        name   = "data"
        labels = local.netscan_postgres_labels
      }

      spec {
        access_modes       = ["ReadWriteOnce"]
        storage_class_name = "local-path"

        resources {
          requests = {
            storage = "20Gi"
          }
        }
      }
    }
  }

  # `kubectl rollout restart` stamps this annotation; restarts are routine,
  # so Terraform should not revert it.
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],
    ]
  }
}

# --- NetworkPolicy -------------------------------------------------------------
# NOTE: energon runs flannel, which does NOT enforce NetworkPolicy. These
# policies document intent and take effect only once a policy-capable CNI
# (Calico, Cilium, or flannel+kube-router netpol) is installed. With such a
# CNI, traffic from the hostNetwork scanner on wheeljack to this pod on
# another node will likely arrive from wheeljack's pod-CIDR tunnel address
# (e.g. flannel.1 10.244.2.0), not 192.168.0.33, so the ipBlock below MUST
# be revisited when enforcement is turned on.

resource "kubernetes_network_policy" "netscan_postgres_ingress" {
  metadata {
    name      = "netscan-postgres-ingress"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = local.netscan_labels
  }

  spec {
    pod_selector {
      match_labels = { app = "netscan-postgres" }
    }

    policy_types = ["Ingress"]

    # Postgres: netscan app pods, plus the scanner (hostNetwork on wheeljack).
    ingress {
      ports {
        port     = "5432"
        protocol = "TCP"
      }

      from {
        pod_selector {
          match_expressions {
            key      = "app"
            operator = "In"
            values   = ["netscan-web", "netscan-verify", "netscan-watchdog"]
          }
        }
      }

      from {
        ip_block {
          cidr = "192.168.0.33/32"
        }
      }
    }

    # pgbackrest_exporter metrics: Prometheus in namespace monitoring.
    ingress {
      ports {
        port     = "9854"
        protocol = "TCP"
      }

      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "monitoring" }
        }
      }
    }
  }
}
