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
    var subnets: [String: Int] = [:]
    var daemons: [Int32] = []
    // Addresses the Primary also uses. The router leaves them to the official app.
    var reserved: [String] = []
  }
  let conflicts: DNSConflicts
  // Reasons, keyed by range.
  let skippedSubnets: [String: String]
  // nil when there is nothing to route.
  let payload: Data?

  init(
    networks: [Network], native: TailscaleStatus?, local: @autoclosure () -> [Subnet],
    daemons: [Int32]
  ) {
    conflicts = DNSConflicts(
      managed: networks.flatMap(\.peers.keys), native: native?.addresses ?? [])
    var offers = networks.flatMap { n in n.subnets.map { (network: n.id, route: $0) } }
    if let native, native.connected, !offers.isEmpty {
      offers += native.subnets.map { (network: "primary", route: $0) }
    }
    skippedSubnets = offers.isEmpty ? [:] : subnetIssues(offers, local: local())

    var plan = Payload(noSearch: conflicts.filteredSearch)
    for network in networks {
      for (name, ip) in network.peers where !conflicts.blocked.contains(name) {
        plan.names[name] = .init(
          IP: ip, Port: network.port,
          UniqueShort: conflicts.filteredSearch && !conflicts.ambiguous.contains(name))
      }
      for subnet in network.subnets where skippedSubnets[subnet] == nil {
        plan.subnets[subnet] = network.port
      }
    }
    if let native, native.connected {
      let taken = Set((native.Peer ?? [:]).values.flatMap { $0.TailscaleIPs ?? [] })
      plan.reserved = taken.intersection(networks.flatMap(\.peers.values)).sorted()
    }
    if !plan.subnets.isEmpty { plan.daemons = daemons.sorted() }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    payload = plan.names.isEmpty && plan.subnets.isEmpty ? nil : try? encoder.encode(plan)
  }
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
