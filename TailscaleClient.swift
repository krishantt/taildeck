import Foundation

struct TailscaleStatus: Decodable {
  struct Network: Decodable {
    let Name: String
    let MagicDNSEnabled: Bool?
    let MagicDNSSuffix: String?
  }
  struct Device: Decodable, Hashable {
    let DNSName: String?
    let TailscaleIPs: [String]?
    let Online: Bool?
    let PrimaryRoutes: [String]?
    let OS: String?
    let LastSeen: String?
    let KeyExpiry: String?
    let ExitNode: Bool?
    let ExitNodeOption: Bool?
    var name: String? {
      let name = (DNSName ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
      return name.isEmpty ? nil : name
    }
  }
  // Present while an exit node is selected, even one that left the network.
  struct ExitStatus: Decodable { let Online: Bool? }
  let BackendState: String
  let AuthURL: String?
  let CurrentTailnet: Network?
  let Peer: [String: Device]?
  let own: Device?
  let ExitNodeStatus: ExitStatus?
  private enum CodingKeys: String, CodingKey {
    case BackendState, AuthURL, CurrentTailnet, Peer, ExitNodeStatus
    case own = "Self"
  }

  var hasAccount: Bool {
    CurrentTailnet != nil && ["Running", "Stopped", "Starting"].contains(BackendState)
  }
  var connected: Bool { BackendState == "Running" }
  var addresses: [String] { devices.map(\.address) }
  // Peers by full name, or by IP when the network has no MagicDNS.
  var devices: [(address: String, ip: String?, device: Device)] {
    guard connected, let Peer else { return [] }
    return Peer.values.compactMap { device in
      let ip = device.TailscaleIPs?.first
      let name = CurrentTailnet?.MagicDNSEnabled == true ? device.name : nil
      guard let address = name ?? ip else { return nil }
      return (address, ip, device)
    }.sorted { $0.address < $1.address }
  }
  var exitNodes: [(address: String, ip: String, device: Device)] {
    devices.compactMap { node in
      guard node.device.ExitNodeOption == true || node.device.ExitNode == true else { return nil }
      return node.ip.map { (node.address, $0, node.device) }
    }
  }
  var subnets: [String] {
    Set((Peer ?? [:]).values.flatMap { $0.PrimaryRoutes ?? [] }).filter { Subnet($0) != nil }.sorted()
  }
  // Every address in use here, this Mac's included.
  var deviceIPs: Set<String> {
    Set(((Peer ?? [:]).values + [own].compactMap { $0 }).flatMap { $0.TailscaleIPs ?? [] })
  }
  func command(_ on: Bool) -> [String]? {
    if on && BackendState == "Stopped" { return ["up"] }
    if !on && connected { return ["down"] }
    return nil
  }
}

func bundledTool(_ name: String) -> URL {
  Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent(name)
}
func process(_ executable: URL, _ args: [String]) -> Process {
  let p = Process()
  p.executableURL = executable
  p.arguments = args
  p.standardInput = FileHandle.nullDevice
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  return p
}

// Runs the Tailscale command line for the official app or for one managed daemon.
// Every call except logIn blocks for at most its timeout.
struct TailscaleClient: Hashable {
  let executable: URL
  let socket: String?

  // Tests point this at a stand-in.
  static var native = TailscaleClient(
    executable: URL(fileURLWithPath: "/Applications/Tailscale.app/Contents/MacOS/Tailscale"),
    socket: nil)
  static func managed(_ socket: String) -> TailscaleClient {
    TailscaleClient(executable: bundledTool("tailscale"), socket: socket)
  }

  func status() -> TailscaleStatus? {
    guard FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
    return try? JSONDecoder().decode(TailscaleStatus.self, from: run(["status", "--json"]).output)
  }
  // Whether the local network stays reachable while an exit node is in use.
  func lanAccess() -> Bool? {
    struct Prefs: Decodable { let ExitNodeAllowLANAccess: Bool }
    return (try? JSONDecoder().decode(Prefs.self, from: run(["debug", "prefs"]).output))?
      .ExitNodeAllowLANAccess
  }
  @discardableResult func succeeds(_ args: [String]) -> Bool { run(args).succeeded }
  func ping(_ ip: String) -> String {
    let result = run(["ping", "--c=2", "--timeout=2s", ip], timeout: 7)
    return Self.pingSummary(String(decoding: result.output, as: UTF8.self))
  }
  // Starts a login that may wait for the browser. Calls back off the main thread.
  func logIn(_ options: [String], onAuthURL: @escaping (URL) -> Void) throws -> Process {
    let p = command(["up", "--json"] + options)
    let pipe = Pipe()
    p.standardOutput = pipe
    try p.run()
    DispatchQueue.global().async {
      struct Reply: Decodable { let AuthURL: String? }
      var buffer = Data()
      while true {
        let chunk = pipe.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        buffer.append(chunk)
        if let reply = try? JSONDecoder().decode(Reply.self, from: buffer) {
          buffer.removeAll()
          if let url = secureURL(reply.AuthURL) { onAuthURL(url) }
        }
      }
    }
    return p
  }

  private func command(_ args: [String]) -> Process {
    let p = process(executable, (socket.map { ["--socket=" + $0] } ?? []) + args)
    if socket == nil {
      p.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) {
        _, new in new
      }
    }
    return p
  }
  func run(_ args: [String], timeout: TimeInterval = 10) -> (output: Data, succeeded: Bool) {
    let p = command(args)
    let pipe = Pipe()
    p.standardOutput = pipe
    do { try p.run() } catch { return (Data(), false) }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
      if p.isRunning { p.terminate() }
    }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (output, p.terminationStatus == 0)
  }
  static func pingSummary(_ output: String) -> String {
    guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("pong from ") }),
      let via = line.range(of: " via "), let latency = line.range(of: " in ", options: .backwards),
      via.upperBound <= latency.lowerBound
    else { return "No reply" }
    let route = line[via.upperBound..<latency.lowerBound]
    let path =
      route.contains("DERP") ? "Relay" : route.contains("peer-relay") ? "Peer relay" : "Direct"
    return path + " · " + line[latency.upperBound...]
  }
}

// Tailscale reports an unset time as year 1.
func statusDate(_ text: String?) -> Date? {
  guard
    let text = text?.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression),
    let date = ISO8601DateFormatter().date(from: text), date.timeIntervalSince1970 > 0
  else { return nil }
  return date
}

// A link macOS opens in the matching app. The network picks the name, so only a
// plain host name or device address may reach Terminal.
func serviceURL(_ scheme: String, _ address: String) -> URL? {
  guard magicName(address, suffix: nil) != nil || isPeerAddress(address) else { return nil }
  return URL(string: scheme + "://" + address)
}

func secureURL(_ text: String?) -> URL? {
  text.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
}
