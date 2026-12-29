# TailDeck roadmap

[0.4.0](https://github.com/krishantt/taildeck/releases/tag/v0.4.0) shipped outbound UDP for managed IPv4 peers. [0.5.0](https://github.com/krishantt/taildeck/releases/tag/v0.5.0) added opt-in subnet routes. See [Architecture](architecture.md) for current behavior. The sequence below is proposed. Version numbers and dates remain open until the work is verified.

## Next priority — use an exit node

Offer one **Exit Node** picker with **None**, available nodes grouped by network and **Allow LAN Access**. Show the active selection and any connectivity failure. Never select a node automatically. Advertising the Mac as an exit node is a separate feature.

1. **Native primary.** Read available and selected exit nodes from the official Tailscale client. Change only exit-node preferences, refresh the displayed state and handle changes made in the official app.
2. **Managed profiles.** Prototype on a disposable Mac. Selecting an exit node inside a userspace daemon only affects traffic sent to that daemon. System-wide routing must preserve access to other tailnets and keep the daemon’s own transport outside the tunnel.
3. **Decide failure behavior before shipping.** Specify what happens to internet traffic if the selected node disappears. Make any fallback explicit. Verify public IPv4, IPv6, DNS, LAN access and simultaneous peer access before and after switching, sleep, crashes, disconnect and uninstall.

## IPv6 in two stages

- **IPv6-only peers by name.** Retain both address families from peer status. Test forwarding from synthetic IPv4 addresses to IPv6 SOCKS targets over TCP and UDP. This lets IPv4 clients use full names without providing literal IPv6 access.
- **Native IPv6.** Add dual-stack utun framing and routing, collision-checked synthetic IPv6 addresses and AAAA responses. Publish records only after routes are ready. Verify overlapping networks, packet sizes, native Tailscale coexistence and complete route withdrawal.

## Verification and distribution

- Exercise subnet routes on a live Mac: TCP and UDP, a router whose own address is inside its advertised range, joining an overlapping LAN and route removal on disconnect.
- Exercise UDP across two real networks with overlapping peer addresses. Check delayed responses, idle recovery, QUIC and Mosh over direct and relayed connections. Current [bridge tests](../router/bridge_test.go) use simulated SOCKS relays.
- Check short names with an ISP search domain and duplicate device names on a live Mac. Verify cleanup after switching networks.
- Evaluate Developer ID signing and notarization while retaining a local build path.

## Keeping this current

When a feature ships, move its behavior and limitations into the architecture guide and README. Link the release here and keep outstanding verification work visible.
