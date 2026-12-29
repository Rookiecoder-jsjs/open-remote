# Self-Hosting OpenRemote

[简体中文](SELF_HOSTING.zh-CN.md) · [Project home](../README.md)

The OpenRemote server consists of two components: `open-remote signal` handles accounts, the device directory, pairing, session signaling and the web admin console; `open-remote relay` runs STUN / TURN separately and only forwards encrypted traffic when a direct connection fails. You can run both on one host or deploy them separately.

> [!WARNING]
> Public deployments **must use HTTPS** (the default Compose setup provisions certificates automatically with Caddy). HTTP sends passwords and sign-in tokens in plain text and is strictly for local testing.

## Prerequisites

- A Linux host with Docker and Docker Compose.
- A public IPv4 address.
- Two domain names pointing to that IP: one for accounts and signaling (`PUBLIC_DOMAIN`), and one for STUN / TURN (`TURN_DOMAIN`).
- An SMTP account to send verification and invitation emails.

## Deploy with Docker Compose

Start from `deploy/` at the repository root:

```sh
git clone https://github.com/pepedd864/open-remote.git
cd open-remote/deploy
cp .env.example .env

docker build -t open-remote ..
# Run the next command twice to generate two distinct secrets.
docker run --rm open-remote generate-secret
```

Edit `deploy/.env` with your domains, public IPv4 address, the two secrets (`OPENREMOTE_HOST_KEY` and `OPENREMOTE_TURN_SECRET`), SMTP settings and administrator emails (`OPENREMOTE_ADMIN_EMAILS`), then start the stack:

```sh
docker compose up -d --build
```

Open these ports in your firewall and cloud security group:

| Port | Protocol | Purpose |
| --- | --- | --- |
| 80, 443 | TCP | HTTPS and automatic certificates |
| 3478 | TCP and UDP | STUN / TURN signaling |
| 49160–49259 | UDP | Relayed TURN media traffic |

When both peers use the same relay instance, traffic between their allocations is forwarded locally to avoid consuming extra public outbound bandwidth. Single-sided and cross-instance relaying requires the allocated UDP ports to map 1:1 to a reachable public IPv4 address.

## Relay control

### Direct-only mode (startup switch)

To disable relayed traffic completely, set `DISABLE_RELAY=true` in `deploy/.env` (or pass `-disable-relay`):

- The server stops issuing TURN credentials while STUN continues to work.
- When two devices cannot connect directly, the client explains that a direct connection failed and the server has relaying disabled.
- Do not combine this flag with `-relay-only`.

### Runtime relay policy (`/admin`)

When TURN is configured and `-disable-relay` is off, administrators can switch relay access live under `https://<your-domain>/admin` → **Config** → **Relay policy** (saved to `relay-policy.json` in the account directory, preserved across restarts, applied to new sessions and audited):

- **Everyone** (default): direct P2P first, falling back to TURN when needed.
- **Whitelist only**: only listed accounts may use TURN; other accounts and accountless sessions stay direct-only.
- **Blacklist**: listed accounts stay direct-only (if either peer in remote assistance is blacklisted, TURN is disabled).
- **Disabled**: turn off TURN temporarily without restarting the server.

Deleting an account removes it from the lists automatically; a corrupted policy file fails closed to disabled. You can still pre-configure policies while `-disable-relay` is set, and they take effect once that flag is removed and the server restarts.

To apply an optional per-session relay bitrate cap, set `RELAY_VIDEO_KBPS` (`-relay-video-kbps`; `0` by default leaves network estimation uncapped).

## Admin console and account management

The admin console lives at `https://<your-domain>/admin`. List administrator addresses in `OPENREMOTE_ADMIN_EMAILS` (comma-separated).

