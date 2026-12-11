# netscan: OPNsense and DNS setup (manual)

Done once by hand before the first apply of `applications-netscan.tf`.

## 1. Read-only API user

In OPNsense: System > Access > Users, add user `netscan-ro`.

- Give it only these privileges:
  - Diagnostics: ARP Table
  - Diagnostics: NDP Table
  - The lease privilege matching your DHCP server (see "DHCP server" below)
- Open the user and create an API key (the key/secret file downloads once).

Put the key and secret in the untracked `terraform/netscan.auto.tfvars`
(never commit it):

```hcl
netscan_opnsense_key    = "<key>"
netscan_opnsense_secret = "<secret>"
```

## DHCP server and lease privilege

Check which DHCP server OPNsense runs: Services > ISC DHCPv4, Kea DHCP, or
Dnsmasq DNS & DHCP. Grant the matching lease privilege (ISC: "Services: DHCP
leases"; Kea: the Kea leases privilege).

The scanner (0.1.2+) calls `/api/kea/leases4/search` first and falls back to
the ISC endpoint when Kea is missing (404), forbidden (401/403) or returns no
leases, so only the privilege for the DHCP server you actually run is needed.
Dnsmasq DHCP leases are NOT supported; with Dnsmasq, hostnames come only from
PTR/mDNS/NetBIOS.

## Hostname accepted by the OPNsense GUI

The scanner sends `Host: home.xalg.im` to 192.168.0.1:443. The OPNsense web GUI
rejects unknown hostnames (DNS-rebind / HTTP_REFERER checks) unless
`home.xalg.im` is the system hostname+domain or is listed under System >
Settings > Administration > Alternate Hostnames. Confirm or add it. The Let's
Encrypt certificate must also cover `home.xalg.im`.

## Manual test from a LAN machine

```
curl -s -u KEY:SECRET --resolve home.xalg.im:443:192.168.0.1 \
  https://home.xalg.im/api/diagnostics/interface/getArp | head -c 300
```

Expect JSON, not 401/403 or HTML. Repeat for the leases endpoint matching your
DHCP server (`/api/kea/leases4/search` for Kea, or
`/api/dhcpv4/leases/searchLease` for ISC).

## Scanner metrics exposure

The scanner's `/metrics` and `/healthz` on 192.168.0.33:9464 are
unauthenticated and LAN-reachable (device and CVE counts); accepted for a
LAN-only deployment.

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
