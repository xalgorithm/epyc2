# netscan variables. Secret values live only in untracked, gitignored files
# (terraform.tfvars, netscan.auto.tfvars, netscan-generated.auto.tfvars).
# Never commit values for anything marked sensitive.
#
# Non-secret app settings (netscan_version, networks, OPNsense URL, local
# interface, deep-scan exclude) are at the end of this file.

# --- Postgres image -----------------------------------------------------------

variable "netscan_postgres_image_tag" {
  description = "Tag of the netscan-postgres image (postgres + pgBackRest + backup scripts) in the in-cluster registry"
  type        = string
  default     = "16.6-3"
}

# --- Database credentials -----------------------------------------------------

variable "netscan_db_superuser_password" {
  description = "Password for the postgres superuser (POSTGRES_PASSWORD; used by the entrypoint at first init and for TCP superuser login)"
  type        = string
  sensitive   = true
}

variable "netscan_db_owner_password" {
  description = "Password for netscan_owner (owns the netscan database; used by the scanner for migrations)"
  type        = string
  sensitive   = true
}

variable "netscan_db_web_password" {
  description = "Password for netscan_web (used by the web UI)"
  type        = string
  sensitive   = true
}

variable "netscan_db_backup_password" {
  description = "Password for netscan_backup (pg_monitor + pg_read_all_data; pg_dump and watchdog checks)"
  type        = string
  sensitive   = true
}

variable "netscan_pgbackrest_cipher_pass" {
  description = "pgBackRest repo1 encryption passphrase (aes-256-cbc). 64 or more random characters. Losing it makes every backup unreadable."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.netscan_pgbackrest_cipher_pass) >= 64
    error_message = "netscan_pgbackrest_cipher_pass must be at least 64 characters."
  }
}

# --- Alerts ------------------------------------------------------------------

variable "netscan_telegram_bot_token" {
  description = "Telegram bot token for netscan and backup alerts"
  type        = string
  sensitive   = true
}

variable "netscan_telegram_chat_id" {
  description = "Telegram chat id that receives netscan and backup alerts"
  type        = string
  sensitive   = true
}

# --- App secrets (consumed by the scanner/web deployment) ---------------------

variable "netscan_opnsense_key" {
  description = "OPNsense API key (read-only user) for DHCP/ARP lookups"
  type        = string
  sensitive   = true
}

variable "netscan_opnsense_secret" {
  description = "OPNsense API secret"
  type        = string
  sensitive   = true
}

variable "netscan_admin_initial_password" {
  description = "Initial password for the netscan web admin user"
  type        = string
  sensitive   = true
}

variable "netscan_nvd_api_key" {
  description = "Optional NVD API key for CVE lookups (empty disables the higher rate limit)"
  type        = string
  sensitive   = true
  default     = ""
}

# --- App settings (non-secret; consumed by applications-netscan.tf) -------------

variable "netscan_version" {
  description = "Tag of the netscan-scanner and netscan-web images in the in-cluster registry"
  type        = string
  default     = "0.1.4"
}

variable "netscan_networks" {
  description = "Scanner networks as comma-separated CIDR=mode pairs (mode: scan or inventory)"
  type        = string
  default     = "192.168.0.0/24=scan"
}

variable "netscan_local_interface" {
  description = "NIC on the scanner node used for local ARP/neighbour lookups (wheeljack)"
  type        = string
  default     = "eth0"
}

variable "netscan_deep_exclude" {
  description = "Comma-separated IPs excluded from the nightly deep scan (empty: none)"
  type        = string
  default     = ""
}

variable "netscan_opnsense_url" {
  description = "OPNsense API base URL. Must name a host (not an IP) when netscan_opnsense_connect_addr is set; its Let's Encrypt cert is verified normally, so there is no cert pin."
  type        = string
  default     = "https://home.xalg.im"
}

variable "netscan_opnsense_connect_addr" {
  description = "IP the scanner connects to for OPNsense while still verifying the cert for the URL host (empty: resolve the URL host normally)"
  type        = string
  default     = "192.168.0.1"
}
