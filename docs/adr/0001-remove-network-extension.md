# Remove the Network Extension build

Status: accepted, 2026-12-29

TailDeck had a second, unshipped way to route: a Network Extension that needed Apple Developer provisioning. It fell behind the shipped helper and never gained short names, direct peer IPs or subnet routes. We removed it for now, so routing has one implementation to change and test.

If a notarized Network Extension build becomes a goal, start from the current route plan. The old sources are in git history at `1c39c70`, under `Extension/`, `Tunnel.swift` and `build-extension.sh`.
