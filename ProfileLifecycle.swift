import Foundation

// Decides what a managed profile is doing and what to do next.
// Deck reports events and performs the actions this returns.
struct ProfileLifecycle {
  enum Action: Equatable {
    case logIn
    case openPage(URL)
    case askToSignIn
    case relaunch
    case giveUp
  }
  enum Login { case none, running, finished, failed }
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
  private(set) var devices: [String: TailscaleStatus.Device] = [:]
  private(set) var own: TailscaleStatus.Device?
  private(set) var subnets: [String] = []
  // True after the user adds a profile, until its sign-in page opens or login ends.
  private(set) var opensBrowser: Bool
  // The user already knows about the current sign-in page.
  private var asked = false
  private var launches = 0
  // The current login attempt succeeded, so a later sign-out needs a new one.
  private var loginServed = false
  private let customServer: Bool

  init(customServer: Bool, opensBrowser: Bool = false) {
    self.customServer = customServer
    self.opensBrowser = opensBrowser
  }

  var connected: Bool { state == .connected }
  var healthy: Bool { connected && !health.stale }
  var pendingSuffix: String? { if case .dnsApproval(let domain) = state { domain } else { nil } }
  var signInURL: URL? { if case .signIn(let url) = state { url } else { nil } }
  mutating func launched() { launches += 1 }
  mutating func loginCouldNotStart() { state = .loginUnavailable }

  // A daemon that never answered may have lost a race for its port.
  func daemonStopped(portTaken: Bool) -> Action {
    portTaken && health.lastSuccess == nil && launches < 3 ? .relaunch : .giveUp
  }
  // Opens the sign-in page at most once per added profile. Any other sign-in is
  // announced once.
  mutating func offered(_ url: URL) -> Action? {
    switch state {
    case .connected, .dnsApproval, .invalidSuffix: return nil
    default: break
    }
    state = .signIn(url)
    defer { asked = true }
    guard opensBrowser else { return asked ? nil : .askToSignIn }
    opensBrowser = false
    return customServer || url.host == "login.tailscale.com" ? .openPage(url) : nil
  }
  mutating func observe(
    _ status: TailscaleStatus?, login: Login, trusts: (String) -> Bool
  ) -> [Action] {
    health.record(status != nil)
    guard let status else { return [] }
    // An expired key signs a connected device out after its login has ended.
    let signedOut = status.BackendState == "NeedsLogin" && loginServed && login != .running
    let actions: [Action] = login == .none || signedOut ? [.logIn] : []
    if !actions.isEmpty { loginServed = false }
    guard status.connected else {
      if let url = secureURL(status.AuthURL) ?? signInURL {
        state = .signIn(url)
        return actions + [offered(url)].compactMap { $0 }
      }
      let failed = login == .failed && actions.isEmpty
      state = failed ? .loginFailed : .waiting(status.BackendState)
      if failed { opensBrowser = false }
      return actions
    }
    connect(status, trusts)
    return actions
  }
  private mutating func connect(_ status: TailscaleStatus, _ trusts: (String) -> Bool) {
    loginServed = true
    opensBrowser = false
    asked = false
    guard let domain = DNSTrust.suffix(status.CurrentTailnet?.MagicDNSSuffix) else {
      state = .invalidSuffix
      return
    }
    guard trusts(domain) else {
      state = .dnsApproval(domain)
      return
    }
    state = .connected
    peers = [:]
    devices = [:]
    own = status.own
    subnets = status.subnets
    for peer in status.Peer?.values ?? [:].values {
      if let name = magicName(peer.DNSName ?? "", suffix: domain),
        name.split(separator: ".", maxSplits: 1).last == Substring(domain),
        let ip = peer.TailscaleIPs?.first(where: { $0.contains(".") })
          ?? peer.TailscaleIPs?.first(where: isIPv6Peer)
      {
        peers[name] = ip
        devices[name] = peer
      }
    }
  }
}
