import Foundation

@main struct PrimaryTests {
  static func main() throws {
    try routePlan()
    try lifecycle()
    try client()
    precondition(socksPortRange.lowerBound == 20000 && socksPortRange.upperBound == 49151)
    precondition(socksPortRange.contains(49151) && !socksPortRange.contains(49152))
    let home = "nas.home.ts.net", work = "nas.work.internal", healthy = "git.work.internal"
    let overlap = DNSConflicts(managed: [home, work, healthy])
    precondition(overlap.filteredSearch && overlap.ambiguous == [home, work] && overlap.blocked.isEmpty)
    let collision = DNSConflicts(managed: [home, home, healthy])
    precondition(collision.blocked == [home] && !collision.blocked.contains(healthy))
    precondition(DNSConflicts(managed: [home], native: [work.uppercased()]).filteredSearch)
    precondition(DNSConflicts(managed: [home], native: [home]).blocked == [home])
    precondition(!DNSConflicts(managed: [home, healthy]).filteredSearch)
    for text in ["10.0.0.0/8", "10.2.0.0/22", "172.16.0.0/12", "192.168.1.5/32"] {
      precondition(Subnet(text) != nil, text)
    }
    for text in [
      "0.0.0.0/0", "8.8.8.0/24", "10.0.0.0/7", "10.1.11.5/24", "172.0.0.0/8", "192.0.0.0/8",
      "100.64.0.0/10", "198.19.0.0/16", "fd00::/8", "10.1.11.0", "",
    ] { precondition(Subnet(text) == nil, text) }
    let lan = Subnet(address: 0xC0A8_01FE, mask: 0xFFFF_FF00)
    precondition(lan == Subnet("192.168.1.0/24"))
    let issues = subnetIssues(
      [
        ("work", "10.1.11.0/24"), ("work", "10.1.0.0/16"), ("work", "10.2.0.0/22"),
        ("work", "192.168.0.0/16"), ("work", "172.16.5.0/24"), ("home", "172.16.0.0/12"),
      ], local: [lan])
    precondition(Set(issues.keys) == ["192.168.0.0/16", "172.16.5.0/24", "172.16.0.0/12"])
    precondition(issues["192.168.0.0/16"] == "Overlaps your local network")
    precondition(!localSubnets().isEmpty)
    var health = RefreshHealth()
    health.record(true)
    let checked = health.lastSuccess
    health.record(false)
    health.record(false)
    precondition(!health.stale)
    health.record(false)
    precondition(health.stale && health.lastSuccess == checked && checked != nil)
    health.record(true)
    precondition(!health.stale)

    let busy = try availablePort(excluding: [])
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(listener) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(busy).bigEndian
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    precondition(bound == 0 && listen(listener, 1) == 0)
    let free = try availablePort(excluding: [busy])
    var candidates = [busy, free]
    let chosen = try availablePort(excluding: []) { candidates.removeFirst() }
    precondition(chosen == free)
    do {
      _ = try availablePort(excluding: []) { busy }
      preconditionFailure("Expected bounded retries")
    } catch POSIXError.EADDRINUSE {}
    for state in ["NoState", "Starting", ""] { precondition(connectionLabel(state) == "Starting…") }
    precondition(connectionLabel("Running") == "Connected")
    precondition(connectionLabel("UnknownState") == "Checking connection…")
    precondition(normalizedName("  Work VPN  ") == "Work VPN")
    precondition(normalizedName("   ") == nil)
    let resumeID = UUID()
    precondition(
      resumedProfileIDs([resumeID.uuidString, "invalid", resumeID.uuidString]) == [resumeID])
    precondition(nextAlias(["tailnet-1", "tailnet-3"]) == "tailnet-2")
    precondition(validControlURL("https://headscale.example.com:8443"))
    precondition(
      !validControlURL("https://") && !validControlURL("http://example.org")
        && !validControlURL("https://user:pass@example.org"))
    precondition(DNSTrust.suffix("Corp.Example.NET.") == "corp.example.net")
    for invalid in ["", ".", "a..b", "*.example.org", "a.b..", "a.b;id", "localhost"] {
      precondition(DNSTrust.suffix(invalid) == nil)
    }
    for invalid in ["arpa", "in-addr.arpa"] {
      precondition(DNSTrust.suffix(invalid) == nil)
    }
    precondition(DNSTrust.suffix("lan") == "lan")
    precondition(DNSTrust.suffix("home.arpa") == "home.arpa")
    let zone = "vpn.example.com"
    precondition(DNSTrust.builtIn("home.ts.net") && DNSTrust.builtIn("home.internal"))
    precondition(
      !DNSTrust.builtIn("home.ts.net.evil.org") && !DNSTrust.builtIn("home.internal.evil"))
    precondition(!DNSTrust.permits(zone, profile: nil, installed: [zone], legacy: []))
    precondition(!DNSTrust.permits(zone, profile: zone, installed: [], legacy: []))
    precondition(
      !DNSTrust.permits(zone, profile: "other.example.com", installed: [zone], legacy: []))
    var approvals: [String?] = [zone, zone]
    approvals[0] = nil
    precondition(approvals.map { DNSTrust.permits(zone, profile: $0, installed: [zone], legacy: []) } == [false, true])
    precondition(DNSTrust.permits(zone, profile: nil, installed: [], legacy: [zone]))
    let fixture =
      #"{"BackendState":"Running","CurrentTailnet":{"Name":"home","MagicDNSEnabled":true},"Peer":{"1":{"DNSName":"nas.home.ts.net.","TailscaleIPs":["100.64.0.1"]}}}"#
    func decode(_ text: String) throws -> TailscaleStatus {
      try JSONDecoder().decode(TailscaleStatus.self, from: Data(text.utf8))
    }
    let p = try decode(fixture)
    precondition(magicName("NAS.Home.TS.NET.", suffix: "home.ts.net") == "nas.home.ts.net")
    precondition(magicName("evilhome.ts.net", suffix: "home.ts.net") == nil)
    precondition(magicName("nas", suffix: nil) == nil)
    precondition(p.peerIP("nas.home.ts.net") == "100.64.0.1")
    let up = fixture.replacingOccurrences(of: #""TailscaleIPs""#, with: #""Online":true,"TailscaleIPs""#)
    let reachable = try decode(up)
    let stopped = try decode(up.replacingOccurrences(of: "Running", with: "Stopped"))
    precondition(reachable.peerOnline("nas.home.ts.net") && !p.peerOnline("nas.home.ts.net"))
    precondition(!stopped.peerOnline("nas.home.ts.net"))
    let relay = "pong from nas (100.64.0.1) via DERP(sin) in 201ms"
    precondition(TailscaleClient.pingSummary(relay) == "Relay · 201ms")
    precondition(
      TailscaleClient.pingSummary(relay + "\npong from nas (100.64.0.1) via 192.0.2.1:1234 in 3ms")
        == "Direct · 3ms")
    precondition(TailscaleClient.pingSummary("timeout waiting for pong") == "No reply")
    precondition(
      p.addresses == ["nas.home.ts.net"] && p.command(true) == nil && p.command(false) == ["down"])
    let off = try decode(fixture.replacingOccurrences(of: "Running", with: "Stopped"))
    precondition(p.hasAccount && off.hasAccount)
    let signedOut = try decode(fixture.replacingOccurrences(of: "Running", with: "NeedsLogin"))
    precondition(!signedOut.hasAccount)
    let empty = try decode(#"{"BackendState":"Stopped"}"#)
    precondition(!empty.hasAccount)
    precondition(off.addresses.isEmpty && off.command(true) == ["up"])
    let ip = try decode(fixture.replacingOccurrences(of: "true", with: "false"))
    precondition(ip.addresses == ["100.64.0.1"])
    let suiteA = "np.com.krishant.taildeck.test.\(UUID().uuidString)"
    let suiteB = "np.com.krishant.taildeck.test.\(UUID().uuidString)"
    let std = UserDefaults(suiteName: suiteA)!
    let old = UserDefaults(suiteName: suiteB)!
    defer {
      std.removePersistentDomain(forName: suiteA)
      old.removePersistentDomain(forName: suiteB)
    }
    let sample = Data("[{\"name\":\"tailnet-1\"}]".utf8)
    old.set(sample, forKey: "profiles")
    precondition(loadProfilesData(standard: std, legacy: old) == sample)
    precondition(std.data(forKey: "profiles") == sample)
    let newer = Data("[{\"name\":\"tailnet-2\"}]".utf8)
    std.set(newer, forKey: "profiles")
    precondition(loadProfilesData(standard: std, legacy: old) == newer)
    if CommandLine.arguments.contains("--live") {
      guard let native = TailscaleClient.native.status() else { return print("no native app") }
      print(native.BackendState, native.addresses.count, "native peers")
      struct Existing: Decodable { let id: UUID }
      let data =
        UserDefaults(suiteName: "np.com.krishant.taildeck")?.data(forKey: "profiles")
        ?? UserDefaults(suiteName: "local.taildeck.app")?.data(forKey: "profiles")
        ?? Data("[]".utf8)
      let profiles = try JSONDecoder().decode([Existing].self, from: data)
      let matches = profiles.compactMap { savedSuffix($0.id) }.filter {
        $0 == native.CurrentTailnet?.MagicDNSSuffix
      }
      print(matches.count, "matching profiles out of", profiles.count)
    }
  }

  static func status(_ json: String) throws -> TailscaleStatus {
    try JSONDecoder().decode(TailscaleStatus.self, from: Data(json.utf8))
  }

  static func routePlan() throws {
    func json(_ plan: RoutePlan) throws -> NSDictionary {
      try JSONSerialization.jsonObject(with: plan.payload!) as! NSDictionary
    }
    let router = "router.shared.internal", lan = [Subnet("192.168.1.0/24")!]
    let work = RoutePlan.Network(
      id: "work", port: 21111, peers: [router: "100.64.0.1", "db.work.internal": "100.64.0.2"],
      subnets: ["10.1.11.0/24", "172.16.0.0/16", "192.168.0.0/16"])
    let home = RoutePlan.Network(
      id: "home", port: 22222, peers: [router: "100.64.0.1"], subnets: ["172.16.5.0/24"])
    let plan = RoutePlan(networks: [work, home], native: nil, local: lan, daemons: [9, 7])
    // A duplicate router name loses its name, not the subnets behind it.
    precondition(plan.conflicts.blocked == [router])
    precondition(
      plan.skippedSubnets == [
        "172.16.0.0/16": "Also offered by another network",
        "172.16.5.0/24": "Also offered by another network",
        "192.168.0.0/16": "Overlaps your local network",
      ])
    let expected: NSDictionary = [
      "names": ["db.work.internal": ["IP": "100.64.0.2", "Port": 21111, "UniqueShort": true] as NSDictionary],
      "noSearch": true, "subnets": ["10.1.11.0/24": 21111], "daemons": [7, 9],
      "reserved": [String](),
    ]
    let actual = try json(plan)
    precondition(actual == expected, "\(actual)")

    // Subnets alone still route when every name is a duplicate.
    let bare = RoutePlan.Network(
      id: "bare", port: 23333, peers: [router: "100.64.0.1"], subnets: ["10.9.0.0/16"])
    let only = try json(RoutePlan(networks: [bare, home], native: nil, local: [], daemons: [7]))
    precondition((only["names"] as! NSDictionary).count == 0)
    precondition(only["subnets"] as! NSDictionary == ["10.9.0.0/16": 23333, "172.16.5.0/24": 22222])

    // The official app owns its subnets while it is connected.
    let native = #"{"BackendState":"Running","Peer":{"1":{"PrimaryRoutes":["10.9.1.0/24"]}}}"#
    for (state, skipped) in [("Running", 1), ("Stopped", 0)] {
      let app = try status(native.replacingOccurrences(of: "Running", with: state))
      let result = RoutePlan(networks: [bare], native: app, local: [], daemons: [])
      precondition(result.skippedSubnets.filter { $0.key == "10.9.0.0/16" }.count == skipped)
    }
    // An address the Primary also uses stays with the official app.
    let shared = #"{"BackendState":"Running","Peer":{"1":{"TailscaleIPs":["100.64.0.2","fd7a::2"]},"2":{"TailscaleIPs":["100.64.0.99"]}}}"#
    for (state, reserved) in [("Running", ["100.64.0.2"]), ("Stopped", [])] {
      let app = try status(shared.replacingOccurrences(of: "Running", with: state))
      let result = try json(RoutePlan(networks: [work], native: app, local: lan, daemons: []))
      precondition(result["reserved"] as! [String] == reserved)
    }
    // One failed poll keeps the Primary. Signing out or repeated failure clears it.
    let account = try status(#"{"BackendState":"Running","CurrentTailnet":{"Name":"home"}}"#)
    let signedOut = try status(#"{"BackendState":"NeedsLogin"}"#)
    var snapshot = PrimarySnapshot()
    snapshot.observe(account)
    snapshot.observe(nil)
    snapshot.observe(nil)
    precondition(snapshot.status?.connected == true)
    snapshot.observe(nil)
    precondition(snapshot.status == nil)
    snapshot.observe(account)
    snapshot.observe(signedOut)
    precondition(snapshot.status == nil)
    // Without subnets the payload must not change when a daemon restarts.
    let plain = RoutePlan.Network(id: "p", port: 1, peers: ["a.home.ts.net": "100.64.0.3"], subnets: [])
    precondition(
      RoutePlan(networks: [plain], native: nil, local: [], daemons: [1]).payload
        == RoutePlan(networks: [plain], native: nil, local: [], daemons: [2]).payload)
    precondition(RoutePlan(networks: [], native: nil, local: [], daemons: [1]).payload == nil)
  }

  static func lifecycle() throws {
    let page = URL(string: "https://login.tailscale.com/a/1")!
    let waiting = try status(#"{"BackendState":"NeedsLogin"}"#)
    let asking = try status(#"{"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com/a/1"}"#)
    let up = try status(
      #"{"BackendState":"Running","CurrentTailnet":{"Name":"w","MagicDNSSuffix":"work.internal"},"Peer":{"1":{"DNSName":"nas.work.internal.","TailscaleIPs":["fd7a::1","100.64.0.1"],"Online":true},"2":{"DNSName":"evil.other.internal.","TailscaleIPs":["100.64.0.2"],"PrimaryRoutes":["10.1.11.0/24","0.0.0.0/0","8.8.8.0/24"]}}}"#)
    func see(_ l: inout ProfileLifecycle, _ s: TailscaleStatus?, failed: Bool = false, trust: Bool = true) -> URL? {
      l.observe(s, loginFailed: failed) { _ in trust }
    }
    // Adding a profile opens the sign-in page once.
    var added = ProfileLifecycle(customServer: false, opensBrowser: true)
    precondition(added.state.label == "Starting…")
    precondition(see(&added, waiting) == nil && added.state.label == "Preparing sign-in…")
    precondition(see(&added, asking) == page && added.signInURL == page && !added.opensBrowser)
    precondition(see(&added, asking) == nil && added.offered(page) == nil)
    precondition(see(&added, waiting) == nil && added.signInURL == page)
    precondition(see(&added, up) == nil && added.healthy && added.signInURL == nil)
    precondition(added.peers == ["nas.work.internal": "100.64.0.1"])
    precondition(added.onlinePeers == ["nas.work.internal"] && added.subnets == ["10.1.11.0/24"])
    precondition(added.offered(page) == nil && added.connected)
    // Failed polls keep the last snapshot and only mark it stale.
    for _ in 0..<3 { _ = see(&added, nil) }
    precondition(added.connected && !added.healthy && added.peers.count == 1)
    // Reconnecting a saved profile never opens the browser by itself.
    var saved = ProfileLifecycle(customServer: false)
    precondition(see(&saved, asking) == nil && saved.signInURL == page)
    // Only a chosen custom server may open another host.
    let other = URL(string: "https://headscale.example.com/a")!
    var official = ProfileLifecycle(customServer: false, opensBrowser: true)
    precondition(official.offered(other) == nil && official.signInURL == other)
    var custom = ProfileLifecycle(customServer: true, opensBrowser: true)
    precondition(custom.offered(other) == other)
    var plain = ProfileLifecycle(customServer: true, opensBrowser: true)
    let insecure = try status(#"{"BackendState":"NeedsLogin","AuthURL":"http://headscale.example.com"}"#)
    precondition(see(&plain, insecure) == nil && plain.signInURL == nil && plain.opensBrowser)
    precondition(see(&plain, waiting, failed: true) == nil && plain.state == .loginFailed && !plain.opensBrowser)
    // Nothing is exposed for routing before DNS trust.
    var untrusted = ProfileLifecycle(customServer: false)
    precondition(see(&untrusted, up, trust: false) == nil && untrusted.pendingSuffix == "work.internal")
    precondition(!untrusted.connected && untrusted.peers.isEmpty)
    let nameless = try status(#"{"BackendState":"Running","CurrentTailnet":{"Name":"w"}}"#)
    precondition(see(&untrusted, nameless) == nil && untrusted.state == .invalidSuffix)
    var launching = ProfileLifecycle(customServer: false)
    for _ in 0..<3 { precondition(launching.mayRelaunch); launching.launched() }
    precondition(!launching.mayRelaunch && !added.mayRelaunch)
  }

  static func client() throws {
    // A shell script stands in for the Tailscale program.
    let script = FileManager.default.temporaryDirectory.appendingPathComponent("td-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: script) }
    try #"""
      #!/bin/sh
      [ "$1" = "--socket=/s" ] || { echo "native $TAILSCALE_BE_CLI $*"; exit 0; }
      shift
      case "$1" in
        status) echo '{"BackendState":"Running"}' ;;
        ping) echo "pong from nas ($4) via 192.0.2.1:1 in 3ms" ;;
        up) echo '{"AuthURL":"http://no.example"}'; sleep 0.2; echo '{"AuthURL":"https://yes.example"}'; exit 3 ;;
        hang) exec sleep 20 ;;
        *) exit 1 ;;
      esac
      """#.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let managed = TailscaleClient(executable: script, socket: "/s")
    precondition(managed.status()?.connected == true && managed.ping("100.64.0.1") == "Direct · 3ms")
    precondition(!managed.succeeds(["set"]) && managed.succeeds(["status"]))
    let start = Date()
    precondition(!managed.run(["hang"], timeout: 0.3).succeeded && Date().timeIntervalSince(start) < 5)
    let offered = DispatchSemaphore(value: 0)
    let login = try managed.logIn([]) { url in
      precondition(url.absoluteString == "https://yes.example")
      offered.signal()
    }
    precondition(offered.wait(timeout: .now() + 5) == .success)
    login.waitUntilExit()
    precondition(login.terminationStatus == 3)
    let native = TailscaleClient(executable: script, socket: nil)
    precondition(String(decoding: native.run(["down"]).output, as: UTF8.self) == "native 1 down\n")
    precondition(TailscaleClient(executable: URL(fileURLWithPath: "/missing"), socket: nil).status() == nil)
  }
}
