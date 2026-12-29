import Foundation

let socksPortRange = 20000...49151

struct Primary: Decodable {
  struct Network: Decodable {
    let Name: String
    let MagicDNSEnabled: Bool?
    let MagicDNSSuffix: String?
  }
  struct Device: Decodable {
    let DNSName: String?
    let TailscaleIPs: [String]?
    let Online: Bool?
    let PrimaryRoutes: [String]?
  }
  let BackendState: String
  let CurrentTailnet: Network?
  let Peer: [String: Device]?
  static let executable = URL(
    fileURLWithPath: "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
  static func signedIn(at path: URL = executable) -> Primary? {
    guard FileManager.default.isExecutableFile(atPath: path.path),
      let state = try? JSONDecoder().decode(Primary.self, from: run(executableURL: path)),
      state.hasAccount
    else { return nil }
    return state
  }
  var hasAccount: Bool {
    CurrentTailnet != nil && ["Running", "Stopped", "Starting"].contains(BackendState)
  }
  var connected: Bool { BackendState == "Running" }
  var addresses: [String] {
    guard connected, let Peer else { return [] }
    return Peer.values.compactMap { device in
      if CurrentTailnet?.MagicDNSEnabled == true, let dns = device.DNSName, !dns.isEmpty {
        return dns.trimmingCharacters(in: CharacterSet(charactersIn: "."))
      }
      return device.TailscaleIPs?.first
    }.sorted()
  }
  func command(_ on: Bool) -> [String]? {
    if on && BackendState == "Stopped" { return ["up"] }
    if !on && connected { return ["down"] }
    return nil
  }
  static func run(_ args: [String] = ["status", "--json"], executableURL: URL = executable) throws
    -> Data
  {
    let p = Process()
    let pipe = Pipe()
    p.executableURL = executableURL
    p.arguments = args
    p.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) {
      _, new in new
    }
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    try p.run()
    DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if p.isRunning { p.terminate() } }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if p.terminationStatus != 0 && data.isEmpty { throw CocoaError(.executableRuntimeMismatch) }
    return data
  }
}

// Read only the current profile's network metadata for pre-native installations.
func savedSuffix(_ id: UUID) -> String? {
  struct Saved: Decodable {
    struct Network: Decodable { let MagicDNSName: String? }
    let Key: String
    let NetworkProfile: Network?
  }
  let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
    ".taildeck/" + id.uuidString + "/tailscaled.state")
  let decoder = JSONDecoder()
  guard let data = try? Data(contentsOf: path),
    let state = try? decoder.decode([String: Data].self, from: data),
    let key = state["_current-profile"], let list = state["_profiles"],
    let profiles = try? decoder.decode([String: Saved].self, from: list)
  else { return nil }
  return profiles.values.first { $0.Key == String(decoding: key, as: UTF8.self) }?.NetworkProfile?
    .MagicDNSName
}

func nextAlias(_ existing: [String]) -> String {
  var n = 1
  while existing.contains("tailnet-\(n)") { n += 1 }
  return "tailnet-\(n)"
}

func validControlURL(_ text: String) -> Bool {
  guard let url = URL(string: text), url.scheme == "https", let host = url.host, !host.isEmpty
  else { return false }
  return url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
}

func normalizedName(_ input: String) -> String? {
  let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
  return name.isEmpty ? nil : name
}

func resumedProfileIDs(_ values: [String]) -> Set<UUID> {
  Set(values.compactMap { UUID(uuidString: $0) })
}

struct Probe {
  let ip: String
  let socket: String?
  var args: [String] {
    (socket.map { ["--socket=" + $0] } ?? []) + ["ping", "--c=2", "--timeout=2s", ip]
  }
  static func summary(_ output: String) -> String {
    guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("pong from ") }),
      let via = line.range(of: " via "), let latency = line.range(of: " in ", options: .backwards),
      via.upperBound <= latency.lowerBound
    else { return "No reply" }
    let route = line[via.upperBound..<latency.lowerBound]
    let path =
      route.contains("DERP") ? "Relay" : route.contains("peer-relay") ? "Peer relay" : "Direct"
    return path + " · " + line[latency.upperBound...]
  }
  func run() -> String {
    do {
      let executable =
        socket == nil
        ? URL(fileURLWithPath: "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
        : Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("tailscale")
      let p = Process()
      let pipe = Pipe()
      p.executableURL = executable
      p.arguments = args
      p.standardOutput = pipe
      p.standardError = FileHandle.nullDevice
      try p.run()
      DispatchQueue.global().asyncAfter(deadline: .now() + 7) { if p.isRunning { p.terminate() } }
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      p.waitUntilExit()
      return Self.summary(String(decoding: data, as: UTF8.self))
    } catch { return "Couldn’t run test" }
  }
}
extension Primary {
  func peer(_ address: String) -> Device? {
    Peer?.values.first { peer in
      peer.DNSName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == address
        || peer.TailscaleIPs?.first == address
    }
  }
  func peerIP(_ address: String) -> String? { peer(address)?.TailscaleIPs?.first }
  func peerOnline(_ address: String) -> Bool { connected && peer(address)?.Online == true }
}

func magicName(_ raw: String, suffix: String?) -> String? {
  let name = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
  let labels = name.components(separatedBy: ".")
  guard labels.count >= 2, name.utf8.count <= 253,
    labels.allSatisfy({
      $0.range(of: "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", options: .regularExpression) != nil
    })
  else { return nil }
  if let suffix, !suffix.isEmpty,
    !name.hasSuffix(
      "." + suffix.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")))
  {
    return nil
  }
  return name
}

// Read profiles from standard defaults, migrating once from the legacy bundle suite.
func loadProfilesData(standard: UserDefaults, legacy: UserDefaults?) -> Data? {
  if let data = standard.data(forKey: "profiles") { return data }
  guard let old = legacy?.data(forKey: "profiles") else { return nil }
  standard.set(old, forKey: "profiles")
  return old
}

func connectionLabel(_ state: String) -> String {
  switch state {
  case "NoState", "Starting", "": return "Starting…"
  case "Running": return "Connected"
  case "NeedsLogin": return "Preparing sign-in…"
  case "NeedsMachineAuth": return "Awaiting device approval"
  case "Stopped": return "Off"
  default: return "Checking connection…"
  }
}

struct RefreshHealth {
  private(set) var lastSuccess: Date?
  private var failures = 0
  var stale: Bool { failures >= 3 }
  mutating func record(_ success: Bool) {
    if success { lastSuccess = Date() }
    failures = success ? 0 : failures + 1
  }
}

func portAvailable(_ port: Int) -> Bool {
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  guard fd >= 0 else { return false }
  defer { close(fd) }
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
  address.sin_port = UInt16(port).bigEndian
  return withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
    }
  }
}

func availablePort(excluding reserved: Set<Int>, candidate: () -> Int = {
  Int.random(in: socksPortRange)
}) throws -> Int {
  for _ in 0..<16 {
    let port = candidate()
    if !reserved.contains(port), portAvailable(port) { return port }
  }
  throw POSIXError(.EADDRINUSE)
}

struct DNSConflicts: Equatable {
  var blocked = Set<String>()
  var ambiguous = Set<String>()
  var filteredSearch: Bool { !ambiguous.isEmpty }

  init(managed: [String] = [], native: [String] = []) {
    let groups = Dictionary(grouping: (managed + native).map { $0.lowercased() }) {
      String($0.prefix { $0 != "." })
    }
    for name in managed {
      let matches = groups[String(name.prefix { $0 != "." })] ?? []
      if matches.count > 1 { ambiguous.formUnion(matches) }
      if matches.filter({ $0 == name }).count > 1 { blocked.insert(name) }
    }
  }
}

// A canonical private IPv4 range. The helper accepts nothing else.
struct Subnet: Equatable {
  let base: UInt32
  let bits: Int
  init?(_ text: String) {
    let parts = text.components(separatedBy: "/")
    var address = in_addr()
    guard parts.count == 2, let bits = Int(parts[1]), (8...32).contains(bits),
      inet_pton(AF_INET, parts[0], &address) == 1
    else { return nil }
    base = UInt32(bigEndian: address.s_addr)
    self.bits = bits
    guard base & ~Self.mask(bits) == 0,
      base & Self.mask(8) == 0x0A00_0000
        || (bits >= 12 && base & Self.mask(12) == 0xAC10_0000)
        || (bits >= 16 && base & Self.mask(16) == 0xC0A8_0000)
    else { return nil }
  }
  init(address: UInt32, mask: UInt32) {
    base = address & mask
    bits = mask.nonzeroBitCount
  }
  static func mask(_ bits: Int) -> UInt32 { bits == 0 ? 0 : UInt32.max << UInt32(32 - bits) }
  func overlaps(_ other: Subnet) -> Bool {
    let shared = Self.mask(min(bits, other.bits))
    return base & shared == other.base & shared
  }
}

// Explains each range that TailDeck must not route, keyed by the range.
func subnetIssues(_ offers: [(network: String, route: String)], local: [Subnet]) -> [String: String] {
  let parsed = offers.compactMap { offer in
    Subnet(offer.route).map { (offer.network, offer.route, $0) }
  }
  var issues: [String: String] = [:]
  for (network, route, subnet) in parsed {
    if local.contains(where: subnet.overlaps) {
      issues[route] = "Overlaps your local network"
    } else if parsed.contains(where: { $0.0 != network && $0.2.overlaps(subnet) }) {
      issues[route] = "Also offered by another network"
    }
  }
  return issues
}

func localSubnets() -> [Subnet] {
  var list: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&list) == 0 else { return [] }
  defer { freeifaddrs(list) }
  func value(_ address: UnsafeMutablePointer<sockaddr>) -> UInt32 {
    address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
      UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
    }
  }
  return sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap { entry in
    guard let entry = entry?.pointee, let address = entry.ifa_addr, let mask = entry.ifa_netmask,
      address.pointee.sa_family == sa_family_t(AF_INET)
    else { return nil }
    return Subnet(address: value(address), mask: value(mask))
  }
}

func diagnosticIPv4(_ name: String, ip: String, managed: Bool) -> String? {
  var hints = addrinfo()
  hints.ai_family = AF_INET
  hints.ai_socktype = SOCK_STREAM
  var records: UnsafeMutablePointer<addrinfo>?
  guard getaddrinfo(name + ".", nil, &hints, &records) == 0, let first = records else { return nil }
  defer { freeaddrinfo(first) }
  var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
  guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &buffer,
    socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
  let address = String(cString: buffer)
  return (managed ? address.hasPrefix("198.19.") : address == ip) ? address : nil
}

func serviceCheck(address: String, port: UInt16) -> Bool {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
  p.arguments = ["-nz", "-G", "4", address, String(port)]
  p.standardError = FileHandle.nullDevice
  p.standardOutput = FileHandle.nullDevice
  do { try p.run() } catch { return false }
  p.waitUntilExit()
  return p.terminationStatus == 0
}
