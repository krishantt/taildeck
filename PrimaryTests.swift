import Foundation

@main struct PrimaryTests {
  static func main() throws {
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
    func decode(_ text: String) throws -> Primary {
      try JSONDecoder().decode(Primary.self, from: Data(text.utf8))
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
    let test = Probe(ip: "100.64.0.1", socket: "/test/sock")
    precondition(test.args.first == "--socket=/test/sock" && test.args.last == test.ip)
    precondition(Probe(ip: test.ip, socket: nil).args.first == "ping")
    let relay = "pong from nas (100.64.0.1) via DERP(sin) in 201ms"
    precondition(Probe.summary(relay) == "Relay · 201ms")
    precondition(
      Probe.summary(relay + "\npong from nas (100.64.0.1) via 192.0.2.1:1234 in 3ms")
        == "Direct · 3ms")
    precondition(Probe.summary("timeout waiting for pong") == "No reply")
    precondition(
      p.addresses == ["nas.home.ts.net"] && p.command(true) == nil && p.command(false) == ["down"])
    let off = try decode(fixture.replacingOccurrences(of: "Running", with: "Stopped"))
    precondition(p.hasAccount && off.hasAccount)
    let signedOut = try decode(fixture.replacingOccurrences(of: "Running", with: "NeedsLogin"))
    precondition(!signedOut.hasAccount)
    let empty = try decode(#"{"BackendState":"Stopped"}"#)
    precondition(!empty.hasAccount)
    precondition(
      Primary.signedIn(at: URL(fileURLWithPath: "/missing/Tailscale.app/Contents/MacOS/Tailscale"))
        == nil)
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
      let native = try JSONDecoder().decode(Primary.self, from: Primary.run())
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
}
