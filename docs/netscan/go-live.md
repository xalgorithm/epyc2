# netscan go-live checklist

Run after `terraform apply` of `applications-netscan.tf`. Record each result in
the slot after the item.

- [ ] `kubectl --context energon -n netscan get pods` shows everything Ready.
  Result:
- [ ] Scanner logs show the log line `database migrated` at version 8 (EXPECTED_SCHEMA=8), then a completed light run
  with `hosts_seen > 0` within 5 minutes.
  Result:
- [ ] `curl -s 192.168.0.33:9464/metrics | grep netscan_raw_socket_ok` shows 1,
  and scanner logs have no "RAW SOCKET PRIVILEGES MISSING".
  Result:
- [ ] The first light run logs `opnsense_ok=true` ("light run N completed: ...")
  and `netscan_opnsense_errors_total` stays 0.
  Result:
- [ ] Some devices show DHCP-lease hostnames (unless the DHCP server is Dnsmasq,
  which is unsupported).
  Result:
- [ ] Vincent receives the Telegram baseline summary.
  Result:
- [ ] `https://netscan.home` (client with `/etc/hosts` entry and `home-ca`
  installed) shows a trusted certificate; first login forces a password change;
  the dashboard lists devices.
  Result:
- [ ] The Prometheus target for the scanner is up (job `kubernetes-pods`,
  `192.168.0.33:9464`).
  Result:
- [ ] After the first night, `scan_runs` has a completed deep run and an NVD
  sync.
  Result:
- [ ] Restore drill re-run with `VERIFY_REQUIRE_SCANS=true` (the default) now
  that scan data exists. Expected: `ok:true`. See `restore.md` for how to
  trigger the verification job.
  Result:
- [ ] First night: watch scanner memory (`container_memory_working_set_bytes`
  for the netscan-scanner pod, or `kubectl top pod`) during the 02:30 deep batch
  and 03:30 NVD sync. OOMKilled restarts mean raise the memory limit.
  Result:
