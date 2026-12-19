<p align="center">
  <img src=".github/assets/banner.svg" width="100%" alt="remna-install — Remnawave Node installer for Debian 12/13 and Ubuntu 22.04+ amd64 with one or two IPv4 addresses" />
</p>

<p align="center">
  <a href="README.md">Русский</a> · <strong>English</strong>
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> &nbsp;·&nbsp;
  <a href="#requirements">Requirements</a> &nbsp;·&nbsp;
  <a href="#usage">Usage</a> &nbsp;·&nbsp;
  <a href="#faq">FAQ</a>
</p>

**remna-install** connects a dedicated VPS to an existing [Remnawave panel](https://docs.rw/overview/quick-start). Two network modes are available:

- **`single`** — one public IPv4 handles the panel API, client `80`/`443` and the `DIRECT` egress. Suitable for VPS instances with only one address.
- **`dual`** — IP A handles the API and egress, while a separate IP B accepts clients. A single-IP installation can later be safely converted to dual with `--only second-ip`.

WebSocket and TCP share port `443` on separate hostnames. The script installs RemnaNode in Docker, configures nginx, issues a single Let's Encrypt certificate for both names and enables automatic renewal. It does not install a panel or subscription page. The interactive prompts are in Russian.

## Quick start

Prepare [IPv4 and DNS](#requirements) on a **fresh node VPS**, not the panel server. Run as `root`:

```bash
curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh -o ~/remna-install.sh &&
bash ~/remna-install.sh
```

This saves the [installer](install.sh) from `main` as `~/remna-install.sh`. To inspect it first, run just the first line without `&&`.

1. Choose the network mode: `1` for one IPv4 (`single`), `2` for two IPv4 addresses (`dual`, the default). Enter the node name and confirm **IP A**. In `dual` mode, also enter **IP B** and its prefix if prompted. Set four ports: RemnaNode API (`2112` by default), internal nginx HTTP (`18080`), WebSocket (`27020`) and TCP (`27021`). Press Enter to keep a default. Nodes sharing a profile must use the same WS and TCP ports.
2. Provide both hostnames without `https://` and a Let's Encrypt email address. Choose [optional components](#optional-components) and paste the node's `SECRET_KEY` value from the panel without quotes or the `SECRET_KEY=` prefix.
3. At the end, the installer prints the parameter table for the panel. Once the node is configured in the panel, run `bash ~/remna-install.sh --check`.

> [!WARNING]
> Both `SECRET_KEY` and `vless://` links are visible as you type. Keep them out of recordings and screenshots. Press `Ctrl+U` to clear the line before pressing Enter.

<details>
<summary><strong>Preview the configuration without installing anything</strong></summary>

After downloading the script, use `--render` to create a **new** directory with nginx and Compose files and a panel setup table. This mode needs no root privileges, network access or node key. It does not change services. The addresses below are reserved for documentation. For `single`, add `--ip-mode single` and omit `--client-ip`; in `--non-interactive`, omitting `--ip-mode` selects `dual` when a separate `--client-ip` is supplied and `single` otherwise.

```bash
bash ~/remna-install.sh --render ./node-preview \
  --name node01 --ip-mode dual --mgmt-ip 192.0.2.10 --client-ip 192.0.2.20 \
  --client-prefix 32 --interface eth0 \
  --node-port 2112 --http-port 18080 --ws-port 27020 --tcp-port 27021 \
  --ws-domain ws.example.com --tcp-domain tcp.example.com \
  --email admin@example.com
```

Open `node-preview/panel-summary.md`. Pick a new directory name for each run. Use your provider's actual prefix, not the example `/32`.

</details>

## Requirements

| Resource | Requirements |
| :--- | :--- |
| VPS | Fresh **Debian 12 (bookworm), Debian 13 (trixie)** or **Ubuntu 22.04 or newer** (including interim releases), `amd64`, systemd, Bash, `curl`, `iproute2`, `flock` and `root` access. No existing third-party nginx or RemnaNode installation. |
| Network | One public IPv4 for `single` or two distinct addresses for `dual`. IP A and its gateway must already be configured. If the provider gives IP B its own NIC, the OS must already have assigned IP B to it. Otherwise the installer adds IP B to A's NIC using the supplied prefix. |
| Panel | A running Remnawave panel and a node `SECRET_KEY`. No panel API token is required. |
| Outbound access | Working DNS and APT, access to GitHub, the Docker registry, Let's Encrypt and external IP check services. |

### Addresses and ports

<p align="center">
  <img src=".github/assets/routes.svg" width="100%" alt="Dual mode: the panel uses IP A for the RemnaNode API. On IP B, nginx terminates TLS and forwards WS and TCP to Xray. DIRECT exits via IP A." />
</p>

The diagram above shows `dual` mode. In `single` mode, IP A and IP B are the same public address, and it also serves client ports `80`/`443`.

| Bind address | TCP ports | Access |
| :--- | :--- | :--- |
| **IP A** | `2112` by default | Panel only. Restrict the API port to the panel's IP in your provider's firewall. |
| **IP B** (the same as IP A in `single`) | `80`, `443` | Public: HTTP-01 for certificate issuance and renewal, TLS for clients. These two ports are fixed. |
| **localhost** | `18080`, `27020`, `27021` by default | Internal nginx, WS and TCP listeners. Do not expose these ports publicly. |

All ports must be free before the first install. You can change the API and internal ports in the wizard or with `--node-port`, `--http-port`, `--ws-port` and `--tcp-port`: they must be four distinct free TCP ports in `1024–65535`. Keep `1080` free for Psiphon. The installer does not restrict API access for you.

### DNS

During installation the script queries each resolver directly and configures **`8.8.8.8` → `1.1.1.1`** on the VPS. A single failure produces a warning. If both are unavailable, it leaves DNS untouched. If system resolution breaks after a change, it rolls the change back. This does not change client or Xray profile DNS.

With `systemd-resolved` it uses a `90-remna-install.conf` drop-in and the `~.` route. After a failure, the service may continue using the secondary server. For a regular `/etc/resolv.conf`, the original is backed up to `/opt/remna-install/resolv.conf.original`. Check third-party DNS managers before installation.

Both names must resolve **only to the public client IPv4**: IP B in `dual` mode or the single IP A in `single` mode. If you use Cloudflare DNS, select **DNS only**. Remove `AAAA` records for these two names.

| Example name | Type | Value |
| :--- | :---: | :--- |
| `ws.example.com` | A | `192.0.2.20` (IP B in `dual`) or `192.0.2.10` (single IP in `single`) |
| `tcp.example.com` | A | `192.0.2.20` (IP B in `dual`) or `192.0.2.10` (single IP in `single`) |

> [!NOTE]
> Both certificate names will appear in public [Certificate Transparency logs](https://letsencrypt.org/docs/ct-logs/). Two subdomains of the same domain are fine.

## Usage

Run these commands on the same node. Use `--help` for the full option list. The script stays at the path you downloaded it to.

| Command | What it checks or displays |
| :--- | :--- |
| `bash ~/remna-install.sh --summary` | Saved panel setup table, including the selected ports and external WS path. |
| `bash ~/remna-install.sh --profile` | Basic node JSON. For a custom port pair, add `--ws-port PORT --tcp-port PORT`. |
| `bash ~/remna-install.sh --check` | Routes on both NICs, DNS servers and their order, hostnames, services, TLS, container egress, ports, WS upgrade, active Xray outbounds, kernel and network queues. `HTTP 101` does not validate the UUID. |
| `bash ~/remna-install.sh --check-tcp` | TLS and SNI. Paste a TCP link from the subscription to test data transfer over VLESS, or press Enter to skip that step. |

### Converting from one IPv4 to two

Check `ip -br -4 addr` first. If your provider added a second NIC for IP B, make sure the address is already on that NIC. Connect over SSH **to IP A**, not IP B, and open your provider's recovery console.

Point the A records of **both** hostnames at the new IP B, then run:

```bash
bash ~/remna-install.sh --only second-ip --client-ip 192.0.2.20 --client-prefix 24
```

Without `--client-prefix`, the command succeeds only when IP B is already configured on the interface with the same prefix. Open TCP `80`/`443` for the new IP B in your provider's firewall beforehand and lower the DNS TTL if possible: after the switch the old IP no longer serves client ports. The script checks DNS, adds IP B, moves nginx to `IP B:80/443`, then checks TLS, the API and WebSocket. RemnaNode is not recreated. On failure before settings are committed, it restores the previous nginx configuration, removes the added IP and `remna-address` unit and reports the rollback; if DNS already pointed at the new address, switch the A records back to the old IP A. After a successful conversion, run `--check`.

### Two network interfaces

On a fresh `dual` install or during `--only second-ip`, the installer identifies NICs by their IP addresses, not by names such as `eth0` or `eth1`. It leaves working routes alone and prompts before fixing an incorrect setup. For unattended installs, explicitly allow routing changes with `--configure-routing`. For an existing `dual` node with two NICs, run:

```bash
bash ~/remna-install.sh --only routing
```

- A keeps the main default route. Replies from IP B use B's gateway in a separate table, even if both NICs share a gateway. If B's gateway is unknown and the subnets differ, supply the provider's gateway with `--client-gateway IPv4`.
- Supported configurations are static IPv4 with **Netplan and networkd** (one YAML file) or **ifupdown** (`auto` and `inet static`). The installer stops on conflicting tables `1050`/`1058`, priorities `1058`/`1060` or ambiguous layouts. Configure DHCP or custom policies in the OS beforehand.
- The installer backs up the original file to `/opt/remna-install/routing-*/original` and arms a three-minute rollback timer. It checks both route selections and the host's public IP. Failed migration checks roll back the current transaction. Fresh installs commit the network separately before installing the node.

> [!WARNING]
> Routing changes can interrupt SSH. For `50-cloud-init` and `50-cloud-init.yaml`, the installer disables cloud-init network rewrites. Keep the provider console available. SSH and firewall settings are not changed: if SSH listens on all addresses, restrict access on IP B separately.

### Optional components

Select a component during installation or run **one** of the following commands later. These commands **change settings**. Plan for a brief interruption: applying limits or adding mounts can recreate the container.

| Component | On an installed node | Effect |
| :--- | :--- | :--- |
| System DNS | `bash ~/remna-install.sh --only dns` | Test and persist `8.8.8.8` followed by `1.1.1.1` without recreating the node. |
| WARP | `bash ~/remna-install.sh --only warp` | WireGuard in Xray. Registration via [wgcf](https://github.com/ViRb3/wgcf) implies acceptance of [Cloudflare's terms](https://www.cloudflare.com/application/terms/). |
| Psiphon | `bash ~/remna-install.sh --only psiphon` | [Private SOCKS5](https://github.com/Chara-Freedom/vps-psiphon) on the Docker gateway. Requires `/dev/net/tun`. Use TCP in Xray rules. |
| Network | `bash ~/remna-install.sh --only optimize` | BBR and `fq` where supported, buffers, limits and log settings. Add `--zram` for compressed swap on VPS instances with up to 2 GiB of RAM and no configured swap. |
| Kernel | `bash ~/remna-install.sh --only xanmod` | XanMod LTS from a temporary APT source. An optional final step, not required for a standard installation. If XanMod publishes no packages for your Debian/Ubuntu release, the step stops with a message. |

**Adding an outbound does not reroute all traffic.** `DIRECT` via IP A is the default. Place rules for `warp-out` or `psiphon-out` **before** the final `DIRECT` rule in the server profile. Requests matching an unavailable outbound are blocked. Never copy `xray-local` into the panel.

If Xray is already running, the installer replaces `blackhole` placeholders without restarting it. If no profile is assigned yet, Xray will load the outbounds on startup. `--check` compares the running outbounds with local settings without making changes. To repair a stale placeholder on an older installation, run `--only warp` or `--only psiphon` with the updated script. If the same tag already has a different live outbound, review its settings before restarting Xray from the panel to replace it.

<details>
<summary><strong>Before installing XanMod</strong></summary>

You need KVM/QEMU or Xen HVM/PVH, GRUB, `initramfs-tools`, Secure Boot disabled and access to a recovery console. The installer checks for at least 256 MiB free in `/boot` and at least 1536 MiB on the filesystems hosting `/`, `/lib/modules` and `/var/cache/apt`.

Take a VPS snapshot first. Do not reboot if the boot checks fail. The script asks for confirmation before rebooting and never reboots in `--non-interactive` mode. After booting, run `--check` and confirm the running kernel. Run `--only xanmod` again to update XanMod.

</details>

<details>
<summary><strong>Reruns and automation</strong></summary>

The installer stores its state in `/opt/remna-install`, and Compose and `.env` in `/opt/remnanode`. Reruns reuse saved settings, including all four ports and the WS path. They do not migrate the node to another address or change its hostnames. Do not delete state to bypass these checks.

With `--non-interactive`, supply the settings listed by `--help` and pass `--secret-file` pointing to a mode `600` file containing just the key value. Do not put the key itself on the command line. Optional components are skipped unless requested. The `--no-*` flags do not uninstall existing components.

</details>

## FAQ

<details>
<summary><strong>Can I use one IP or one hostname?</strong></summary>

One IPv4 is supported: choose `single` mode, where the API, client `80`/`443` and egress share one address. One hostname is still not enough: two distinct names are required for WS and TCP. `dual` mode requires two distinct IPv4 addresses. If DNS validation fails, compare the A records with the expected client address (IP B, or the single IP in `single` mode), check for AAAA records and allow time for propagation. For HTTP-01 errors, check that TCP port 80 on that address is reachable from the internet.

</details>

<details>
<summary><strong>Why does WS return 404 when the website works?</strong></summary>

A normal browser request to the WS path without an Upgrade header returns 404. Run `--check`: a successful WebSocket upgrade returns `101`. If it fails, compare the external path with `--summary` and check that the WS profile inbound uses `/ws` internally.

</details>

<details>
<summary><strong>Can I choose different ports?</strong></summary>

Yes. The wizard asks for the API port (`2112`), internal nginx HTTP port (`18080`), WebSocket (`27020`) and TCP (`27021`); Enter keeps the default. For unattended runs use `--node-port`, `--http-port`, `--ws-port` and `--tcp-port`. All four ports must be free and distinct. WS and TCP ports belong to the Xray profile, so nodes sharing one profile must use the same pair. API and HTTP ports can be chosen independently per node.

</details>

<details>
<summary><strong>WS works but TCP does not. What should I check?</strong></summary>

Compare the TCP settings from `--summary` with the node settings in the panel, then run `--check-tcp` with a current link.

</details>

<details>
<summary><strong>What is the difference between --profile and --only profile?</strong></summary>

`--profile` just prints the basic JSON. Use `--ws-port` and `--tcp-port` for a custom port pair. `--only profile` **migrates an older installation managed by this script**. It recreates the node, mounts the log directory and changes WS forwarding. Panel setup is not part of the public documentation. Fresh installations do not need this step.

</details>

<details>
<summary><strong>Xray cannot open /var/log/remnanode/access.log</strong></summary>

If an older installation lacks the directory, run `bash ~/remna-install.sh --only logs` and reapply the profile. The host log directory is `/opt/remnanode/logs`. Avoid leaving access logs enabled unnecessarily: they retain connection history.

</details>

<details>
<summary><strong>What if an optional step fails?</strong></summary>

If the installer says it saved the node settings, fix the reported problem and retry just the failed step with `--only`. For example, check outbound UDP connectivity for WARP. The installer skips the kernel step and reboot when an optional component fails. If you see a `.new` file, compare it with your manually edited configuration first.

</details>

---

[Report an issue](https://github.com/nellex/remna-install/issues/new?template=bug.yml) · [Source code](install.sh) · [Back to top](#quick-start)

Include the failing stage and error message in public issues. Redact IPs, domains, WS paths, keys, UUIDs and subscription links.
