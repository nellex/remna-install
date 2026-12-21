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

**remna-install** connects a VPS to an existing [Remnawave panel](https://docs.rw/overview/quick-start). It runs RemnaNode in Docker, not the panel or subscription page. Prompts are in Russian.

| Mode | Client connections |
| :--- | :--- |
| **`--ws`** (default) | nginx serves WebSocket and TCP/TLS on `443` with two hostnames. The installer issues and renews a Let's Encrypt certificate. |
| **`--no-ws`** | Only the TCP/UDP ports you choose for your Xray profile, or just the API. No nginx setup, hostnames, certificates or WS/TCP template. |

Both modes support BBR, WARP, Psiphon and either **`single`** (one IPv4 for everything) or **`dual`** (IP A for the API and `DIRECT` egress, IP B for clients).

## Quick start

Prepare [IPv4 and DNS](#requirements) on a **fresh node VPS**, not the panel server. Run as `root`:

```bash
curl -fsSL https://raw.githubusercontent.com/nellex/remna-install/main/install.sh -o ~/remna-install.sh &&
bash ~/remna-install.sh
```

This saves the [installer](install.sh) from `main` as `~/remna-install.sh`. To inspect it first, run just the first line without `&&`.

1. Press Enter to install nginx with WS and TCP/TLS or answer **no** to use your own profile.
2. Choose `1` for one IPv4 or `2` for two (default). Confirm the node name, addresses and API port. With nginx, enter three more ports, two hostnames and your email. Without nginx, specify only the ports to publish.
3. Choose [optional components](#optional-components) and paste `SECRET_KEY` without quotes or the `SECRET_KEY=` prefix. After applying your profile, run `bash ~/remna-install.sh --check`.

### Without nginx or WS

After downloading the script, start RemnaNode with network optimization (including BBR if supported), WARP and Psiphon:

```bash
bash ~/remna-install.sh --no-ws --optimize --warp --psiphon
```

`--warp` implies acceptance of [Cloudflare's terms](https://www.cloudflare.com/application/terms/). At the client ports prompt, press **Enter** (`none`) to publish only the API, or specify ports such as `443/tcp,8443/udp`. Docker binds each port on the client IP to the same container port. Your profile must configure its listeners and TLS. Do not publish internal services.

For unattended installs, use `--no-ws --inbound-ports 443/tcp,8443/udp`. Omitting the list publishes only the API. To **replace the entire list** later or remove all client bindings, choose one command:

```bash
bash ~/remna-install.sh --only ports --inbound-ports 443/tcp,8443/udp
bash ~/remna-install.sh --only ports --inbound-ports none
```

Changing the list recreates the container and interrupts connections. `--check` verifies port bindings and listeners, not your custom protocol. `--profile`, `--only profile` and `--check-tcp` require an nginx installation.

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

Without nginx:

```bash
bash ~/remna-install.sh --render ./node-direct --no-ws --ip-mode single \
  --name node02 --mgmt-ip 192.0.2.10 --inbound-ports 443/tcp,8443/udp --optimize
```

Open `panel-summary.md` in the new directory. Pick a new directory name for each run. Use your provider's actual prefix, not the example `/32`.

</details>

## Requirements

| Resource | Requirements |
| :--- | :--- |
| VPS | Fresh **Debian 12 (bookworm), Debian 13 (trixie)** or **Ubuntu 22.04 or newer** (including interim releases), `amd64`, systemd, Bash, `curl`, `iproute2`, `flock` and `root` access. No existing RemnaNode. `--ws` also requires a server without nginx. |
| Network | One public IPv4 for `single` or two distinct addresses for `dual`. IP A and its gateway must already be configured. If the provider gives IP B its own NIC, the OS must already have assigned IP B to it. Otherwise the installer adds IP B to A's NIC using the supplied prefix. |
| Panel | A running Remnawave panel and a node `SECRET_KEY`. No panel API token is required. |
| Outbound access | Working DNS and APT, access to GitHub, the Docker registry and external IP check services. `--ws` also requires Let's Encrypt. |

### Addresses and ports

<p align="center">
  <img src=".github/assets/routes.svg" width="100%" alt="Dual mode: the panel uses IP A for the RemnaNode API. On IP B, nginx terminates TLS and forwards WS and TCP to Xray. DIRECT exits via IP A." />
</p>

The diagram and table show **nginx mode**. In `single`, IP A and IP B are the same. With `--no-ws` only the API row applies: you choose your own client ports. Use unique `1–65535/tcp` or `1–65535/udp` pairs excluding the API port. Keep `1080` free for Psiphon.

| Bind address | TCP ports | Access |
| :--- | :--- | :--- |
| **IP A** | `2112` by default | Panel only. Restrict the API port to the panel's IP in your provider's firewall. |
| **IP B** (the same as IP A in `single`) | `80`, `443` | Public: HTTP-01 for certificate issuance and renewal, TLS for clients. These two ports are fixed. |
| **localhost** | `18080`, `27020`, `27021` by default | Internal nginx, WS and TCP listeners. Do not expose these ports publicly. |

All selected ports must be free before the first install. With `--ws`, you can change the API and internal ports in the wizard or with `--node-port`, `--http-port`, `--ws-port` and `--tcp-port`: they must be four distinct free TCP ports in `1024–65535`. Keep `1080` free for Psiphon. The installer does not restrict API access for you.

### DNS

During installation the script queries each resolver directly and configures **`8.8.8.8` → `1.1.1.1`** on the VPS. A single failure produces a warning. If both are unavailable, it leaves DNS untouched. If system resolution breaks after a change, it rolls the change back. This does not change client or Xray profile DNS.

With `systemd-resolved` it uses a `90-remna-install.conf` drop-in and the `~.` route. After a failure, the service may continue using the secondary server. For a regular `/etc/resolv.conf`, the original is backed up to `/opt/remna-install/resolv.conf.original`. Check third-party DNS managers before installation.

**With nginx only:** both names must resolve **only to the public client IPv4**: IP B in `dual` mode or the single IP A in `single` mode. If you use Cloudflare DNS, select **DNS only**. Remove `AAAA` records for these two names.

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
| `bash ~/remna-install.sh --summary` | Saved settings, port bindings and, with nginx, the external WS path. |
| `bash ~/remna-install.sh --profile` | Basic node JSON. For a custom port pair, add `--ws-port PORT --tcp-port PORT`. |
| `bash ~/remna-install.sh --check` | Routes, DNS, API, services, ports, outbounds, kernel and network queues. With nginx, also verifies hostnames, TLS and WS upgrade. `HTTP 101` does not validate the UUID. |
| `bash ~/remna-install.sh --check-tcp` | TLS and SNI. Paste a TCP link from the subscription to test data transfer over VLESS, or press Enter to skip that step. |

### Converting from one IPv4 to two

Check `ip -br -4 addr` first. If your provider added a second NIC for IP B, make sure the address is already on that NIC. Connect over SSH **to IP A**, not IP B, and open your provider's recovery console.

**With nginx**, point both hostnames at IP B. **Without nginx**, allow the selected ports on IP B. Moving the bindings recreates the container. Run:

```bash
bash ~/remna-install.sh --only second-ip --client-ip 192.0.2.20 --client-prefix 24
```

Without `--client-prefix`, the command succeeds only when IP B is already configured on the interface with the same prefix. In `--ws` mode, open TCP `80`/`443` for the new IP B in your provider's firewall beforehand and lower the DNS TTL if possible: after the switch the old IP no longer serves client ports. The script checks DNS, adds IP B, moves nginx to `IP B:80/443`, then checks TLS, the API and WebSocket. RemnaNode is not recreated. On failure before settings are committed, it restores the previous nginx configuration, removes the added IP and `remna-address` unit and reports the rollback; if DNS already pointed at the new address, switch the A records back to the old IP A. After a successful conversion, run `--check`.

### Two network interfaces

On a fresh `dual` install or during `--only second-ip`, the installer identifies NICs by their IP addresses, not by names such as `eth0` or `eth1`. It leaves working routes alone and prompts before fixing an incorrect setup. For unattended installs, explicitly allow routing changes with `--configure-routing`. For an existing `dual` node with two NICs, run:

```bash
bash ~/remna-install.sh --only routing
```

- A keeps the main default route. Replies from IP B use B's gateway in a separate table, even if both NICs share a gateway. If B's gateway is unknown and the subnets differ, supply the provider's gateway with `--client-gateway IPv4`.
- Supported configurations are static IPv4 with **Netplan and networkd** (one YAML file) or **ifupdown** (`auto` and `inet static`). The installer stops on conflicting tables `1050`/`1058`, priorities `1058`/`1060` or ambiguous layouts. Configure DHCP or custom policies in the OS beforehand.
- The installer backs up the original file to `/opt/remna-install/routing-*/original` and arms a three-minute rollback timer. It checks both route selections and the host's public IP. Failed migration checks roll back the current transaction. Fresh installs commit the network separately before installing the node.

> [!WARNING]
> Routing changes can interrupt SSH. For `50-cloud-init` and `50-cloud-init.yaml`, the installer disables cloud-init network rewrites. Keep the provider console available. Restrict SSH and API access yourself. In `--no-ws` mode, routing Docker replies through the second NIC reserves rule priority `1059` and mark `0x524d4e41` in `mangle` without changing filter rules. IP B needs its own routing table.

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

The installer stores its state in `/opt/remna-install`, and Compose and `.env` in `/opt/remnanode`. Reruns reuse the saved mode and ports. Legacy nodes use `--ws`. Switching between `--ws` and `--no-ws` on an installed node is not supported. Do not delete state to bypass these checks.

With `--non-interactive`, supply the settings listed by `--help` and pass `--secret-file` pointing to a mode `600` file containing just the key value. Do not put the key itself on the command line. Optional components are skipped unless requested. The `--no-*` flags do not uninstall existing components.

</details>

## FAQ

<details>
<summary><strong>Can I use one IP or one hostname?</strong></summary>

One IPv4 is supported: choose `single` mode, where the API, client ports and egress share one address. With nginx you need two hostnames for WS and TCP. `--no-ws` requires neither. `dual` mode requires two distinct IPv4 addresses. If DNS validation fails, compare the A records with the expected client address (IP B, or the single IP in `single` mode), check for AAAA records and allow time for propagation. For HTTP-01 errors, check that TCP port 80 on that address is reachable from the internet.

</details>

<details>
<summary><strong>Why does WS return 404 when the website works?</strong></summary>

A normal browser request to the WS path without an Upgrade header returns 404. Run `--check`: a successful WebSocket upgrade returns `101`. If it fails, compare the external path with `--summary` and check that the WS profile inbound uses `/ws` internally.

</details>

<details>
<summary><strong>Can I choose different ports?</strong></summary>

Yes. With `--no-ws`, set the API port and `--inbound-ports`. With nginx, the wizard asks for the API port (`2112`), internal nginx HTTP port (`18080`), WebSocket (`27020`) and TCP (`27021`); Enter keeps the default. For unattended runs use `--node-port`, `--http-port`, `--ws-port` and `--tcp-port`. All four ports must be free and distinct. WS and TCP ports belong to the Xray profile, so nodes sharing one profile must use the same pair. API and HTTP ports can be chosen independently per node.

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
