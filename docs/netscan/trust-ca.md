# Trusting the Home Root CA

netscan (and other home services) are served over TLS using certificates
issued by the in-cluster ClusterIssuer `home-ca`, backed by the `Home Root CA`
certificate (ECDSA P-256, valid 10 years). Clients must trust that root once.

## Export the public certificate

Only the public certificate is exported. The CA private key (`tls.key` in
secret `cert-manager/home-root-ca`) never leaves the cluster.

```bash
kubectl --context energon -n cert-manager get secret home-root-ca \
  -o jsonpath='{.data.ca\.crt}' | base64 -d > home-root-ca.crt
openssl x509 -in home-root-ca.crt -noout -subject -dates
```

Do not commit `home-root-ca.crt` (it is git-ignored via `*.crt`).

## macOS

1. Double-click `home-root-ca.crt` to add it to the Keychain (login or System).
2. Open Keychain Access, find "Home Root CA", open it, expand Trust.
3. Set "When using this certificate" to Always Trust, close and authenticate.

CLI alternative:
`sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain home-root-ca.crt`

## iOS

1. Send `home-root-ca.crt` to the device (AirDrop or Files) and open it.
2. Settings -> Profile Downloaded -> Install, and confirm.
3. Settings -> General -> About -> Certificate Trust Settings.
4. Enable full trust for "Home Root CA".

## Android

1. Copy `home-root-ca.crt` to the device.
2. Settings -> Security -> Install CA certificate (path varies by vendor,
   e.g. Security & privacy -> More security settings -> Encryption & credentials).
3. Choose "CA certificate", accept the warning and select the file.

Note: Android apps targeting API 24+ ignore user-installed CAs unless they opt
in; browsers (Chrome) honor them.
