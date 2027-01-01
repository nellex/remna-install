<p align="center">
  <img src=".github/assets/banner.svg" width="100%" alt="remna-install — RemnaNode installer for Debian 12/13 and Ubuntu 22.04+ on amd64">
</p>

<p align="center">
  <a href="README.md">Русский</a> / <strong>English</strong> &emsp;
  <a href="#quick-start">Start</a> · <a href="#requirements">Requirements</a> · <a href="#addresses-and-ports">Network</a> · <a href="#usage">Commands</a> · <a href="#optional-components">Modules</a> · <a href="#faq">FAQ</a>
</p>

## Quick start

**Start the wizard as `root` on the node VPS** (Debian 12/13 or Ubuntu 22.04+, `amd64`), not the panel server:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh)
```

**Show the ASCII banner and help only**, including on macOS. No `root`, installation or directory creation:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --help
```

Both commands work in Bash and Zsh and fetch the current version from `main` without saving a script in your home directory. Installation requires a [Remnawave panel](https://docs.rw/overview/quick-start) and the node's `SECRET_KEY`. The prompts are in Russian. You can [inspect the script](install.sh) or [preview the configuration](#preview) first.

**Do you need nginx?** This is the first prompt. Rerunning the installer does not change the selected mode.

| Answer | How clients connect |
| :--- | :--- |
| <kbd>Enter</kbd> | **Through nginx** · `--ws`<br>WebSocket and TCP/TLS share `443`. Prepare [two hostnames](#dns) and an email address. The script handles Let's Encrypt issuance and renewal. |
| <kbd>no</kbd> | **Your Xray profile** · `--no-ws`<br>Choose host networking, Docker port bindings or just the API. No hostname prompts, nginx installation or Certbot setup. |

Next, choose <kbd>1</kbd> for one IPv4 address or <kbd>2</kbd> for two (default). Confirm addresses and ports, select [optional components](#optional-components) and paste the key value without quotes or the `SECRET_KEY=` prefix. After applying your profile, [check the node](#usage).

> [!WARNING]
> The node key and `vless://` links are visible as you type. Do not record the terminal. Press <kbd>Ctrl</kbd> + <kbd>U</kbd> to clear the line before pressing Enter.

### Without bundled nginx

To use your own profile with network tuning, WARP and Psiphon, run this **instead of** the first command:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --no-ws --optimize --warp --psiphon
```

`--warp` implies acceptance of [Cloudflare's terms](https://www.cloudflare.com/application/terms/). The port prompt and `--inbound-ports` accept the same choices:

| Value | Where the inbound is accessible |
| :--- | :--- |
| `none` (Enter) | Docker bridge, **only the API** published on the VPS. |
| `local:27020/tcp` | For Caddy on this VPS: `127.0.0.1:27020` on the host. Inside the container set `listen` to `0.0.0.0`, not `127.0.0.1`. |
| `443/tcp,8443/udp` | Public ports on the client IP. Can be combined with `local:` in the same list. |
| `host` | Xray opens sockets on the VPS according to the profile's `listen` values. No Docker list or container recreation on each profile change. |

For installed nodes see [changing ports](#changing-ports). Behind Caddy, the upstream path and TLS settings come from the Xray inbound, not the external URL.

### Preview

Use `--render` only to write configuration files and `panel-summary.md` to a **new directory**. For help alone, use `--help`. The examples below need neither `root` nor a node key and leave services unchanged. Choose an unused directory name.

<details>
<summary><strong>One IPv4 address · custom TCP/UDP ports</strong></summary>

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) \
  --render ./node-direct --no-ws \
  --name node01 --ip-mode single --mgmt-ip 192.0.2.10 \
  --inbound-ports 443/tcp,8443/udp --optimize
```

Inspect the port bindings in `node-direct/compose.yaml`. To preview an API-only deployment, replace the port list with `none`.

</details>

<details>
<summary><strong>Two IPv4 addresses · nginx, WS and TCP/TLS</strong></summary>

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) \
  --render ./node-preview --ws \
  --name node02 --ip-mode dual --mgmt-ip 192.0.2.10 \
  --client-ip 192.0.2.20 --client-prefix 32 --interface eth0 \
  --node-port 2112 --http-port 18080 --ws-port 27020 --tcp-port 27021 \
  --ws-domain ws.example.com --tcp-domain tcp.example.com \
  --email admin@example.com
```

Alongside Compose, `node-preview` contains nginx configuration files and a basic `xray-profile.json`. The addresses are reserved for examples. On a real server use the prefix supplied by your provider, not necessarily `/32`.

</details>

## Requirements

- **System:** Debian 12/13 or Ubuntu 22.04+ (including interim releases), `amd64`, systemd, Bash, `curl`, `iproute2`, `flock` and `root` access.
- **Fresh node:** no unrelated RemnaNode installation. `--ws` requires a server without nginx. `--no-ws` leaves any existing nginx installation alone.
- **Network:** at least one public IPv4, a configured gateway for IP A, working DNS and APT. Allow access to GitHub, the Docker registry and external IP check services. `--ws` also needs Let's Encrypt.
- **Remnawave:** the script does not install a panel or subscription page and does not ask for a panel API token.

### Addresses and ports

`single` uses one IPv4 address for everything. In `dual`, **A** handles management and `DIRECT` egress, while **B** accepts clients. The two orange branches are alternatives: nginx or published Docker ports.

<p align="center">
  <img src=".github/assets/routes.svg" width="100%" alt="The panel uses IP A for the API. Clients reach Xray through nginx on IP B:443 or through selected Docker ports on IP B. DIRECT exits via A.">
</p>

| Service | Ports and access |
| :--- | :--- |
| **A** · API | `2112/tcp` by default. Restrict access to the panel's IP in your provider's firewall. |
| **B** · nginx | `80/tcp` for HTTP-01 and `443/tcp` for clients. Both ports are public and fixed. |
| **B** · Docker bridge | Explicit `port/protocol` pairs without `local:`. The host and container use the same port numbers. |
| Docker host | API on A; specify `listen` explicitly for each Xray inbound. |
| Local | `18080`, `27020`, `27021` are internal TCP ports for nginx, WS and TCP. Keep them private. |

<details>
<summary><strong>Which ports can I change?</strong></summary>

All selected ports must be free. Set the API port with `--node-port`. With nginx, you can also set `--http-port`, `--ws-port` and `--tcp-port`. Use four distinct TCP ports in `1024–65535`. Nodes sharing an Xray profile must use the same WS/TCP pair. You can choose API and HTTP ports independently on each VPS.

With `--no-ws`, provide unique `1–65535/tcp` or `1–65535/udp` pairs separated by commas without spaces. Both protocols can share a port number. Do not publish internal services or reuse the API port number. Keep `1080` free for Psiphon.

</details>

### DNS

**Only for `--ws`:** create two A records pointing at the client IPv4. Both names must resolve to this address alone, with no `AAAA` records. In Cloudflare, use **DNS only**. The names on the certificate will appear in [Certificate Transparency logs](https://letsencrypt.org/docs/ct-logs/).

For example, for `ws.example.com` and `tcp.example.com`:

- `single` — point both records at **A** (`192.0.2.10`);
- `dual` — point both records at **B** (`192.0.2.20`).

On a fresh install, the wizard prompts again only for the domain that failed DNS validation. Enter a different name or fix the records and press **Enter** to retry the same name. The wizard keeps your other answers. Non-interactive runs, diagnostics and nodes with saved settings stop on DNS errors without changing domains.

**In both modes** the installer tests the VPS resolvers. The preferred order is `8.8.8.8` → `1.1.1.1`. This does not change client or Xray profile DNS.

<details>
<summary><strong>Fallback DNS and rollback</strong></summary>

With `systemd-resolved` the script uses the `~.` route. The service may keep using the secondary server after a failure. A regular `/etc/resolv.conf` is backed up to `/opt/remna-install/resolv.conf.original`.

The script never replaces a generated `/etc/resolv.conf`. For standard NetworkManager, `resolvconf` and `openresolv` setups it sets the order through the manager. `dhcpcd` reads `/etc/resolv.conf.head` at the next lease renewal without reconnecting SSH.

If the manager cannot be configured safely, the script keeps working DNS and warns about a different order. If neither public server responds, it leaves the settings untouched. Failed system lookups stop installation and roll back DNS changes. `--check` is read-only.

</details>

## Usage

### Managing an installed node

Run **`remnainstall`** as `root` after installation. The numbered menu uses the local copy at `/usr/local/bin/remnainstall`. Choose the report, diagnostics, shaper, networking, components or installation and updates. With nginx you can also test TCP/TLS and print the base profile. `0` goes back or exits. The idle menu does not hold the installer lock.

**Update the installer itself:** choose **6 → 6** or run `remnainstall --only update-cli`. The script compares your copy with `install.sh` on `nellex/remna-install` (`main`) via the GitHub API. If they differ, it checks the file size, Git blob ID and Bash syntax and asks before replacing the command. Press Enter to cancel. A successful update from the menu reopens it with the new version. Node settings, image and container are untouched. **6 → 1** updates the RemnaNode image instead.

If the command or **6 → 6** is missing, run this once:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --only cli
remnainstall
```

`--only cli` copies the version you ran, without restarting the container or updating its image. No automatic updates. If you already downloaded the script, use `bash install.sh --only cli`. All previous options work directly, e.g. `remnainstall --check`, `remnainstall --only update` (node image), `remnainstall --only shaper`. Use `remnainstall --install` to run the installation wizard again. `bash install.sh` without options still starts that wizard.

### IPv4 monitor — Network → 7

Open **4 → 7** or run `remnainstall --only ip-monitor` to see global-scope IPv4 addresses and prefixes on the node's interfaces, the saved A/B roles and the `src` Linux selects for `1.1.1.1`. In `single` both roles share an address. This local lookup sends no packets. The main menu and `--check` also flag mismatches.

```bash
remnainstall --only ip-monitor status   # 0 for a match, 2 for a mismatch
remnainstall --only ip-monitor watch    # follow until Enter or Ctrl+C
remnainstall --only ip-monitor on       # start now and at boot
journalctl -u remna-ip-monitor.service -f
remnainstall --only ip-monitor off      # stop and remove autostart
```

Background monitoring is opt-in. Every 15 seconds the monitor rereads settings and addresses. It reports the initial snapshot and changes, including recovery. An extra address alone is not treated as a replacement. Watching does not hold the installer lock or modify IPs, DNS, routes, bindings or panel settings. Provider-side changes that leave local addresses and `src` unchanged are not observable here.

Confirm the roles with your provider, especially for two `/32`s on one NIC. If A changed, use the new A for SSH or the provider console. Replace A via **4 → 6**, B via **4 → 3**, or both via **6 → 4 → 2**. Update the panel Address and client DNS as needed, then run `remnainstall --check`.

### Sync IPs without restarting — Network → 8

If the monitor reports the old IP but the node **is already running on the new one**, choose **4 → 8** or run:

```bash
remnainstall --only sync-ip
```

Connect through the current A or use the provider console. In `single`, the outgoing `src` identifies the shared IP and the interface supplies the prefix. In `dual`, B must match the managed `remna-address.service` on its original NIC. Address order does not matter. If Compose has already moved when you replace A via **4 → 6**, the wizard offers synchronization instead of recreating the container.

Check the proposed addresses. Enter cancels; `--non-interactive` is not supported. The script checks configuration files, live bindings, Docker networking, external IPs and, where applicable, nginx, TLS and the shaper. A partial move or unrecognized edits stop the operation. If only the OS address changed, use regular replacement instead.

After verification, the script backs up the previous settings and report in `/opt/remna-install/ip-backup.*` and updates only `settings.conf` and `panel-summary.md`. Neither the container nor services are restarted. Check the panel Address, DNS and `remnainstall --check` separately.

### Diagnostics

After applying your profile, run diagnostics on the same VPS:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --check
```

This checks routes, DNS, the API, services, ports, active outbounds, the kernel and network queues. With nginx it also verifies hostnames, TLS and the WS upgrade. A `101` response does not validate a UUID. Without nginx the check covers Docker bindings and listeners, not your profile's protocol.

| Flag in place of `--check` | Result |
| :--- | :--- |
| `--summary` | Addresses, ports and the public WS path if applicable. |
| `--check-tcp` | TLS, SNI and VLESS data transfer test. Requires nginx mode. |
| `--profile` | Basic JSON template. Requires nginx mode. |
| `--help` | All available options. |

After installation the terminal shows network settings, ports, components and services. “Ждёт Xray” means the settings were saved but Xray has not started yet. Use `--summary` for the full Markdown report. Keep it on the node: it contains addresses and the public WS path.

For monochrome output, prefix `bash` with `NO_COLOR=1`. The installer turns off styling when you redirect output or use `--non-interactive`.

<details>
<summary><strong>Can I reuse the same version without downloading it again?</strong></summary>

Optionally save the [script](install.sh) once. To pin a version, replace `main` in the URL with a commit SHA.

```bash
curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh -o ~/remna-install.sh
```

After a successful download, run commands such as `bash ~/remna-install.sh --check`. With a local copy, `--render` works offline.

</details>

### Updating RemnaNode

On a node already managed by this installer:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --only update
```

The default target is `remnawave/node:latest` on Docker Hub. Append `--node-version 3.4.6` for an exact release. To deploy one build across multiple nodes, replace the tag with `sha256:` followed by the full 64-character image digest. Check panel compatibility: choosing an older tag is a downgrade. An identical digest does not recreate the container.

**Changing images interrupts connections.** The installer prompts for confirmation unless you pass `--non-interactive`. It checks the managed Compose file and pulls the image by digest before switching. Only RemnaNode is replaced, not the panel, nginx or Psiphon. Xray ships with the image. Subsequent runs keep the selected digest.

After recreation the installer verifies the image, API, port bindings, mounts and local configuration. If Xray was running, it waits for it to return and checks the inbounds and configured local outbounds. On failure, it restores Compose and starts the previous image. If the node is waiting for its first profile, run `--check` after assigning one.

<details>
<summary><strong>Restore the previous image after a successful switch</strong></summary>

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --only rollback
```

`/opt/remna-install/node.images` holds the last two digests. Rolling back swaps them without reverting ports or keys. If you remove the old image from Docker, it must still be available in the registry.

</details>

### Per-IP bandwidth limits

Shaping is off by default. Run `--only shaper` for the wizard or supply the limit flags at install time. **One external IPv4 gets one limit per node, not per UUID.** Clients behind one NAT or CDN address share it. Download and upload have separate budgets; each covers all connections and client ports combined.

**Static:** up to 100 Mbit/s download and 30 Mbit/s upload.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --only shaper --limit 100/30
```

**Dynamic:** after more than 500 MiB in a 60-second window, limit that direction to 10 Mbit/s for 120 seconds. A new window starts afterwards. The other direction is unaffected.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) \
  --only shaper --limit 100/30 --quota 500/60 --penalty 10/120
```

| With `--only shaper` | Action |
| :--- | :--- |
| `--limit status` | Show the saved policy and verify the service and both `tc` filters. |
| `--limit off` | Remove limits and disable startup. Do this before `--only second-ip` or changing Docker bindings, then reapply limits and external ports. Exemptions are kept. Leave the shaper on for `--only replace-ip`. |
| `--shaper-ports 443/tcp,443/udp` | Replace the external ports while keeping the active rates, quota and penalty. |
| `--shaper-ports auto` | Restore defaults: `443/tcp` with nginx, otherwise public Docker bindings. |

#### Caddy and external ports

Choose **Шейпер → Изменить лимит и квоту** in the menu. For Caddy on `443/tcp` forwarding to `local:27443/tcp`, enter **`443/tcp`**, not `27443/tcp`. Equivalent CLI:

```bash
remnainstall --only shaper --limit 100/30 --shaper-ports 443/tcp
```

`--shaper-ports` sets the **full** list of `port/tcp` and `port/udp` pairs on the client IPv4 (B in `dual`). It does not open ports or change Docker, profiles or firewall rules. The limit covers all traffic on the selected ports, including other websites. Add `443/udp` for HTTP/3. With no public bindings (`none`, `local:` only or `host`), specify ports explicitly. Rate changes keep this list. Changing the shaper ports does not require `off`. You can also pass the option with `--limit` at install time or with `--render`.

#### Shaper whitelist

Under **Шейпер**, list exemptions, add or remove an IP or subnet, or clear the list. CLI equivalents:

```bash
remnainstall --only shaper --whitelist add 192.0.2.15
remnainstall --only shaper --whitelist add 198.51.100.0/24
remnainstall --only shaper --whitelist list
remnainstall --only shaper --whitelist remove 192.0.2.15
remnainstall --only shaper --whitelist clear
```

Exemptions **skip both rate limits and quotas in both directions**. They do not grant access. Use an IPv4 visible to the VPS or a network address with a `/1`–`/32` prefix. Behind NAT or a CDN every client sharing this IP is exempt. `remove` deletes an exact entry, not a hole in a wider subnet. CLI `clear` deletes all entries without prompting.

The list persists in `/opt/remna-install/shaper-whitelist` and can be prepared before enabling shaping. Edits apply live without restarting RemnaNode or resetting other clients’ counters. On legacy installations the first edit upgrades both filters once, resetting their counters but keeping rates and quota. `--limit status` verifies both directions and shows the entry count after the upgrade.

<details>
<summary><strong>How does shaping work and what survives a reboot?</strong></summary>

- The shaper matches the external port before proxying. `auto` excludes loopback `local:` bindings.
- On the client IPv4 Ethernet interface, `remna-shaper` loads two `clsact` eBPF filters at priority `47831`. The kernel must support `cls_bpf`. Enabling the feature installs `clang`, `libbpf-dev` and `linux-libc-dev` if needed. It never replaces the root queue or enables unprivileged BPF.
- With active `fq`, downloads are paced using EDT. Without `fq`, and always on upload, excess packets are dropped. Application throughput depends on overhead, batching and losses.
- Use integers: speeds in Mbit/s (1–100000), volume in MiB (1–1000000), time in seconds (1–86400). The reduced rate must be below both base rates. Quotas include packet headers. Windows start with the first packet and do not slide.
- `/opt/remna-install/shaper` holds the persistent policy. The kernel tracks the last 65536 IPs per direction in memory. Eviction, reboot or changing the policy resets counters.

</details>

### Changing ports

**Only for `--no-ws`.** Upgrade the network of an existing node without reinstalling, changing keys or running `--only update` (image update). Changing network or bindings recreates RemnaNode and **interrupts connections**. Disable any active shaper first. On verification failure the installer restores the previous configuration and managed Psiphon binding.

**Caddy on the same VPS with a profile listening on `0.0.0.0`:** keep bridge networking and publish only on loopback. Substitute the port from your profile. In this example use `127.0.0.1:27020` in Caddy, not the API port.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) \
  --only ports --inbound-ports local:27020/tcp
```

**Profile-driven ports without a list:** for new nodes use `--no-ws --inbound-ports host`. For existing nodes first apply a profile with `"listen": "127.0.0.1"` behind the proxy, then run:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) \
  --only ports --inbound-ports host
