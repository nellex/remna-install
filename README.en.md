<p align="center">
  <img src=".github/assets/banner.svg" width="100%" alt="remna-install — Remnawave Node installer for Debian 13 amd64 with two IPv4 addresses" />
</p>

<p align="center">
  <a href="README.md">Русский</a> · <strong>English</strong>
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> &nbsp;·&nbsp;
  <a href="#requirements">Requirements</a> &nbsp;·&nbsp;
  <a href="#panel-setup">Panel setup</a> &nbsp;·&nbsp;
  <a href="#usage">Usage</a> &nbsp;·&nbsp;
  <a href="#faq">FAQ</a>
</p>

**remna-install** connects a dedicated VPS to an existing [Remnawave panel](https://docs.rw/overview/quick-start). One address handles management and outbound traffic, the other accepts clients. WebSocket and TCP share port `443` on separate hostnames.

The script installs RemnaNode in Docker, configures nginx, issues a single Let's Encrypt certificate for both names and enables automatic renewal. It does not install a panel or subscription page. The interactive prompts are in Russian.

## Quick start

Prepare [two IPv4 addresses and DNS](#requirements) on a **fresh node VPS**, not the panel server. Run as `root`:

```bash
curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh -o ~/remna-install.sh &&
bash ~/remna-install.sh
```

This saves the [installer](install.sh) from `main` as `~/remna-install.sh`. To inspect it first, run just the first line without `&&`.

1. Enter the node name, confirm **IP A**, then enter **IP B** and its prefix if prompted. The default API port is `2112`.
2. Provide both hostnames without `https://` and a Let's Encrypt email address. Choose [optional components](#optional-components) and paste the node's `SECRET_KEY` value from the panel without quotes or the `SECRET_KEY=` prefix.
3. Use the resulting table to [configure the node and two hosts](#panel-setup). Once the settings take effect, run `bash ~/remna-install.sh --check`.

> [!WARNING]
> Both `SECRET_KEY` and `vless://` links are visible as you type. Keep them out of recordings and screenshots. Press `Ctrl+U` to clear the line before pressing Enter.

<details>
<summary><strong>Preview the configuration without installing anything</strong></summary>

After downloading the script, use `--render` to create a **new** directory with nginx and Compose files and a panel setup table. This mode needs no root privileges, network access or node key. It does not change services. The addresses below are reserved for documentation.

```bash
bash ~/remna-install.sh --render ./node-preview \
  --name node01 --mgmt-ip 192.0.2.10 --client-ip 192.0.2.20 \
  --client-prefix 32 --interface eth0 --node-port 2112 \
  --ws-domain ws.example.com --tcp-domain tcp.example.com \
  --email admin@example.com
```

Open `node-preview/panel-summary.md`. Pick a new directory name for each run. Use your provider's actual prefix, not the example `/32`.

</details>

## Requirements

| Resource | Requirements |
| :--- | :--- |
| VPS | Fresh **Debian 13 (trixie), amd64**, systemd, Bash, `curl`, `iproute2`, `flock` and `root` access. No existing third-party nginx or RemnaNode installation. |
| Network | Two distinct public IPv4 addresses on the **same interface**. IP A must already be configured. Your provider must assign IP B and supply its prefix if it is not on the interface yet. |
| Panel | A running Remnawave panel and a node `SECRET_KEY`. No panel API token is required. |
| Outbound access | Working DNS and APT, access to GitHub, the Docker registry, Let's Encrypt and external IP check services. |

### Addresses and ports

<p align="center">
  <img src=".github/assets/routes.svg" width="100%" alt="The panel uses IP A for the RemnaNode API. On IP B, nginx terminates TLS and forwards WS and TCP to Xray. DIRECT exits via IP A." />
</p>

| Bind address | TCP ports | Access |
| :--- | :--- | :--- |
| **IP A** | `2112` by default | Panel only. Restrict the API port to the panel's IP in your provider's firewall. |
| **IP B** | `80`, `443` | Public: HTTP-01 for certificate issuance and renewal, TLS for clients. |
| **localhost** | `18080`, `27020`, `27021` | Internal nginx, WS and TCP listeners. Do not expose these ports publicly. |

All listed ports must be free before the first install. You can choose another unused API port in `1024–65535`, except the internal ports above. Keep `1080` free for Psiphon. The installer does not restrict API access for you.

### DNS

Both names must resolve **only to IP B**. If you use Cloudflare DNS, select **DNS only**. Remove `AAAA` records for these two names.

| Example name | Type | Value |
| :--- | :---: | :--- |
| `ws.example.com` | A | `192.0.2.20` (IP B) |
| `tcp.example.com` | A | `192.0.2.20` (IP B) |

> [!NOTE]
> Both certificate names will appear in public [Certificate Transparency logs](https://letsencrypt.org/docs/ct-logs/). Two subdomains of the same domain are fine.

## Panel setup

**Once for all compatible nodes.** If you do not have a shared Config Profile, run `bash ~/remna-install.sh --profile` and create one from the output. This is a basic template, not an export from the panel. If you already have a compatible profile, reuse it instead of overwriting your routing rules.

**For each node.** Run `bash ~/remna-install.sh --summary`. In **Nodes**, use IP A and the chosen Node Port. Assign the profile, enable both inbounds and grant the appropriate squad access to them. In **Hosts**, assign two hosts to this node:

| Field | WebSocket | TCP |
| :--- | :--- | :--- |
| Inbound | `SHARED-WS` | `SHARED-TCP` |
| Address, SNI, Host | WS hostname | TCP hostname |
| Port / Security Layer | `443` / `TLS` | `443` / `TLS` |
| Path | **External path from `--summary`** | Empty |
| ALPN | `http/1.1` | Empty |
| Fingerprint | `firefox` | `firefox` |
| Flow / Allow insecure | Empty / off | Empty / off |

nginx terminates TLS and rewrites the external WS path to `/ws` internally. Both hosts need **TLS** even though the Xray inbounds use `security: none`. The report includes Mux settings for Xray JSON clients. Use **Mux**, not **Sockopt**.

Refresh your subscription after changing the hosts. Test both connections from a client app.

## Usage

Run these commands on the same node. Use `--help` for the full option list. The script stays at the path you downloaded it to.

| Command | What it checks or displays |
| :--- | :--- |
| `bash ~/remna-install.sh --summary` | Saved panel setup table, including the external WS path. |
| `bash ~/remna-install.sh --check` | Services, DNS, TLS, container egress, ports, WS upgrade, kernel and network queues. `HTTP 101` does not validate the UUID. |
| `bash ~/remna-install.sh --check-tcp` | TLS and SNI. Paste a TCP link from the subscription to test data transfer over VLESS, or press Enter to skip that step. |

### Optional components

Select a component during installation or run **one** of the following commands later. These commands **change settings**. Plan for a brief interruption: applying limits or adding mounts can recreate the container.

| Component | On an installed node | Effect |
| :--- | :--- | :--- |
| WARP | `bash ~/remna-install.sh --only warp` | WireGuard in Xray. Registration via [wgcf](https://github.com/ViRb3/wgcf) implies acceptance of [Cloudflare's terms](https://www.cloudflare.com/application/terms/). |
| Psiphon | `bash ~/remna-install.sh --only psiphon` | [Private SOCKS5](https://github.com/Chara-Freedom/vps-psiphon) on the Docker gateway. Requires `/dev/net/tun`. Use TCP in Xray rules. |
| Network | `bash ~/remna-install.sh --only optimize` | BBR and `fq` where supported, buffers, limits and log settings. Add `--zram` for compressed swap on VPS instances with up to 2 GiB of RAM and no configured swap. |
| Kernel | `bash ~/remna-install.sh --only xanmod` | XanMod LTS from a temporary APT source. An optional final step, not required for a standard installation. |

**Adding an outbound does not reroute all traffic.** `DIRECT` via IP A is the default. Restart Xray from the panel after changing local outbounds. Place rules for `warp-out` or `psiphon-out` **before** the final `DIRECT` rule in the server profile. Requests matching an unavailable outbound are blocked. Never copy `xray-local` into the panel.

<details>
<summary><strong>Before installing XanMod</strong></summary>

You need KVM/QEMU or Xen HVM/PVH, GRUB, `initramfs-tools`, Secure Boot disabled and access to a recovery console. The installer checks for at least 256 MiB free in `/boot` and at least 1536 MiB on the filesystems hosting `/`, `/lib/modules` and `/var/cache/apt`.

Take a VPS snapshot first. Do not reboot if the boot checks fail. The script asks for confirmation before rebooting and never reboots in `--non-interactive` mode. After booting, run `--check` and confirm the running kernel. Run `--only xanmod` again to update XanMod.

</details>

<details>
<summary><strong>Reruns and automation</strong></summary>

The installer stores its state in `/opt/remna-install`, and Compose and `.env` in `/opt/remnanode`. Reruns reuse saved settings, including the API port and WS path. They do not migrate the node to another address or change its hostnames. Do not delete state to bypass these checks.

With `--non-interactive`, supply the settings listed by `--help` and pass `--secret-file` pointing to a mode `600` file containing just the key value. Do not put the key itself on the command line. Optional components are skipped unless requested. The `--no-*` flags do not uninstall existing components.

</details>

## FAQ

<details>
<summary><strong>Can I use one IP or one hostname?</strong></summary>

No. The installer requires two distinct IPv4 addresses and two different names. If DNS validation fails, compare the A records with IP B, check for AAAA records and allow time for propagation. For HTTP-01 errors, check that TCP port 80 on IP B is reachable from the internet.

</details>

<details>
<summary><strong>Why does WS return 404 when the website works?</strong></summary>

A normal browser request to the WS path without an Upgrade header returns 404. Run `--check`: a successful WebSocket upgrade returns `101`. If it fails, compare the external path with `--summary` and check that `SHARED-WS` uses `/ws` internally.

</details>

<details>
<summary><strong>WS works but TCP does not. What should I check?</strong></summary>

Enable TLS on the TCP host, set SNI to the TCP hostname, leave Flow empty and grant the squad access to `SHARED-TCP`. Without the correct SNI, nginx sends the connection to HTTP instead of the TCP inbound. Run `--check-tcp` with a current link.

</details>

<details>
<summary><strong>What is the difference between --profile and --only profile?</strong></summary>

`--profile` just prints JSON. `--only profile` **migrates an older installation managed by this script**. It recreates the node, mounts the log directory and changes WS forwarding. Prepare the profile in the panel first. After migration, assign it and update host bindings. WS will be unavailable until then. Fresh installations do not need this step.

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
