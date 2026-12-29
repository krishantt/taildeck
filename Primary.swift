import Foundation

let socksPortRange = 20000...49151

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

// The Primary as last reported. A brief failure to read it must not release its
// names, addresses and subnets to managed profiles.
struct PrimarySnapshot {
  private(set) var status: TailscaleStatus?
  private var health = RefreshHealth()
  mutating func observe(_ latest: TailscaleStatus?) {
    health.record(latest != nil)
    if let latest {
      status = latest.hasAccount ? latest : nil
    } else if health.stale {
      status = nil
    }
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