```

> [!WARNING]
> Host networking removes Docker's network isolation. Omitting `listen` or using `0.0.0.0` or `::` can expose an inbound to the internet **bypassing Caddy**. Migration refuses these bindings on a running Xray. This is not a permanent filter: review future profiles before applying them. Do not change a shared bridge profile to loopback; use `local:` or a separate profile.

For direct public access after switching to host, use the client IPv4 or `"listen": "env:REMNA_CLIENT_IP"` (B in `dual`). This IP is not available inside bridge containers. Use the variable instead of a fixed address when migrating to a second IP. Avoid the API port, `1080` with Psiphon, and other services' ports. Use `ss -lntup` and `--check`, not `docker port`. Specify `--shaper-ports` explicitly and update the list when inbounds change. To return to bridge, first switch to `none` with loopback inbounds, then restore the bridge `listen` setting and publish the required ports.

Switching from bridge to `host` via networking or the reinstall wizard requires a running Xray with a profile that can be checked. When changing publications with Xray running, the installer checks both public and local listeners. Apply a matching profile first.

**Public Docker bridge ports:** supply the entire list, including any `local:` entries you want to keep:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) \
  --only ports --inbound-ports 443/tcp,8443/udp
```

<details>
<summary><strong>Remove all client bindings and keep only the API</strong></summary>

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) \
  --only ports --inbound-ports none
