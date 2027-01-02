# TailDeck architecture

This describes the macOS package shipped in [v0.6.0](https://github.com/krishantt/taildeck/releases/tag/v0.6.0). See the [roadmap](roadmap.md) for proposed changes.

## Who owns each connection?

The app can reuse the signed-in account in the official Tailscale app. [TailscaleClient.swift](../TailscaleClient.swift) runs the command line for both the official app and managed daemons. The official app owns that network’s routes. A managed profile matching the primary suffix stays visible but cannot start a duplicate connection.

For each managed profile, [Deck.swift](../Deck.swift) starts a userspace Tailscale daemon with its own state directory, Unix socket and loopback SOCKS5 listener. Each profile registers a separate device on its network. Profiles and reconnect preferences live in UserDefaults. Sign-in state lives under `~/.taildeck/<profile UUID>/`. Removing a profile leaves that state and the remote registration intact.

The app polls every two seconds. Failed polls preserve the previous routes and three consecutive failures mark the status stale. A confirmed disconnect withdraws the profile’s routes. On launch, the app checks the native account before restoring managed connections.

## How a connection reaches a peer

Suppose two networks both assign `100.64.0.7` to a NAS. Use the full name to choose a network.

1. The app sends [the router](../router/client_darwin.go) a table mapping each full name to its peer address and profile’s SOCKS port. It uses the IPv4 address, or the IPv6 address for a device that has no IPv4.
2. The router sends the [privileged helper](../helper/main.go) the names, eligible direct addresses and search policy. The helper validates the request, configures a shared utun interface and passes its file descriptor back over a Unix socket.
3. [Temporary macOS DNS settings](../helperdns/helperdns.go) direct matching queries to `198.19.255.253`. The [router](../router/main.go) answers A queries with distinct synthetic addresses in `198.19.0.0/16`. Both NAS names can therefore resolve to different addresses.
4. The router receives packets from utun and uses the destination to select the profile. TCP uses SOCKS5 CONNECT. [UDP](../router/udp.go) keeps a SOCKS5 UDP association per flow and discards replies from unexpected peers. A changed or withdrawn route cancels the affected associations.
5. The helper also installs individual IPv4 host routes for eligible direct addresses. When two managed profiles claim the same address, or the Primary also uses it, the route plan omits that direct route and the device page says why. Use full names when another VPN also uses the address.

[Tunnel.swift](../Tunnel.swift) runs the router. The helper only routes selected destinations and never installs an internet default route.

## Where decisions live

- [RoutePlan.swift](../RoutePlan.swift) turns one snapshot of the connected networks into the routes to install and a reason for each one skipped. It resolves every conflict between networks; the [router](../router/table.go) applies the result as one swap.
- [ProfileLifecycle.swift](../ProfileLifecycle.swift) turns each status poll into a profile’s state and the next actions, such as starting a login or opening a sign-in page. `Deck` in [Deck.swift](../Deck.swift) owns the processes and carries this out.
- [MainWindow.swift](../MainWindow.swift) is the window: networks and devices in the sidebar, settings and device checks beside it. The menu bar panel in [Taildeck.swift](../Taildeck.swift) only switches networks and copies names. Both read the same `Deck`.
- [DeviceCheck.swift](../DeviceCheck.swift) tests a device. It asks the managed daemon about a port, because the router accepts connections before it reaches the device. Tools such as `nc -z` always succeed through TailDeck for the same reason.
- [helper/routes.go](../helper/routes.go) owns the Mac’s routes for a session, retries refused ones and reports the reason back to the app.
- [route/request.go](../route/request.go) defines and validates the router’s request. The helper runs that validation itself, as root.

The [glossary](../GLOSSARY.md) names these concepts. [ADR 0001](adr/0001-remove-network-extension.md) explains why there is no Network Extension build.

## Subnet routes

A profile with **Use subnet routes** on runs its daemon with `--accept-routes`. The app reads each peer’s `PrimaryRoutes`, keeps canonical private IPv4 ranges and drops any that overlap a local interface or another active network. The router sends matching destinations to that profile’s SOCKS port with the address unchanged. The helper validates the ranges again, checks them against the Mac’s interfaces on every update and installs them on the shared utun. A range that overlaps a newly joined network is withdrawn on the next update, within about 15 seconds.

Userspace daemons do not bind their sockets around the Mac’s routes. Without a guard, a daemon that lacks a route, or that probes a peer’s private endpoint inside an accepted range, would send traffic back into the router indefinitely. The router therefore asks macOS who owns the source port. It refuses subnet flows from any TailDeck daemon, and device-address flows from the daemon that serves that device.

## DNS conflicts and trust

- Duplicate full names are withheld from managed routing. Other names remain available.
- When short names collide, the router uses `taildeck.invalid` as a temporary search suffix for unique private names. Other macOS resolvers can answer first. Full names are the reliable way to select between networks.
- [DNSTrust.swift](../DNSTrust.swift) checks the profile’s decision and the helper’s per-user approval for custom suffixes. **Forget trust** disconnects one profile. [Revoking helper approval](../README.md#custom-dns-domains) affects all profiles using that suffix.

## Privilege boundary and cleanup

The root helper checks the client’s macOS user ID. The router verifies that the helper runs as root. This boundary distinguishes users, not individual apps running as the same user. Local processes can reach loopback SOCKS listeners. Use a trusted Mac.

When the last managed route disappears, the app closes the router input. The helper removes host routes, releases utun and closes its temporary DNS session. During troubleshooting, distinguish peer reachability, system name resolution and service availability. The device page tests these separately, with an optional TCP port check.

The [live test](../scripts/live-test.sh) installs the package on a throwaway GitHub Mac and connects it to three private Headscale networks, two with the same device addresses and one without IPv4. It covers sign-in, names, quitting, reconnecting and uninstalling. Start it with `gh workflow run live.yml` before a release.

For build commands and live helper checks, see [Build from source](../README.md#build-from-source).
