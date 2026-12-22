# Taildeck

Taildeck uses the installed Tailscale client for the primary network. Each additional profile has a separate userspace Tailscale session. One shared macOS packet tunnel system extension handles the additional networks. The new build does not run administrator shell commands, create a separate interface per profile or write resolver files. macOS creates the shared tunnel interface when the VPN starts.

## Build and test

On Apple silicon with Swift Command Line Tools, Python 3, Go and Homebrew, run the following from this directory.

```sh
./build-extension.sh
swiftc Primary.swift PrimaryTests.swift -o build/test-primary
build/test-primary
go test -race ./router
# smoke.sh targets the free build
```

The default output at `build/ne/Taildeck.app` is ad hoc signed for compile and packaging checks only. macOS will not activate the extension in this build. The earlier prototype is left untouched in `build/Taildeck.app`.

## Provisioning

Use an Apple Developer team with Network Extensions enabled for both explicit app IDs. Enable System Extension installation on the host. Configure the shared app group TEAMID.np.com.krishant.taildeck.shared. Obtain matching macOS provisioning profiles and a signing identity for that team. For direct distribution, use Developer ID Application signing and notarize the finished app. See [Apple's deployment matrix](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment).

| Target | Bundle ID | Capability |
| --- | --- | --- |
| Menu app | np.com.krishant.taildeck | Network Extensions, System Extension installation |
| System extension | np.com.krishant.taildeck.tunnel | Packet Tunnel Provider |

```sh
TEAM_ID=YOURTEAMID SIGN_IDENTITY='Apple Development: …' \
APP_PROFILE=/path/to/host.provisionprofile \
VPN_PROFILE=/path/to/tunnel.provisionprofile \
BUILD_NUMBER=2 ./build-extension.sh
```

Increment BUILD_NUMBER when replacing the installed extension. Quit the earlier prototype before switching builds. Install the provisioned app in /Applications and open it. Connecting the first additional network triggers macOS extension approval and VPN configuration consent. The app loads its saved VPN configuration on later launches. Keep the native Tailscale app running. If macOS disconnects the primary VPN during activation, stop Taildeck and reconnect the primary in Tailscale. Coexistence still needs on-device verification.

## Using Taildeck

Click Add tailnet for official sign-in or the arrow for a custom HTTPS control server and optional display name. Select a different network from Primary. Expand a row to copy a full device name or test its Tailscale connection. The test uses the profile's own daemon and does not confirm that system DNS or the destination service is working. The master switch includes the native client. Quitting Taildeck leaves the native client alone.

For secondary devices, use the full MagicDNS name. Taildeck requests split DNS for known names and maps them to private synthetic destinations in 198.19.0.0/16 so duplicate peer IPs remain distinct. Two secondary devices with the same full name cannot be distinguished. Avoid conflicts with VPNs using that range. Names must have a valid DNS suffix. Short search names, direct routing to secondary IPs, UDP applications, ICMP and subnet routes are unsupported. Applications bypassing macOS DNS may bypass these routes. Loopback SOCKS endpoints are accessible to other local processes. Use on a trusted single-user Mac.

## Removal and verification

Disconnect additional profiles and quit before removing the VPN configuration and disabling the extension in System Settings. Removing a profile in the menu keeps its local state in ~/.taildeck and leaves the registered node in its network.

Before relying on the provisioned build, verify primary connectivity during activation, resolve an additional peer with macOS system DNS, connect to a known TCP service, add a second network, and disconnect and reconnect both networks. Check that DNS scope disappears on disconnect and that the saved VPN configuration does not request repeated authorization.