```

</details>

### Converting from one IPv4 to two

1. Connect over SSH **to IP A** and open your provider's recovery console. Check `ip -br -4 addr`. If B has a separate NIC, the address must already be on it. Otherwise the script adds B to A's NIC.
2. **With nginx**, allow TCP `80` and `443` on B. Lower the DNS TTL in advance and point both hostnames at B before the move. **Without nginx**, allow the chosen client ports on B.
3. Supply your provider's address and prefix. You can omit `--client-prefix` if the address is already assigned to the interface.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) \
  --only second-ip --client-ip 192.0.2.20 --client-prefix 24
```

Moving nginx does not recreate RemnaNode. Moving published ports in `--no-ws` mode recreates the container. On success, run `--check`: the old address no longer accepts clients. On rollback, restore the A records to their original IP if you changed DNS.

### Replacing management IP A

If the provider changed the main IPv4 address, connect over SSH **to the new A** or use the provider console. The OS must already have the address configured persistently on the same NIC. Allow access to the new API endpoint only from the panel.

When both addresses use one NIC (for example, two `/32`s) but `ip -4 route get 1.1.1.1` shows B as `src`, confirm the override in the wizard or add `--override-source` to `--only replace-ip --mgmt-ip`. The script checks egress from A first, then changes only `src` of the single IPv4 default route for the **whole VPS**, not the gateway or SSH. `remna-source.service` reapplies it at boot. Verification failures trigger rollback. Keep the provider console open. If the saved A is already correct, fixing only the route does not recreate the node.

