# Simple Private Internet Access WireGuard Config Generator

This script generates WireGuard configuration files for Private Internet Access (PIA) VPN service, simplifying the setup process by automatically selecting the best server based on ping response time.

Based on [simple-pia-wg-config-generator](https://github.com/dieskim/simple-pia-wg-config-generator)
by dieskim and [its fork](https://github.com/LeandroPreda16/simple-pia-wg-config-generator) by LeandroPreda16,
and on PIA's own [manual-connections](https://github.com/pia-foss/manual-connections) (the CA certificate in `ca/` comes from there).

## Docker Installation

The Docker implementation uses Alpine Linux for a lightweight container (approximately 60MB) compared to Ubuntu-based alternatives (300MB+).

### Using the Pre-built Docker Image

The easiest way to get started is to use the pre-built Docker image:

```bash
docker pull fbeilke/pia-wg-generator:latest
```

### Quick Start with Docker Compose

A ready-to-use [`docker-compose.yml`](docker-compose.yml) ships with this repo — no Vault,
no build step, credentials as plain environment variables:

1. Download it (or clone the repo) and edit `PIA_USER`, `PIA_PASS` and `REGIONS`.
   Optionally enable the UniFi auto-push by setting `PUSH_TO_UNIFI: "1"` and
   filling in the `UNIFI_*` variables.

2. Run with Docker Compose:

```bash
docker compose up -d
```

Generated configs land in `./configs`, logs in `./logs`.

> For a Vault-integrated deployment (credentials fetched at startup, nothing
> secret in the compose file), see [`docker-compose.prod.yml`](docker-compose.prod.yml).

### Build it yourself

Keep the credentials in a `.env` file, which git ignores:

```bash
cp .env.template .env
chmod 600 .env
# Edit .env with your credentials, then:
docker build -t pia-wg-generator .
docker run -d --name pia-wg-generator --env-file .env \
  -v $(pwd)/configs:/configs -v $(pwd)/logs:/logs pia-wg-generator
```

### Docker Environment Variables

| Variable | Description | Default | Examples |
|----------|-------------|---------|----------|
| `PIA_USER` | Your PIA username | *required* | `p0123456` |
| `PIA_PASS` | Your PIA password | *required* | `your_password` |
| `REGIONS` | Comma-separated list of PIA regions | `uk` | `uk,france,nl_amsterdam` |
| `UPDATE_INTERVAL` | Cron schedule expression | `0 */12 * * *` | `0 0 * * *` for once a day |
| `CONFIG_DIR` | Directory where configs will be stored | `/configs` | `/volume1/docker/configs` |
| `DEBUG` | Enable verbose output (0 or 1) | `0` | `1` |
| `PIA_SERVER_LIST_URL` | Override the PIA server list endpoint (rarely needed) | `https://serverlist.piaservers.net/vpninfo/servers/v6` | — |
| `PUSH_TO_UNIFI` | Push generated configs to UniFi VPN client networks (0 or 1) | `0` | `1` |
| `UNIFI_URL` | UniFi OS console URL | — | `https://192.168.1.1` |
| `UNIFI_USER` | UniFi local admin username (not SSO; can come from Vault) | — | `unifi-local-admin` |
| `UNIFI_PASS` | UniFi local admin password (can come from Vault) | — | — |
| `UNIFI_SITE` | UniFi site name | `default` | `default` |
| `UNIFI_REGION_MAP` | Maps PIA regions to UniFi network names | — | `uk=PIA-VPN-London,br=PIA-VPN-Brazil` |
| `UNIFI_PINNED_KEY` | Public key of the UniFi console's certificate, see below | — | `sha256//...` |

Region IDs are in the [PIA server list](https://serverlist.piaservers.net/vpninfo/servers/v6).

### Custom Update Intervals

The container supports various update intervals. Here are some common cron schedule examples:

- Every hour: `0 */1 * * *`
- Every 12 hours: `0 */12 * * *` (default)
- Once daily at midnight: `0 0 * * *`

### Running with Docker

```bash
docker run -d \
  --name pia-wg-generator \
  -e PIA_USER=your_username \
  -e PIA_PASS=your_password \
  -e REGIONS=uk,france,nl_amsterdam \
  -e UPDATE_INTERVAL="0 */12 * * *" \
  -e CONFIG_DIR=/configs \
  -v $(pwd)/configs:/configs \
  fbeilke/pia-wg-generator:latest
```

### Container Status

The container includes a healthcheck that verifies:
1. The startup has completed successfully
2. The cron service is running

You can check the container status with:

```bash
docker ps -a | grep pia-wg-generator
```

### Logs

`docker logs pia-wg-generator` shows the startup and the first run. The scheduled
runs write to `/logs/cron-output.log`. Logs over 5 MB are renamed to `*.log.old`.

Update now, without waiting for the schedule:

```bash
docker exec pia-wg-generator /app/cron-wrapper.sh
```

## Configuration Update Process

The container performs these steps when generating configurations:

1. Signs in to the PIA API
2. Fetches the server list
3. Pings the servers of each region and selects the fastest
4. Creates a new key pair, registers it with that server and writes the configuration
5. Replaces the old configuration of that region in the output directory (`pia-*.conf`)
6. Optionally pushes each new config to a UniFi VPN client network (see below)

If something fails, the existing configuration stays in place until the next run.
The files hold private keys and are readable by their owner only.

This process runs both at startup and at the scheduled intervals specified by `UPDATE_INTERVAL`.

## UniFi Integration (optional)

With `PUSH_TO_UNIFI=1`, every generation run also updates matching **VPN Client**
networks on a UniFi gateway (UDM/UCG). UniFi stores WireGuard client profiles as
the raw `.conf` file inside the network config, so the push is a single API call
per region: the script logs into the UniFi OS console, finds each network listed
in `UNIFI_REGION_MAP` by name, and replaces its WireGuard configuration file with
the freshly generated one. The tunnels reconnect to the new (lowest-ping) server
within seconds.

Example without Vault — all credentials as plain environment variables:

```bash
docker run -d \
  --name pia-wg-generator \
  -e PIA_USER=p1234567 \
  -e PIA_PASS=your_pia_password \
  -e REGIONS=uk,br \
  -e PUSH_TO_UNIFI=1 \
  -e UNIFI_URL=https://192.168.1.1 \
  -e UNIFI_USER=unifi-local-admin \
  -e UNIFI_PASS=your_unifi_password \
  -e UNIFI_REGION_MAP="uk=PIA-VPN-London,br=PIA-VPN-Brazil" \
  -v $(pwd)/configs:/configs \
  fbeilke/pia-wg-generator:latest
```

Notes:

- The UniFi user must be a **local admin** (not an Ubiquiti SSO account).
  Credentials come from plain env vars (`UNIFI_USER`/`UNIFI_PASS`, as above), or
  — when the container runs in Vault mode — from Vault
  (`secret/data/mcp-infrastructure/unifi`, keys `username`/`password`). Vault is
  entirely optional.
- If a network listed in `UNIFI_REGION_MAP` doesn't exist on the controller,
  the script **creates it automatically** as a WireGuard VPN Client network.
  If auto-creation fails (controller validation), create it once in the UI by
  importing any config file — updates are then handled automatically.
- Every new config is pushed; each push briefly restarts that WireGuard tunnel.
- The console has a self-signed certificate, so by default its identity is not
  checked. To check it, set `UNIFI_PINNED_KEY` to the output of:
  ```bash
  openssl s_client -connect 192.168.1.1:443 </dev/null 2>/dev/null | openssl x509 -pubkey -noout \
    | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | openssl base64 | sed 's|^|sha256//|'
  ```
  It must be set again when the console gets a new certificate.
- Push failures never break config generation; see `/logs/unifi-push.log`.
