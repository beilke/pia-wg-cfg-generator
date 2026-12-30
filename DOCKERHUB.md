# PIA WireGuard Config Generator

A Docker container that automatically generates and updates WireGuard configuration files for Private Internet Access (PIA) VPN. It pings servers in your selected regions and creates configuration files for the ones with the lowest latency.

## Features

- **Automatic Server Selection**: Pings servers in specified regions to find the ones with lowest latency
- **Regular Updates**: Automatically regenerates configs on a customizable schedule
- **Multiple Regions**: Generate configs for multiple PIA regions at once
- **Lightweight**: Based on Alpine Linux for a small container footprint (~60MB)
- **Easy Setup**: Simple environment variables to configure

## Usage

### Quick Start

```bash
docker run -d \
  --name pia-wg-generator \
  -e PIA_USER=your_username \
  -e PIA_PASS=your_password \
  -e REGIONS=uk,france,nl_amsterdam \
  -v /path/to/configs:/configs \
  --restart unless-stopped \
  fbeilke/pia-wg-generator:latest
```

### Environment Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `PIA_USER` | Your PIA username | *required* |
| `PIA_PASS` | Your PIA password | *required* |
| `REGIONS` | Comma-separated list of PIA regions | `uk` |
| `UPDATE_INTERVAL` | Cron schedule expression | `0 */12 * * *` (every 12 hours) |
| `CONFIG_DIR` | Directory inside container where configs will be stored | `/configs` |
| `DEBUG` | Enable verbose output (0 or 1) | `0` |

### Available Regions

All region IDs are in the [PIA server list](https://serverlist.piaservers.net/vpninfo/servers/v6). Some examples:
`uk`, `us_new_york_city`, `ca_toronto`, `aus_melbourne`, `de-frankfurt`, `nl_amsterdam`,
`swiss`, `sweden`, `no` (Norway), `denmark`, `france`, `br` (Brazil).

## Docker Compose Example

```yaml
services:
  pia-wg-generator:
    image: fbeilke/pia-wg-generator:latest
    container_name: pia-wg-generator
    environment:
      - PIA_USER=your_pia_username
      - PIA_PASS=your_pia_password
      - REGIONS=uk,france,nl_amsterdam
      - UPDATE_INTERVAL=0 */12 * * *
    volumes:
      - ./config-output:/configs
    restart: unless-stopped
```

## Logs

View container logs to see the generated configurations:

```bash
docker logs pia-wg-generator
```

## Source Code

The source code for this Docker image is available on GitHub: https://github.com/beilke/pia-wg-cfg-generator

## Credits

Based on [simple-pia-wg-config-generator](https://github.com/dieskim/simple-pia-wg-config-generator) by dieskim and its fork by LeandroPreda16.