In `remnainstall` select **4 → 6 · Заменить основной IP A**. If you already selected **4 → 3** to change B, the installer reports the A mismatch and offers to move both together. The default is to cancel. With `--non-interactive`, specify the new A explicitly.

```bash
# A only. In single mode this also moves the client listener, using the OS prefix.
remnainstall --only replace-ip --mgmt-ip 192.0.2.11

# Or both addresses in dual mode. Supply B's prefix only if B is not in the OS yet.
remnainstall --only replace-ip --mgmt-ip 192.0.2.11 --client-ip 192.0.2.30 --client-prefix 32
```

**Moving A recreates RemnaNode and interrupts connections.** If the node already moved, use **4 → 8** to sync without a restart. A regular replacement moves the API binding and DIRECT egress to A. Changing only A on a `dual` node leaves B, its nginx listeners and the shaper configuration alone. The Docker bridge must be dedicated to the node; the subnet and gateway are preserved.

Update the node **Address** in Remnawave without changing its port. If the client address moved too, update DNS or the client endpoint. Xray may wait for the profile until the panel connects to the new API. Then run `remnainstall --check`. Rollback restores the configuration, not an address revoked by the provider.

### Replacing client IP B

On an existing `dual` node connect to **IP A** or use your provider's console. In `remnainstall` choose **4 → 3 · Заменить входящий IP B**. Supply an IPv4 allocated to this VPS. A, the node key, the profile and local outbounds stay unchanged. On older versions [update the local command](#managing-an-installed-node) with `--only cli` first.

If the provider already assigned the new IP on the same NIC, its prefix is detected:

```bash
remnainstall --only replace-ip --client-ip 192.0.2.30
```

Otherwise supply **your provider's prefix**, for example:

```bash
remnainstall --only replace-ip --client-ip 192.0.2.30 --client-prefix 32
```

- Allow the client ports on the new B at your provider first. Confirm that you are connected to A. The default answer is no. `--non-interactive` skips confirmation; changing two-NIC routes needs separate consent (`--configure-routing`).
- The installer moves `remna-address`, nginx or Docker bindings, the report and active shaper, including external ports, quota and exemptions. Counters restart. With nginx the container stays up. With public Docker bindings or `host`, **connections are interrupted**. In `host`, use `listen: env:REMNA_CLIENT_IP` for public traffic rather than a literal old IP. For `local:` or `none`, check your external Caddy bindings yourself; the installer does not edit them.
- On a separate NIC, preconfigured networking must persist in the OS. The installer can migrate static Netplan/ifupdown policies it previously configured if their unchanged `routing-*/stage` copy is available. When changing subnets, confirm B's gateway with the provider and add `--client-gateway IPv4` if needed. Moving to another NIC or using custom policies requires separate network configuration.
- **You control DNS.** Lower the TTL beforehand. After the move, point both nginx domains (or your client domain) at the new B and run `remnainstall --check`. Test an external connection. Until caches expire clients may reach the old IP where managed listeners have already stopped.
- Failures trigger rollback of this attempt. The old IP is not automatically removed from the OS; this cannot restore an address the provider already revoked. Review OS configuration and retire the unused binding before releasing the IP. Check dependent addresses before removing any primary address.

### Two network interfaces

The wizard identifies NICs by IP during a `dual` install or `--only second-ip`. It leaves working routes alone and asks before fixing incorrect ones. Unattended installs require `--configure-routing` to authorize changes.

> [!WARNING]
> Routing changes can interrupt SSH. Keep your provider's console open. The script does not restrict SSH or API access. If SSH listens on all addresses, restrict access on IP B separately.

On a node already using `dual` with two NICs:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --only routing
```

<details>
<summary><strong>Gateways, routing tables and the three-minute rollback timer</strong></summary>

- A keeps the main default route. B replies through B's gateway in a separate table, even if both NICs share a gateway. For different subnets without a known gateway for B, set `--client-gateway IPv4` using your provider's instructions.
- Automatic configuration supports static IPv4 with **Netplan and networkd** (one YAML file) or **ifupdown** (`auto` and `inet static`). Configure DHCP or custom policies in the OS beforehand. The installer stops on conflicting tables `1050`/`1058`, priorities `1058`/`1060` or ambiguous layouts.
- In `--no-ws` mode, Docker replies via B require a separate table, priority `1059` and mark `0x524d4e41` in `mangle`. Filter rules do not change.
- The installer saves the original file to `/opt/remna-install/routing-*/original`. For `50-cloud-init` and `50-cloud-init.yaml` it disables cloud-init network rewrites. It arms a three-minute rollback timer before applying changes.
- The installer checks route selection for both NICs and the host's public IP. Once network checks pass, it disarms the emergency timer so optional downloads can take longer than three minutes. Failed migrations before commit still roll back this attempt's routes, nginx configuration and added address. Fresh installs commit the network separately before installing the node.

</details>

### Optional components

Choose components in the wizard or run **one step** later. These commands change settings: adding mounts or applying resource limits may recreate the container.

Example for an installed node:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --only optimize
```

| Step after `--only` | What changes |
| :--- | :--- |
| `update` / `rollback` | [Change the RemnaNode image or restore the previous one](#updating-remnanode). |
| `shaper` | [Limit bandwidth per client IPv4](#per-ip-bandwidth-limits). |
| `replace-ip` | [Change management IP A or both addresses](#replacing-management-ip-a), [replace only B in dual mode](#replacing-client-ip-b). |
| `optimize` | BBR and `fq` where supported, buffers, limits and logs. |
| `warp` | WireGuard in Xray via [wgcf](https://github.com/ViRb3/wgcf). |
| `psiphon` | [Private SOCKS5](https://github.com/Chara-Freedom/vps-psiphon) on the Docker gateway or `127.0.0.1` in host mode. Requires `/dev/net/tun`. |
| `dns` | Check and configure [node DNS](#dns) through a supported manager. |
| `xanmod` | Install the XanMod LTS kernel from a temporary APT source. |

<details>
<summary><strong>WARP and Psiphon: which traffic uses them?</strong></summary>

Adding an outbound does not redirect all traffic. The basic profile defaults to `DIRECT` via IP A. Rules for `warp-out` and `psiphon-out` (TCP only) must precede the final `DIRECT` rule. If the local outbound is missing, its rule in the basic profile blocks the request. Never copy `xray-local` into the panel.

WARP registration implies acceptance of [Cloudflare's terms](https://www.cloudflare.com/application/terms/). To use a private wgcf file instead, pass `--warp-profile FILE`.

Reinstallation checks an existing Psiphon even if you did not request a fresh setup. If the wizard reports an incomplete Psiphon step after saving settings, do not reinstall the node again. Look for the failed check above the summary: service, timer (if enabled), SOCKS5 binding or external IPv4. Fix the cause, then run `remnainstall --only psiphon` (menu **5 → 2**) and `remnainstall --check`. An explicit `WATCHDOG=0` setting is preserved.

Once the node has passed verification and its settings have been saved, `remnainstall` is installed even if an optional component failed. `WATCHDOG=0` does not require a timer file. `--only warp` does not activate a saved Psiphon outbound without a SOCKS check.

If Xray is running, the script replaces `blackhole` placeholders without restarting it. Otherwise the outbounds load with the profile. `--check` only inspects them. For an existing node reporting a `psiphon-out` mismatch:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh) --only psiphon
```

The installer verifies SOCKS5 egress and repairs a stale local unauthenticated SOCKS target on `1080`. Network changes with `--only ports` also migrate configured Psiphon. Other active handlers are not replaced automatically. Only if the tag is reserved for this outbound, use `--only psiphon --replace-psiphon`. This interrupts connections using the replaced handler. Active WireGuard is not evicted. Run `--check` after the upgrade.

</details>

<details>
<summary><strong>ZRAM and XanMod: requirements and reboots</strong></summary>

`--zram` adds compressed swap to the optimization step on VPS instances with up to 2 GiB of RAM and no other swap. XanMod is optional and runs last, provided packages exist for your OS release.

Before installing a kernel, take a VPS snapshot and verify recovery console access. You need KVM/QEMU or Xen HVM/PVH, GRUB, `initramfs-tools`, Secure Boot disabled, at least 256 MiB in `/boot` and 1536 MiB on the filesystems hosting `/`, `/lib/modules` and `/var/cache/apt`.

Do not reboot if boot checks fail. The script asks for confirmation and never reboots in `--non-interactive` mode. After booting, check the running kernel with `--check`. To update it, repeat `--only xanmod`.

</details>

## FAQ

<details>
<summary><strong>Can I use just one IP or hostname?</strong></summary>

Both modes support one IP. nginx requires two different names, which can be in the same zone. `--no-ws` does not ask for hostnames. For HTTP-01 errors, check [DNS](#dns) and external access to `80/tcp`.

</details>

<details>
<summary><strong>Why does WS return 404 when the website works?</strong></summary>

A browser without the Upgrade header gets `404` on the WS path. Run `--check`. If it does not return `101`, compare the public path with `--summary` and check that the internal profile path is `/ws`.

</details>

<details>
<summary><strong>WS works but TCP doesn't. What should I check?</strong></summary>

Run `--check-tcp`. Paste a current TCP subscription link when prompted. Pressing Enter skips the VLESS data transfer test and checks only TLS and SNI.

</details>

<details>
<summary><strong>How do I rerun or automate installation?</strong></summary>

In `remnainstall` → **6 → 4** choose **1** to reuse saved settings (`--install`), **2** to edit them in the wizard (`--install --edit`), or **0** to go back. If the provider already removed your old A, choose **2**. Enter the new A assigned in the OS and check B. If Linux uses a different source address, the wizard offers to [pin A](#replacing-management-ip-a).

Enter keeps a suggested value. Edit the single-NIC `single`/`dual` layout, name, addresses, ports, Xray bindings or domains, WS path and email. The nginx / custom Xray mode and valid node key are retained. The wizard shows changes before applying; the default is **no**. Reinstallation may interrupt connections. Configure DNS for new domains first. After moving the API, update the node Address and port in the panel and run `remnainstall --check`.

State is in `/opt/remna-install`; Compose and `.env` are in `/opt/remnanode`. Normal reruns retain saved settings. Legacy installations use `--ws`. Do not delete state to change modes.

In `--non-interactive` mode, supply the options from `--help` and use `--secret-file` with just the key value in a mode `600` file. Never pass the key in arguments. Without `--ip-mode`, a separate `--client-ip` selects `dual`; otherwise the network defaults to `single`. The default mode is `--ws` with no optional components. With `--no-ws` and no port list only the API is published. The `--no-*` flags do not remove existing components.

</details>

<details>
<summary><strong>What is the difference between --profile and --only profile?</strong></summary>

Both commands are for nginx mode. `--profile` prints basic JSON. For a custom port pair, add `--ws-port PORT --tcp-port PORT`. Do not replace your routing rules with the template. `--only profile` migrates an older installation: it recreates the node, mounts the log directory and changes WS forwarding. Fresh installations do not need it.

</details>

<details>
<summary><strong>Xray cannot open /var/log/remnanode/access.log</strong></summary>

On an older node without the log directory, append `--only logs` to the [quick start command](#quick-start) and reapply the profile. Host logs are in `/opt/remnanode/logs`. Disable access logging after troubleshooting: it stores connection history.

</details>

<details>
<summary><strong>What if an optional step fails?</strong></summary>

If the script says the node settings were saved, fix the cause and rerun just that step with `--only`. For WARP, check outbound UDP. The installer skips kernel installation and reboot when an optional component fails. If you see a `.new` file, compare it with your manually edited configuration first.

</details>

---

**Found a bug?** [Open an issue](https://github.com/nellex/remna-install/issues/new?template=bug.yml) · [Source code](install.sh) · [Back to top](#quick-start)

Do not publish `.env`, IP addresses, domains, WS paths, keys, UUIDs, subscription links or full command output.