- **Two-step verification**: required by default alongside password sign-in (QR sign-in never grants admin access). On a private server you can set `ADMIN_REQUIRE_2FA=false` (`-admin-require-2fa=false`) so administrators without 2FA can sign in with a strong password; those who have 2FA enabled are still prompted.
- **Invite-only registration**: self-service registration is open by default. Administrators can disable it under `/admin` → **Config** (stored in `registration.json`); existing self-signup codes are invalidated while current accounts can still sign in and reset passwords. Under **Accounts** → **New account**, send a 6-digit email invitation (valid for 10 minutes, requires SMTP) that the recipient enters directly on the sign-up screen.
- **Account lifecycle**: under **Accounts** → **Manage**, resend or revoke pending invitations, and disable, re-enable or permanently delete regular accounts (removing sessions, device bindings, assistance settings, favorites, wallpapers and quick-launch data; local LAN pairings remain intact). Configured admin emails cannot be invited or deleted here.
- **Connection limits and live stats**: defaults to `1024` registered accounts and `1024` concurrent WebSockets (`MAX_ACCOUNTS`, `MAX_CONNECTIONS`). Any single account or public IP may use at most one quarter of the connection limit (minimum 32), and each online device uses up to 4 connections. Raise `LimitNOFILE` above the connection limit under systemd. The `/admin` overview shows live usage, deduplicated online users (click to inspect) and connected client version distribution.
- **Account wallpaper thumbnails**: disabled by default. Administrators may enable uploads under `/admin` → **Config** (`wallpaper-upload.json`) after informing users and obtaining consent. When disabled, the server ignores new uploads and clients do not read local wallpaper for account syncing; LAN-paired thumbnail sharing is independent.
- **Server update checks**: `/admin` periodically checks the public Ed25519-signed release feed to show update notices (no instance telemetry is sent, and binaries are never auto-replaced). Set `CHECK_UPDATES=false` (`-check-updates=false`) for air-gapped or offline deployments.
- **Audit log and source IPs**: the server records source IPs for sign-ins, device connections and sessions for troubleshooting, retaining audit records for 90 days by default (`-audit-retention-days`). Inform your users if you host for others.

## Optional web client

By default `/` shows a status page while `/admin` works independently. To serve the browser client, build it from the repository root on a machine with Flutter installed:

```sh
(cd apps/openremote && flutter pub get --enforce-lockfile)
./scripts/build-web.sh
test -s .build/web/index.html
```

If you built on another host, copy `.build/web/` to the same path on the Docker host. Then add the two `+` lines to `signal`'s `command` and `volumes` in [`deploy/compose.yaml`](../deploy/compose.yaml) (keep existing flags and `account_data`, omit `+`):

```diff
       - -account-dir=/var/lib/open-remote/accounts
+      - -flutter-web-dir=/srv/openremote/web
       - -disable-relay=${DISABLE_RELAY:-false}
@@
     volumes:
       - account_data:/var/lib/open-remote
+      - ../.build/web:/srv/openremote/web:ro
     restart: unless-stopped
```

Validate and recreate the stack:

```sh
cd deploy
docker compose config --quiet
docker compose up -d --build
```

Open `https://<your-domain>/` to load the web client, which automatically connects to the same server.

## Reverse proxy and upgrades

- **Trusted proxy IP**: the bundled Caddyfile overwrites `X-Real-IP`, and `signal` trusts only Caddy's static proxy IP (`172.29.247.2` by default). If `172.29.247.0/28` conflicts with your network, set `OPENREMOTE_PROXY_PREFIX` in `.env` (for example `172.30.243`). When using Nginx or a custom proxy, overwrite `X-Real-IP` and pass `-trusted-proxy-ip`.
- **Upgrade order**: always **upgrade the signaling server before upgrading clients**, and update `deploy/compose.yaml` and `deploy/Caddyfile` together while keeping your project name, volumes and `.env`.
- **Standalone binaries**: if you prefer running without Docker, download `open-remote-server-linux-{amd64,arm64}.tar.gz` from [Releases](https://github.com/pepedd864/open-remote-releases/releases/latest), refer to the systemd templates under `deploy/linux/`, and run `./open-remote signal --help` and `./open-remote relay --help` for all flags.
