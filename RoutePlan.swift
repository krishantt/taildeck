import Foundation

// Everything TailDeck routes, and why anything was left out, from one snapshot
// of the connected networks.
struct RoutePlan {
  struct Network {
    let id: String
    let port: Int
    let peers: [String: String]
    // Empty unless the user accepts this network's subnet routes.
    let subnets: [String]
  }
  // The router's input. Keep in step with routePlan in router/client_darwin.go.
  private struct Payload: Encodable {
    struct Name: Encodable {
      let IP: String
      let Port: Int
      let UniqueShort: Bool
    }
    var names: [String: Name] = [:]
    var noSearch = false
    var direct: [String: Int] = [:]
    var subnets: [String: Int] = [:]
    var daemons: [Int: Int32] = [:]
  }
  let conflicts: DNSConflicts
  // Reasons, keyed by range or device address. Skipped devices still work by full name.
  let skipped: [String: String]
  // nil when there is nothing to route.
  let payload: Data?

  init(
    networks: [Network], native: TailscaleStatus?, local: @autoclosure () -> [Subnet],
    daemons: [Int: Int32]
  ) {
    conflicts = DNSConflicts(
      managed: networks.flatMap(\.peers.keys), native: native?.addresses ?? [])
    var offers = networks.flatMap { n in n.subnets.map { (network: n.id, route: $0) } }
    if let native, native.connected, !offers.isEmpty {
      offers += native.subnets.map { (network: "primary", route: $0) }
    }
    var skipped = offers.isEmpty ? [:] : subnetIssues(offers, local: local())
    let taken = native.map { $0.connected ? $0.deviceIPs : [] } ?? []
    for (index, network) in networks.enumerated() {
      let others = networks.enumerated().filter { $0.offset != index }
        .reduce(into: taken) { $0.formUnion($1.element.peers.values) }
      for ip in others.intersection(network.peers.values) { skipped[ip] = sharedAddress }
    }
    for ip in networks.flatMap(\.peers.values) where isIPv6Peer(ip) { skipped[ip] = ipv6Only }
    self.skipped = skipped

    var plan = Payload(noSearch: conflicts.filteredSearch)
    for network in networks {
      for (name, ip) in network.peers where !conflicts.blocked.contains(name) {
        plan.names[name] = .init(
          IP: ip, Port: network.port,
          UniqueShort: conflicts.filteredSearch && !conflicts.ambiguous.contains(name))
        if skipped[ip] == nil, isPeerAddress(ip) { plan.direct[ip] = network.port }
      }
      for subnet in network.subnets where skipped[subnet] == nil {
        plan.subnets[subnet] = network.port
      }
    }
    plan.daemons = daemons
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    payload = plan.names.isEmpty && plan.subnets.isEmpty ? nil : try? encoder.encode(plan)
  }
}

private let sharedAddress = "Also used on another network"
private let ipv6Only = "TailDeck doesn’t route IPv6 addresses"

// Keep in step with peers6 in router/table.go.
func isIPv6Peer(_ text: String) -> Bool { text.lowercased().hasPrefix("fd7a:115c:a1e0:") }

// A Tailscale device address. The helper refuses a whole request over any other.
func isPeerAddress(_ text: String) -> Bool {
  var address = in_addr()
  guard inet_pton(AF_INET, text, &address) == 1, String(cString: inet_ntoa(address)) == text
  else { return false }
  return UInt32(bigEndian: address.s_addr) & Subnet.mask(10) == 0x6440_0000
    && !["100.100.100.100", "100.64.0.0", "100.127.255.255"].contains(text)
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
