# netscan Postgres: weekly restore verification and hourly backup watchdog.
#
# Both run the netscan-postgres image as UID 999 against the NFS backup repo.
# These are Jobs, so there are no liveness/readiness probes; each is bounded by
# activeDeadlineSeconds instead (a hung job is killed, and Forbid plus the
# deadline prevent pile-ups).
#
# Scripts live in the image at /opt/netscan. They write status files
# (verify.json, watchdog-*.last) under /backup-repo/status, so the repo mount
# is read-write.

# --- netscan-verify: Saturday 05:00 ---------------------------------------------
# Restores the latest backup into a throwaway PGDATA, starts postgres on port
# 5433 (socket only) and sanity-checks the data.

resource "kubernetes_cron_job_v1" "netscan_verify" {
  metadata {
    name      = "netscan-verify"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = merge(local.netscan_labels, { app = "netscan-verify" })
  }

  spec {
    schedule                      = "0 5 * * 6"
    timezone                      = "America/New_York"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = merge(local.netscan_labels, { app = "netscan-verify" })
      }

      spec {
        backoff_limit           = 1
        active_deadline_seconds = 3600

        template {
          metadata {
            labels = merge(local.netscan_labels, { app = "netscan-verify" })
          }

          spec {
            restart_policy                  = "Never"
            automount_service_account_token = false
            enable_service_links            = false

            security_context {
              run_as_user     = 999
              run_as_group    = 999
              run_as_non_root = true
              fs_group        = 999

              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            container {
              name  = "verify"
              image = local.netscan_postgres_image
              # tini as PID 1: forwards SIGTERM at the deadline and reaps the
              # restored postmaster and pgBackRest workers.
              command = ["/usr/bin/tini", "--", "/opt/netscan/verify-restore.sh"]

              env {
                name  = "TZ"
                value = "America/New_York"
              }
              # Work dir (restored PGDATA + socket) goes on the 10Gi emptyDir.
              env {
                name  = "VERIFY_TMP_BASE"
                value = "/work"
              }
              env {
                name  = "VERIFY_REQUIRE_SCANS"
                value = "true"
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
                requests = { cpu = "250m", memory = "512Mi", "ephemeral-storage" = "11Gi" }
                limits   = { cpu = "2", memory = "2Gi" }
              }

              security_context {
                allow_privilege_escalation = false
                read_only_root_filesystem  = true

                capabilities {
                  drop = ["ALL"]
                }
              }

              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
              volume_mount {
                name       = "tmp"
                mount_path = "/tmp"
              }
              volume_mount {
                name       = "run"
                mount_path = "/var/run/postgresql"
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
                name       = "pgbackrest-log"
                mount_path = "/var/log/pgbackrest"
              }
              volume_mount {
                name       = "backup-repo"
                mount_path = "/backup-repo"
              }
            }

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

            # Temporary PGDATA for the restore.
            volume {
              name = "work"
              empty_dir {
                size_limit = "10Gi"
              }
            }

            volume {
              name = "shm"
              empty_dir {
                medium     = "Memory"
                size_limit = "128Mi"
              }
            }

            volume {
              name = "pgbackrest-spool"
              empty_dir {
                size_limit = "1Gi"
              }
            }

            dynamic "volume" {
              for_each = toset(["tmp", "run", "pgbackrest-lock"])
              content {
                name = volume.value
                empty_dir {
                  size_limit = "64Mi"
                }
              }
            }

            volume {
              name = "pgbackrest-log"
              empty_dir {
                size_limit = "256Mi"
              }
            }
          }
        }
      }
    }
  }
}

# --- netscan-watchdog: hourly at :15 ---------------------------------------------
# Reads backup ages straight from the repo (independent of the backup agent),
# checks the latest verification result, and queries the DB for archiver and
# pg_wal health. Alerts go to Telegram, deduplicated via status files.

resource "kubernetes_cron_job_v1" "netscan_watchdog" {
  metadata {
    name      = "netscan-watchdog"
    namespace = kubernetes_namespace.netscan.metadata[0].name
    labels    = merge(local.netscan_labels, { app = "netscan-watchdog" })
  }

  spec {
    schedule                      = "15 * * * *"
    timezone                      = "America/New_York"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = merge(local.netscan_labels, { app = "netscan-watchdog" })
      }

      spec {
        backoff_limit           = 0
        active_deadline_seconds = 300

        template {
          metadata {
            labels = merge(local.netscan_labels, { app = "netscan-watchdog" })
          }

          spec {
            restart_policy                  = "Never"
            automount_service_account_token = false
            enable_service_links            = false

            security_context {
              run_as_user     = 999
              run_as_group    = 999
              run_as_non_root = true
              fs_group        = 999

              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            container {
              name    = "watchdog"
              image   = local.netscan_postgres_image
              command = ["/usr/bin/tini", "--", "/opt/netscan/watchdog.sh"]

              env {
                name  = "TZ"
                value = "America/New_York"
              }
              env {
                name  = "PGHOST"
                value = "netscan-postgres"
              }
              env {
                name  = "PGPORT"
                value = "5432"
              }
              env {
                name  = "PGUSER"
                value = "netscan_backup"
              }
              env {
                name  = "PGBACKUP_USER"
                value = "netscan_backup"
              }
              # watchdog.sh reads PGPASSWORD_BACKUP (not PGPASSWORD).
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
                name = "PGBACKREST_REPO1_CIPHER_PASS"
                value_from {
                  secret_key_ref {
                    name = kubernetes_secret.netscan_backup.metadata[0].name
                    key  = "cipher-pass"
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
                limits   = { cpu = "200m", memory = "128Mi" }
              }

              security_context {
                allow_privilege_escalation = false
                read_only_root_filesystem  = true

                capabilities {
                  drop = ["ALL"]
                }
              }

              volume_mount {
                name       = "tmp"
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
                name       = "pgbackrest-log"
                mount_path = "/var/log/pgbackrest"
              }
              volume_mount {
                name       = "backup-repo"
                mount_path = "/backup-repo"
              }
            }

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

            dynamic "volume" {
              for_each = toset(["tmp", "pgbackrest-spool", "pgbackrest-lock", "pgbackrest-log"])
              content {
                name = volume.value
                empty_dir {
                  size_limit = "64Mi"
                }
              }
            }
          }
        }
      }
    }
  }
}
