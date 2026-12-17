# MDMesh

`hostSpec.services.mdmesh` runs one [MDMesh](https://github.com/MDMesh-app/MDMesh)
instance (Android device management) for **testing and demos**. It
does not back up its data: `mdmesh-reset` starts a fresh instance.

## What runs

Upstream's signed release images, pinned by digest, in their "behind
your own proxy" mode. They run as containers on one container network:

| Container | Does |
|---|---|
| `mdmesh-postgres` | PostgreSQL 18 (volume `mdmesh-pgdata`) |
| `mdmesh-server` | The API: Tomcat (volume `mdmesh-data`) |
| `mdmesh-supervisor` | Serves the verified agent APK (`/files/agent.apk`) |
| `mdmesh-web` | MDMesh's own edge (Caddy) and the console, on `127.0.0.1:8090` |

The host's nginx owns ports 80 and 443. It gets a Let's Encrypt
certificate for `domain` and proxies to the edge:

```
internet -> nginx :443 (domain) -> 127.0.0.1:8090 edge -> server, supervisor
```

Other services on the same machine add their own nginx virtual host
next to it.

Left out on purpose:

- One-click updates and rollbacks from the console (they need the
  container socket). To update, bump `version`, `images` and the seed
  SQL hashes in the module.
- Cloudflare Tunnel, SMTP and the access log.

## Turning it on

```nix
security.acme = {
  acceptTerms = true;
  defaults.email = "hostmaster@example.org";
};
hostSpec.services.mdmesh = {
  enable = true;
  domain = "mdmesh.example.org";
};
```

- Point the DNS record of `domain` at the machine first. nginx proves
  the name over HTTP on port 80.
- `domain` goes into every enrollment QR code. Changing it later breaks
  devices that are already enrolled.

## Using it

- Console: `https://<domain>`. User `admin`, first password in
  `/var/lib/mdmesh/admin-password`. The console asks for a new
  password at first login.
- Enroll a device: Enroll, pick a configuration, factory-reset the
  phone, tap the welcome screen six times, scan the QR code.
- Logs: `journalctl -u podman-mdmesh-server` (or `-web`, `-supervisor`,
  `-postgres`) and `journalctl -u mdmesh-seed`.
- Start over: `mdmesh-reset --yes` deletes every device, user and
  file, then starts and seeds a fresh instance.

## Start order

1. `mdmesh-setup` makes the secrets on the first start
   (`/var/lib/mdmesh/secrets.env`, 0600) and the container network.
2. The containers start. Postgres counts as started once it accepts
   connections.
3. `mdmesh-seed` waits for the server's own start, seeds a new
   database once (as upstream's `setup.sh` does), then runs upstream's
   repairs (`post_seed.sql`) on every start.

## Test

`vm-test mdmesh` (or `--remote`) loads the release images from the
store and gets a certificate from pebble. It checks the seed, HTTPS
through nginx and the edge, HSTS (so the edge trusts nginx), and that
a restart keeps the data.
