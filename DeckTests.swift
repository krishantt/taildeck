import Foundation

// Runs the real Deck against stand-in Tailscale tools, in a temporary home folder.
// scripts/test-deck.sh prepares both.
@main struct DeckTests {
  static let tools = Bundle.main.executableURL!.deletingLastPathComponent()
  static let home = FileManager.default.homeDirectoryForCurrentUser
  static let work = UUID(), lab = UUID()
  static var deck: Deck!

  static func main() throws {
    precondition(home.path.hasPrefix(ProcessInfo.processInfo.environment["DECK_TEST_HOME"] ?? "?"))
    TailscaleClient.native = TailscaleClient(
      executable: tools.appendingPathComponent("tailscale"), socket: nil)
    try report(nil, nil)
    try report(work, network("work.ts.net", ["nas": "100.64.0.1"]))
    try report(lab, network("lab.ts.net", ["pi": "100.64.0.2"]))
    UserDefaults.standard.set(
      try JSONEncoder().encode([
        Profile(id: work, name: "tailnet-1", server: ""),
        Profile(id: lab, name: "tailnet-2", server: ""),
      ]), forKey: "profiles")
    UserDefaults.standard.set([work.uuidString], forKey: "resumeProfiles")
    // A daemon left behind by a crash holds the profile's state.
    let leftover = process(
      tools.appendingPathComponent("tailscaled"), ["--socket=" + folder(work).path + "/sock"])
    try leftover.run()

    deck = Deck()
    var notices: [String] = []
    deck.notify = { _, text in notices.append(text) }
    wait("resumes the network that was on") { connected(work) }
    precondition(!leftover.isRunning, "leftover daemon still running")
    precondition(deck.sessions[lab] == nil, "started a network that was off")
    precondition(deck.devices(work).map(\.address) == ["nas.work.ts.net"])
    precondition(deck.title(work) == "work.ts.net")
    wait("routes its device") { plan.contains("nas.work.ts.net") }

    deck.toggle(profile(lab), true)
    wait("runs two networks at once") { connected(lab) && connected(work) }
    wait("routes both") { plan.contains("nas.work.ts.net") && plan.contains("pi.lab.ts.net") }
    precondition(deck.sessions[work]!.port != deck.sessions[lab]!.port)

    let first = deck.sessions[lab]!.daemon!
    deck.toggle(profile(lab), false)
    precondition(deck.devices(lab).isEmpty && resumed == [work])
    wait("stops its daemon") { !first.isRunning }
    wait("withdraws only its routes") {
      plan.contains("nas.work.ts.net") && !plan.contains("pi.lab.ts.net")
    }
    deck.toggle(profile(lab), true)
    deck.toggle(profile(lab), false)
    deck.toggle(profile(lab), true)
    wait("reconnects after quick switching") { connected(lab) }
    precondition(deck.sessions[lab]!.daemon!.processIdentifier != first.processIdentifier)

    deck.sessions[lab]!.daemon!.terminate()
    wait("gives up when a working daemon dies") { deck.sessions[lab] == nil }
    precondition(deck.error.contains("lab.ts.net") && connected(work))
    precondition(notices == [deck.error], "said nothing, or too much: \(notices)")
    try report(
      work, #"{"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com/a/1"}"#)
    wait("asks for a new sign-in when a key expires") { notices.count == 2 }
    precondition(notices[1].contains("Sign in to work.ts.net") && deck.devices(work).isEmpty)
    try report(work, network("work.ts.net", ["nas": "100.64.0.1"]))
    wait("recovers after signing in") { connected(work) }

    // The official app signs in to the same network.
    let managed = deck.sessions[work]!.daemon!
    deck.saved[work] = "work.ts.net"
    try report(nil, network("work.ts.net", ["nas": "100.64.0.1"]))
    wait("hands a network to the official app") { deck.sessions[work] == nil && deck.online }
    wait("stops the duplicate daemon") { !managed.isRunning }
    deck.toggle(profile(work), true)
    precondition(deck.sessions[work] == nil && deck.status(work) == "Same as Primary")
    try report(nil, nil)
    wait("notices the official app is gone") { deck.primary == nil }

    // Exit nodes belong to the official app, so only its settings may change.
    let exit = network("home.ts.net", ["nl": "100.64.0.5"]).replacingOccurrences(
      of: #""Online":true"#, with: #""Online":true,"ExitNodeOption":true"#)
    try report(nil, exit)
    wait("offers the exit node") { deck.primary?.exitNodes.count == 1 }
    precondition(deck.exitNode == nil && deck.lanAccess == nil && deck.status(nil) == "Connected")
    try #"{"ExitNodeAllowLANAccess":true}"#.write(
      to: home.appendingPathComponent("prefs.json"), atomically: true, encoding: .utf8)
    wait("is ready for a change") { !deck.changing }
    deck.setExitNode("100.64.0.5")
    try report(
      nil,
      exit.replacingOccurrences(of: #""ExitNodeOption":true"#, with: #""ExitNodeOption":true,"ExitNode":true"#)
        .replacingOccurrences(of: #""Peer""#, with: #""ExitNodeStatus":{"Online":true},"Peer""#))
    wait("uses the exit node") { deck.exitNode?.online == true && deck.lanAccess == true }
    precondition(deck.status(nil) == "Connected · Exit node on")
    wait("is ready for a change") { !deck.changing }
    deck.setLANAccess(false)
    wait("is ready for a change") { !deck.changing }
    deck.setExitNode("")
    wait("is ready for a change") { !deck.changing }
    let sent = try String(contentsOf: home.appendingPathComponent("set.log"), encoding: .utf8)
    precondition(
      sent == "--exit-node=100.64.0.5\n--exit-node-allow-lan-access=false\n--exit-node=\n", sent)
    precondition(!deck.error.contains("exit node"))
    try Data().write(to: home.appendingPathComponent("refuse"))
    deck.setExitNode("100.64.0.5")
    wait("reports a refused change") { deck.error.contains("exit node") }
    try report(nil, nil)
    wait("forgets the exit node") { deck.primary == nil && deck.lanAccess == nil }

    deck.toggle(profile(work), true)
    wait("takes the network back") { connected(work) }
    let last = deck.sessions[work]!.daemon!
    deck.stopAll(preserveResume: true)
    precondition(deck.sessions.isEmpty && resumed == [work], "quitting forgot what was on")
    wait("stops every daemon on quit") { !last.isRunning }
    UserDefaults.standard.removePersistentDomain(forName: "deck-tests")
    print("deck tests passed")
  }

  static func profile(_ id: UUID) -> Profile { deck.profile(id)! }
  static func connected(_ id: UUID) -> Bool { deck.sessions[id]?.lifecycle.connected == true }
  static var resumed: [UUID] {
    (UserDefaults.standard.stringArray(forKey: "resumeProfiles") ?? []).compactMap(UUID.init)
  }
  // The last set of routes sent to the router.
  static var plan: String {
    let log = try? String(contentsOf: home.appendingPathComponent("router.log"), encoding: .utf8)
    return log?.split(separator: "\n").last.map(String.init) ?? ""
  }
  static func folder(_ id: UUID?) -> URL {
    id.map { home.appendingPathComponent(".taildeck/" + $0.uuidString) } ?? home
  }
  // What the stand-in reports for a profile, or for the official app when nil.
  static func report(_ id: UUID?, _ status: String?) throws {
    try FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
    try (status ?? "").write(
      to: folder(id).appendingPathComponent("status.json"), atomically: true, encoding: .utf8)
  }
  static func network(_ suffix: String, _ devices: [String: String]) -> String {
    let peers = devices.map {
      #""\#($0)":{"DNSName":"\#($0).\#(suffix).","TailscaleIPs":["\#($1)"],"Online":true}"#
    }.joined(separator: ",")
    return #"{"BackendState":"Running","CurrentTailnet":{"Name":"\#(suffix)","MagicDNSEnabled":true,"MagicDNSSuffix":"\#(suffix)"},"Peer":{\#(peers)}}"#
  }
  static func wait(_ what: String, _ done: () -> Bool) {
    let deadline = Date().addingTimeInterval(15)
    while !done() {
      guard Date() < deadline else { fatalError("timed out: " + what) }
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
  }
}
