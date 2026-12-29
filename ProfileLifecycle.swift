import Foundation

// Decides what a managed profile is doing from each status poll.
// Deck owns the processes and performs the actions this returns.
struct ProfileLifecycle {
  enum State: Equatable {
    case waiting(String)
    case signIn(URL)
    case dnsApproval(String)
    case invalidSuffix
    case connected
    case loginFailed
    case loginUnavailable

    var label: String {
      switch self {
      case .waiting(let backend): return connectionLabel(backend)
      case .signIn: return "Sign in required"
      case .dnsApproval: return "DNS approval required"
      case .invalidSuffix: return "No valid MagicDNS suffix"
      case .connected: return "Connected"
      case .loginFailed: return "Login failed • check server"
      case .loginUnavailable: return "Unable to start login"
      }
    }
  }
  private(set) var state = State.waiting("")
  private(set) var health = RefreshHealth()
  // The last connected snapshot. Peers by full name.
  private(set) var peers: [String: String] = [:]
  private(set) var onlinePeers: Set<String> = []
  private(set) var subnets: [String] = []
  // True after the user adds a profile, until its sign-in page opens or login ends.
  private(set) var opensBrowser: Bool
  private var launches = 0
  private let customServer: Bool

  init(customServer: Bool, opensBrowser: Bool = false) {
    self.customServer = customServer
    self.opensBrowser = opensBrowser
  }

  var connected: Bool { state == .connected }
  var healthy: Bool { connected && !health.stale }
  var pendingSuffix: String? { if case .dnsApproval(let domain) = state { domain } else { nil } }
  var signInURL: URL? { if case .signIn(let url) = state { url } else { nil } }
  // A daemon that never answered may have lost a race for its port.
  var mayRelaunch: Bool { health.lastSuccess == nil && launches < 3 }

  mutating func launched() { launches += 1 }
  mutating func loginCouldNotStart() { state = .loginUnavailable }

  // Both return a sign-in page to open now, at most once per added profile.
  mutating func offered(_ url: URL) -> URL? {
    switch state {
    case .connected, .dnsApproval, .invalidSuffix: return nil
    default: break
    }
    state = .signIn(url)
    guard opensBrowser else { return nil }
    opensBrowser = false
    return customServer || url.host == "login.tailscale.com" ? url : nil
  }
  mutating func observe(
    _ status: TailscaleStatus?, loginFailed: Bool, trusts: (String) -> Bool
  ) -> URL? {
    health.record(status != nil)
    guard let status else { return nil }
    guard status.connected else {
      if let url = secureURL(status.AuthURL) ?? signInURL {
        state = .signIn(url)
        return offered(url)
      }
      state = loginFailed ? .loginFailed : .waiting(status.BackendState)
      if loginFailed { opensBrowser = false }
      return nil
    }
    opensBrowser = false
    guard let domain = DNSTrust.suffix(status.CurrentTailnet?.MagicDNSSuffix) else {
      state = .invalidSuffix
      return nil
    }
    guard trusts(domain) else {
      state = .dnsApproval(domain)
      return nil
    }
    state = .connected
    peers = [:]
    onlinePeers = []
    subnets = status.subnets
    for peer in status.Peer?.values ?? [:].values {
      if let name = magicName(peer.DNSName ?? "", suffix: domain),
        name.split(separator: ".", maxSplits: 1).last == Substring(domain),
        let ip = peer.TailscaleIPs?.first(where: { $0.contains(".") })
      {
        peers[name] = ip
        if peer.Online == true { onlinePeers.insert(name) }
      }
    }
    return nil
  }
}
