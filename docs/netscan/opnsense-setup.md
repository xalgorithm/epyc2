# netscan: OPNsense and DNS setup (manual)

Done once by hand before the first apply of `applications-netscan.tf`.

## 1. Read-only API user

In OPNsense: System > Access > Users, add user `netscan-ro`.

- Give it only these privileges:
  - Diagnostics: ARP Table
  - Diagnostics: NDP Table
  - Services: DHCP leases (use the Kea equivalent if Kea is the DHCP server)
- Open the user and create an API key (the key/secret file downloads once).

Put the key and secret in the untracked `terraform/netscan.auto.tfvars`
(never commit it):

```hcl
netscan_opnsense_key    = "<key>"
netscan_opnsense_secret = "<secret>"
```

## 2. No certificate pin

The OPNsense GUI uses an auto-renewing Let's Encrypt certificate for
`home.xalg.im`. The scanner calls `OPNSENSE_URL=https://home.xalg.im` and, via
`OPNSENSE_CONNECT_ADDR=192.168.0.1`, connects straight to the firewall IP while
still verifying the certificate for `home.xalg.im` against the public CA roots.
A pin would break on every renewal, so `OPNSENSE_CERT_SHA256` is not set.
Defaults live in `variables-netscan.tf` (`netscan_opnsense_url`,
`netscan_opnsense_connect_addr`); override in tfvars only if they change.

## 3. No firewall rules, no VLANs

There is a single flat LAN (`netscan_networks = "192.168.0.0/24=scan"`), and the
scanner runs on wheeljack (192.168.0.33, NIC `eth0`) inside that LAN, so no
OPNsense firewall rules are needed.

## 4. DNS for netscan.home

Existing `.home` names are not in Unbound. They are `/etc/hosts` lines on each
client machine pointing at the ingress load balancer, 192.168.0.35. Add
`netscan.home` to that same line on every client that should reach the UI, e.g.:

```
192.168.0.35 grafana.home ... netscan.home
```

Install the `home-ca` root on those clients to get a trusted certificate
(see `trust-ca.md`).

## Follow-up

Capture redacted real OPNsense ARP, NDP and DHCP lease responses, replace the
fixtures in the netscan2 repo, and rerun the Plan A Task 4 tests.
