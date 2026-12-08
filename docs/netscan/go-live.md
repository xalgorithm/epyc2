# netscan go-live checklist

Run after `terraform apply` of `applications-netscan.tf`. Record each result in
the slot after the item.

- [ ] `kubectl --context energon -n netscan get pods` shows everything Ready.
  Result:
- [ ] Scanner logs show the migration to version 2, then a completed light run
  with `hosts_seen > 0` within 5 minutes.
  Result:
- [ ] Vincent receives the Telegram baseline summary.
  Result:
- [ ] `https://netscan.home` (client with `/etc/hosts` entry and `home-ca`
  installed) shows a trusted certificate; first login forces a password change;
  the dashboard lists devices.
  Result:
- [ ] The Prometheus target for the scanner is up (job `kubernetes-pods`,
  `<wheeljack IP>:9464`).
  Result:
- [ ] After the first night, `scan_runs` has a completed deep run and an NVD
  sync.
  Result:
- [ ] Restore drill re-run with `VERIFY_REQUIRE_SCANS=true` (the default) now
  that scan data exists. Expected: `ok:true`. See `restore.md` for how to
  trigger the verification job.
  Result:
