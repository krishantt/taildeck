# Glossary

- **Primary**: the network signed in through the official Tailscale app. TailDeck shows it but does not own its routes.
- **Managed profile**: a network TailDeck runs with its own daemon, state directory and registered device.
- **Peer**: a Tailscale device, reached by full name, short name or its `100.x` address.
- **Subnet route**: a private IPv4 range behind a network that a subnet router advertises.
- **Route plan**: everything TailDeck routes at one moment, with a reason for each subnet it skips and each name it withholds.
- **Profile lifecycle**: a managed profile’s progress from starting, through sign-in and DNS trust, to connected.
- **Tailscale client**: the one way TailDeck runs the Tailscale command line, for the Primary or for a managed profile.
- **Route request**: what the router asks the privileged helper to install. The helper validates every request.
- **DNS trust**: the user’s approval for a network to answer names under a custom suffix.
- **Route table**: the routes the privileged helper has installed for a session, and the ones the Mac refused.
- **Device check**: the ping, name and port test on a device’s page.
