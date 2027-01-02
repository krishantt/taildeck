<p align="center"><img src="assets/TailDeck.png" width="116" alt="TailDeck"></p>

<h1 align="center">TailDeck</h1>

<p align="center">Connect to multiple Tailscale and Headscale networks from one Mac app.</p>

<p align="center"><a href="https://github.com/krishantt/taildeck/releases/latest">Download</a> · <a href="#install">Install</a> · <a href="#how-routing-works">How routing works</a> · <a href="https://github.com/krishantt/taildeck/issues">Report an issue</a></p>

Keep your home NAS and work server connected at the same time. Use their full MagicDNS names in Terminal, Finder or your browser, even when both networks assign the same Tailscale IP.

- Switch each network independently or toggle all of them together.
- Sign in through Tailscale or connect to a custom HTTPS control server.
- Search every device in one window. Select a device to copy its addresses, test latency and see whether the path is direct or relayed.
- Open a device in your browser, Terminal or Finder without typing its name.
- Switch networks and copy device names from the menu bar without opening the window.
- Keep using the official Tailscale app if you like. TailDeck reuses its signed-in account without registering another node for that network.

## Install

**Apple silicon · macOS 14 or later · Administrator access for installation and new custom DNS domains**

This early release is ad hoc signed. The installer is unsigned and the release is not notarized by Apple. macOS may block installation. Review the source and the [release checksums](https://github.com/krishantt/taildeck/releases/latest) before approving software that installs a privileged helper.

### Homebrew

```sh
# On older Homebrew versions without brew trust, skip the trust command.
brew tap krishantt/tap
brew trust --cask krishantt/tap/taildeck
brew install --cask krishantt/tap/taildeck
open -a TailDeck
```

### Download

Open the [latest release](https://github.com/krishantt/taildeck/releases/latest). Download the standalone PKG or open the DMG and run the installer inside. Both install the same app and helper. Open **TailDeck** from Applications. Closing its window leaves it running in the menu bar, under the triangle of dots.

## Connect your networks

1. Click **Add tailnet** and choose **Sign in with Tailscale** and complete sign-in in your browser. For Headscale, choose **Custom server**, enter your server URL and optionally choose a display name.
2. Repeat for a different network. Each TailDeck-managed profile registers a new device using your Mac’s local hostname. If the official app is already signed in, its network appears automatically as **Primary**.
3. Select a device in the sidebar and copy its full name. For example, you could run both commands from the same Mac.

```sh
ssh user@nas.home.ts.net
curl https://dashboard.work.ts.net
```

Use your actual device names. **Open in browser**, **SSH** and **File sharing** on a device’s page open its full name in the matching app. SSH uses your Mac user name unless `~/.ssh/config` sets another. Select a device and choose **Test connectivity** to ping the peer on the selected network and check its full name through macOS DNS. Enter an optional TCP port such as 22 or 443 to check whether a connection opens. For managed devices, the DNS check looks for a TailDeck synthetic address. It cannot verify the identity of the remote service. TCP checks are skipped on DNS failure or a blocked name.

The **All** switch includes the native account. Turn on **Open at Login** in **TailDeck > Settings** to start TailDeck in the menu bar when you sign in to macOS. TailDeck remembers which managed profiles were on and reconnects them whenever the app launches. Quitting TailDeck stops only the sessions it started. TailDeck notifies you when a managed network stops unexpectedly or needs you to sign in again. macOS asks for permission the first time. Choose **Rename** on a network’s page to change the name TailDeck shows for it. Deleting a profile removes it from TailDeck but retains its local sign-in files and remote device registration.

## How routing works

One root-owned launchd helper configures a shared virtual interface and temporary split DNS for connected peers. The app runs a separate userspace Tailscale daemon for each managed profile. TCP and outbound UDP forwarding run under your user account. The helper releases the interface and DNS settings when the routing session closes. Reconnecting to an approved domain does not require another password.

TailDeck maps full peer names to synthetic addresses in `198.19.0.0/16` so overlapping IPs reach the right network. For unambiguous peer IPv4 addresses in `100.64.0.0/10` (excluding `100.100.100.100`), TailDeck also installs per-peer `/32` host routes so direct TCP and UDP connections work without affecting ISP CGNAT addresses or non-overlapping peers on the native Tailscale app. Private MagicDNS suffixes (`*.ts.net`, `*.internal`, `home.arpa`, and single-label suffixes such as `lan`) are also added as temporary search domains so short names work. Existing Wi-Fi, ISP and VPN search domains coexist with TailDeck. When two devices share a short name, TailDeck marks them and temporarily uses a local search suffix (`taildeck.invalid`) for unique private names only. Select a marked device to copy its full name. Other resolvers can still answer short names first, so use full names when the destination matters. If two networks advertise the same full name, TailDeck skips that name and keeps unrelated routes active. A native resolver may still answer the conflicting name. Avoid conflicts with other VPNs using `198.19.0.0/16`.

| Supported | Outside the current scope |
| --- | --- |
| TCP and UDP services using full names, short names (for private suffixes), or direct peer IPs | Inbound listeners, multicast and ICMP |
| Private IPv4 subnets advertised by a managed network, when you turn them on | Public and IPv6 routes, and exit nodes on managed networks |
| macOS system DNS and search domains | Short names for public-looking custom domains and apps that bypass system DNS |
| IPv6-only devices, by name, from apps that use IPv4 | Connecting to a managed device’s IPv6 address |
| Full peer names such as `nas.home.ts.net`, `db.work.internal` and `git.vpn.example.org` | Direct IP routing to a managed device whose IP is also used on another connected network |

### Subnet routes

A subnet router lets a tailnet reach private addresses that are not Tailscale devices, such as a database at `10.1.11.227`. Select a network and turn on **Use subnet routes** to reach those addresses from any app on your Mac. The setting is off by default and applies to that network only. The network’s administrators choose which ranges are advertised, and its access policy still decides which addresses and ports you can use.

TailDeck lists the private IPv4 ranges the network advertises. It skips a range that overlaps your local network, one that another active network also offers, or one another VPN already routes, and shows why. Names that public DNS resolves to an address in the range work too. TailDeck does not configure the network’s private DNS servers.

If you previously ran `tailscale set --accept-routes` against a profile, TailDeck leaves that preference alone until you use the switch.

### Exit nodes

Select the **Primary** network and pick a device under **Exit node** to send this Mac’s internet traffic through it. **Allow local network access** keeps printers and other nearby devices reachable. TailDeck changes these settings in the official Tailscale app, follows changes you make there and never picks an exit node for you. If the exit node goes offline, TailDeck shows a warning and leaves your choice in place.

Exit nodes on TailDeck-managed networks are not supported.

### UDP for managed profiles

Use a device’s full MagicDNS name for outbound UDP, especially when networks share an IP. Direct IPv4 works for unambiguous peers. UDP targets must be peer addresses in `100.64.0.0/10` or `fd7a:115c:a1e0::/48`, or addresses in an active subnet route. Each flow uses the selected profile’s SOCKS5 relay and closes when its route changes or after 90 seconds idle. The router allows 256 simultaneous UDP associations and drops payloads larger than 8,182 bytes. The optional port test in device details checks TCP only.

### Custom DNS domains

TailDeck reads the MagicDNS suffix from the connected network. Standard `network.ts.net` and `network.internal` names and existing installer-approved suffixes work automatically. For a custom suffix such as `vpn.example.org`, `home.arpa` or `lan`, TailDeck first asks for your trust and macOS requests administrator authorization once per new suffix. You do not need to rebuild or reinstall. The app remembers the decision for that profile. Another profile requesting the same custom domain still needs your confirmation.

Only advertised peer names immediately under that suffix get DNS entries. A peer named `nas.vpn.example.org` cannot claim `nas.example.org`. Wildcards, IP literals, public suffixes such as `co.uk`, multicast `.local` and malformed domains are unsupported. The network must report a valid suffix and peer names.

Select a network and choose **Forget trust** to disconnect it and require confirmation next time. Other profiles keep their approvals. This applies only to custom domains approved in the app.

The helper stores approved custom domain names in a root-owned, locally readable file at `/var/db/np.com.krishant.taildeck.dns-<uid>.json`. To withdraw a custom approval for your Mac user, replace the example domain below. This affects all managed profiles using that domain.

```sh
sudo /Library/PrivilegedHelperTools/np.com.krishant.taildeck.helper --revoke "$(id -u)" vpn.example.org
```

### Local access

Use on a trusted, single-user Mac. The service checks the user ID of the local client. Processes running as the installing user can request routing and DNS within approved suffixes. Other local processes can access the loopback SOCKS listeners. Keep the profile keys in `~/.taildeck` private.

The package installs the app in `/Applications/TailDeck.app`, the helper and uninstaller in `/Library/PrivilegedHelperTools`, and the service definition at `/Library/LaunchDaemons/np.com.krishant.taildeck.helper.plist`.

## Update or uninstall

Quit TailDeck before upgrading. Use `brew upgrade --cask krishantt/tap/taildeck` or run a newer installer. Package installation or upgrades may require administrator approval.

For a Homebrew installation, run `brew uninstall --cask taildeck`. For a manual installation, run the following command.

```sh
sudo /Library/PrivilegedHelperTools/np.com.krishant.taildeck.uninstall
```

Both methods leave local profiles, per-user DNS approvals and remote registrations intact. Revoke devices in their respective admin consoles if you no longer need them.

## Project documentation

- [Architecture](docs/architecture.md) covers profile isolation, packet routing, DNS trust and helper privileges.
- [Roadmap](docs/roadmap.md) tracks exit nodes, IPv6 and outstanding verification work.


## Build from source

Install Apple's Command Line Tools, Go 1.27.5 or later, and Python 3. Run these commands on an Apple silicon Mac.

```sh
git clone https://github.com/krishantt/taildeck.git
cd taildeck
make package
```

The build compiles Tailscale from pinned source, generates the app icon and third-party notices, runs the Swift checks, Go race tests and two-daemon smoke test, then validates the installer payload. Find the PKG, DMG and SHA256SUMS in `build/`. Building does not install anything.

Use `make build` for just the app and helper, or `make test` for the automated checks. With the helper installed and all managed profiles off, run `python3 verify-helper.py` to exercise DNS, TCP forwarding and cleanup twice against a local echo server.

## License

TailDeck is available under the [MIT License](LICENSE). The bundled Tailscale tools and other dependencies retain their own licenses. See `TailDeck-LICENSE`, `Tailscale-LICENSE` and `ThirdPartyNotices.txt` in the app’s Contents/Resources directory.

TailDeck is an independent project. It is not affiliated with Tailscale Inc. or Headscale.
