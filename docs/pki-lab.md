# PKI lab: issue, renew, revoke (MCO-80)

One script creates a small throwaway certificate authority with [step-ca](https://smallstep.com/docs/step-ca/), then issues, renews and revokes a device certificate and checks each result with `openssl`.

```bash
infra/step-ca/pki-demo.sh
```

**This is a learning lab.** Nothing in MissionControl uses these certificates. The [firmware image](firmware-signing.md#8-signing-with-certificates-mco-97) is signed with certificates from another CA, in Vault. The container and the release files are signed with plain keys pinned in Git ([signing.md](signing.md)).

## What it shows

| Step | Result |
| :--- | :--- |
| Create | A root signs an intermediate, and only the intermediate signs device certificates. The root key is moved away before the CA starts, as it would go offline in real life |
| Issue | A 1-hour certificate. A request for 48 hours is refused, because the CA's maximum is 24 |
| Renew | The device proves itself with its current certificate, no password. New serial number and dates, same key |
| Revoke | The CA refuses to renew it and lists its serial number in the revocation list (CRL) |

## What I learned from the checks

1. **Revoking doesn't stop a certificate by itself.** Without a CRL check, the revoked certificate still verifies until it expires. Either every client checks revocation, or lifetimes are short enough to wait out. step-ca calls the second one [passive revocation](https://smallstep.com/docs/step-ca/revocation).
2. **Revocation is per serial number, not per key.** After a renewal the earlier certificate is still valid with the same key. If the key was stolen, revoke every unexpired certificate for it and issue a new one with a new key.
3. **A CRL only counts if the certificate points to it.** At first `openssl` rejected the CRL with "different CRL scope". The certificate needs the CRL's address, so the script adds it through a template.

## Pinned key or certificate for firmware?

The [firmware image](firmware-signing.md) used a pinned public key until MCO-97. That is simple and works offline, but replacing the key means updating every device. With certificates, a device pins only the root, so the signing certificate can change without touching devices. The cost is expiry and revocation checks on devices that may be offline or have a wrong clock. The firmware image solves expiry with a trusted timestamp; it has no revocation check.

## Limits

* Software keys, one operator, one container, no network. A real CA keeps its keys in an HSM and logs who asked for what.
* step-ca's CRL support is marked experimental in its [configuration docs](https://smallstep.com/docs/step-ca/configuration). No OCSP here.
* No certificate from this lab is installed on the Pi.
