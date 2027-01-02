import SwiftUI
import SystemConfiguration
import Darwin
import ServiceManagement

typealias ViewState<T> = SwiftUI.State<T>

struct Profile: Codable, Identifiable {
  var id = UUID()
  var name: String
  var server: String
  var trustedSuffix: String?
  var displayName: String?
  var customName: String?
  var title: String { customName ?? displayName ?? name }
  var hosts: [String: String] = [:]
  // nil until the user chooses, so an accept-routes preference set by CLI survives.
  var subnetRoutes: Bool?
}
final class Session {
  var daemon: Process?
  var port = 0
  var lifecycle: ProfileLifecycle
  let socket: String
  var client: TailscaleClient { .managed(socket) }
  var login: Process?
  var loginState: ProfileLifecycle.Login {
    guard let login else { return .none }
    return login.isRunning ? .running : login.terminationStatus == 0 ? .finished : .failed
  }
  var polling = false
  init(_ profile: Profile, opensBrowser: Bool) throws {
    lifecycle = ProfileLifecycle(
      customServer: !profile.server.isEmpty, opensBrowser: opensBrowser)
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      ".taildeck/" + profile.id.uuidString)
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    socket = dir.path + "/sock"
  }
  func launch(excluding reserved: Set<Int>) throws {
    lifecycle.launched()
    port = try availablePort(excluding: reserved)
    let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
    let daemon = process(
      bundledTool("tailscaled"),
      [
        "--socket=" + socket, "--statedir=" + dir.path, "--tun=userspace-networking",
        "--socks5-server=127.0.0.1:\(port)", "--no-logs-no-support",
      ])
    try daemon.run()
    self.daemon = daemon
  }
  private static func matchingDaemons(socket: String) throws -> [pid_t] {
    let ps = Process()
    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
    ps.arguments = ["-ww", "-axo", "pid=,command="]
    let output = Pipe()
    ps.standardOutput = output
    ps.standardError = FileHandle.nullDevice
    try ps.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    ps.waitUntilExit()
    guard ps.terminationStatus == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
    }
    let executable = bundledTool("tailscaled").path
    let prefix = executable + " --socket=" + socket
    return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
      .compactMap { line in
        let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard fields.count == 2, let pid = pid_t(fields[0]), pid != getpid() else { return nil }
        let command = fields[1]
        guard command.hasPrefix(prefix) else { return nil }
        let end = command.index(command.startIndex, offsetBy: prefix.count)
        guard end == command.endIndex || command[end].isWhitespace else { return nil }
        return pid
      }
  }
  static func stopExistingDaemons(socket: String) throws {
    for pid in try matchingDaemons(socket: socket) {
      guard kill(pid, SIGTERM) == 0 || errno == ESRCH else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      let deadline = Date().addingTimeInterval(2)
      while kill(pid, 0) == 0 && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
      }
      if kill(pid, 0) == 0 {
        guard try matchingDaemons(socket: socket).contains(pid) else { continue }
        guard kill(pid, SIGKILL) == 0 || errno == ESRCH else {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let killDeadline = Date().addingTimeInterval(2)
        while kill(pid, 0) == 0 && Date() < killDeadline {
          Thread.sleep(forTimeInterval: 0.05)
        }
        if kill(pid, 0) == 0, try matchingDaemons(socket: socket).contains(pid) {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
      }
    }
  }
  func stop() {
    if let login, login.isRunning { login.terminate() }
    if let daemon, daemon.isRunning { daemon.terminate() }
  }
}
// What the window shows. A nil network is the Primary.
enum Selection: Hashable {
  case network(UUID?)
  case device(UUID?, String)
  var network: UUID? {
    switch self {
    case .network(let id), .device(let id, _): return id
    }
  }
}
struct Endpoint: Hashable {
  let network: UUID?
  let address: String
  let ip: String
  let online: Bool
  let details: TailscaleStatus.Device
  let client: TailscaleClient
  var managed: Bool { client.socket != nil }
  var name: String { address == ip ? ip : address.components(separatedBy: ".").first ?? address }
}
final class Deck: ObservableObject {
  @Published var selection: Selection?
  @Published var profiles =
    (try? JSONDecoder().decode(
      [Profile].self,
      from: loadProfilesData(
        standard: .standard, legacy: UserDefaults(suiteName: "local.taildeck.app")) ?? Data()))
    ?? []
  {
    didSet {
      UserDefaults.standard.set(try? JSONEncoder().encode(profiles), forKey: "profiles")
      resumeProfiles.formIntersection(Set(profiles.map(\.id)))
      saveResumeProfiles()
      sync()
    }
  }
  var resumeProfiles =
    resumedProfileIDs(UserDefaults.standard.stringArray(forKey: "resumeProfiles") ?? [])
  @Published var sessions: [UUID: Session] = [:]
  @Published var ready = false
  @Published var error = ""
  @Published var loginItemEnabled = SMAppService.mainApp.status == .enabled
  @Published private var primarySnapshot = PrimarySnapshot()
  var primary: TailscaleStatus? { primarySnapshot.status }
  @Published var changing = false
  @Published var checked = false
  var request = 0
  var checking = false
  var suffix: String? { primary?.CurrentTailnet?.MagicDNSSuffix }
  var hasRows: Bool { primary != nil || !extras.isEmpty }
  var allOn: Bool {
    hasRows && (primary == nil || online)
      && extras.filter { !matchesPrimary($0) }.allSatisfy { sessions[$0.id]?.lifecycle.connected == true }
  }
  private var cleanupQueues: [UUID: DispatchQueue] = [:]
  var saved: [UUID: String] = [:]
  var extras: [Profile] { profiles }
  func matchesPrimary(_ profile: Profile) -> Bool {
    guard let suffix else { return false }
    return saved[profile.id] == suffix
  }
  var online: Bool { primary?.connected == true }
  var networks: [UUID?] { (primary == nil ? [] : [nil]) + profiles.map(\.id) }
  func profile(_ id: UUID?) -> Profile? { profiles.first { $0.id == id } }
  func title(_ id: UUID?) -> String {
    profile(id)?.title ?? primary?.CurrentTailnet?.Name ?? "Tailscale"
  }
  func status(_ id: UUID?) -> String {
    guard let p = profile(id) else { return connectionLabel(primary?.BackendState ?? "") }
    let life = sessions[p.id]?.lifecycle
    return matchesPrimary(p)
      ? "Same as Primary"
      : life?.health.stale == true ? "Status out of date"
      : life?.connected == true && !ready ? "Starting routing" : life?.state.label ?? "Off"
  }
  func devices(_ id: UUID?) -> [Endpoint] {
    guard let id else {
      return (primary?.devices ?? []).compactMap { device in
        device.ip.map {
          Endpoint(
            network: nil, address: device.address, ip: $0,
            online: device.device.Online == true, details: device.device, client: .native)
        }
      }
    }
    guard let s = sessions[id], s.lifecycle.connected else { return [] }
    return s.lifecycle.devices.sorted { $0.key < $1.key }.compactMap { name, device in
      s.lifecycle.peers[name].map {
        Endpoint(
          network: id, address: name, ip: $0,
          online: s.lifecycle.healthy && device.Online == true, details: device, client: s.client)
      }
    }
  }
  func thisMac(_ id: UUID?) -> TailscaleStatus.Device? {
    guard let id else { return online ? primary?.own : nil }
    guard let life = sessions[id]?.lifecycle, life.connected else { return nil }
    return life.own
  }
  // An empty name goes back to the one the network reports.
  func rename(_ id: UUID, _ name: String) {
    guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
    profiles[i].customName = normalizedName(name)
  }
  var hasNotices: Bool { !error.isEmpty || !routingError.isEmpty || conflicts.filteredSearch }
  func setAll(_ on: Bool) {
    if primary != nil { checkNative(on) }
    if on {
      extras.filter { !matchesPrimary($0) }.forEach { toggle($0, true) }
    } else {
      stopAll()
    }
  }
  func checkNative(_ desired: Bool? = nil) {
    guard !changing else { return }
    let command = desired.flatMap { primary?.command($0) }
    if desired != nil && command == nil { return }
    if command == nil && checking { return }
    changing = command != nil
    request += 1
    let token = request
    checking = true
    DispatchQueue.global().async {
      if let command { TailscaleClient.native.succeeds(command) }
      let result = TailscaleClient.native.status()
      DispatchQueue.main.async {
        guard token == self.request else { return }
        let firstCheck = !self.checked
        self.checking = false
        self.changing = false
        self.checked = true
        self.primarySnapshot.observe(result)
        self.sync()
        if let suffix = self.suffix, !suffix.isEmpty {
          for profile in self.profiles
          where self.saved[profile.id] == suffix && self.sessions[profile.id] != nil {
            self.toggle(profile, false)
          }
        }
        if firstCheck {
          for profile in self.extras where self.resumeProfiles.contains(profile.id) {
            self.toggle(profile, true)
          }
        }
        if let desired, self.primary?.connected != desired {
          self.error = "Check the connection in Tailscale."
        }
      }
    }
  }
  @Published var approving = false
  private let legacyDomains = DNSTrust.legacy()
  func trust(_ profile: Profile, domain: String) {
    guard !approving, let session = sessions[profile.id], session.lifecycle.pendingSuffix == domain else {
      return
    }
    approving = true
    error = ""
    DispatchQueue.global().async {
      let approved = DNSTrust.approve(domain)
      DispatchQueue.main.async {
        self.approving = false
        guard self.sessions[profile.id] === session, session.lifecycle.pendingSuffix == domain,
          let i = self.profiles.firstIndex(where: { $0.id == profile.id })
        else { return }
        guard approved else {
          self.error =
            "DNS approval cancelled or unavailable. Check the suffix and installed helper."
          return
        }
        self.profiles[i].trustedSuffix = domain
        self.refresh(only: profile.id)
      }
    }
  }
  let tunnel = Tunnel()
  @Published var routingError = ""
  var timer: Timer?
  init() {
    tunnel.report = { [weak self] active, message in
      self?.ready = active
      self?.routingError = message
    }
    tunnel.refused = { [weak self] routes in
      if self?.refusedRoutes != routes { self?.refusedRoutes = routes }
    }
    signal(SIGPIPE, SIG_IGN)
    for p in profiles { saved[p.id] = savedSuffix(p.id) }
    checkNative()
    timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      self?.refresh()
    }
    NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.stopAll(preserveResume: true) }
  }
  @Published var conflicts = DNSConflicts()
  @Published private var skippedRoutes: [String: String] = [:]
  @Published private var refusedRoutes: [String: String] = [:]
  // Why a subnet or device address is not routed. The plan's reason wins over the Mac's.
  func issue(_ route: String) -> String? { skippedRoutes[route] ?? refusedRoutes[route] }
  private let preferences = DispatchQueue(label: "np.com.krishant.taildeck.preferences")
  func sync() {
    let networks = extras.compactMap { profile -> RoutePlan.Network? in
      guard let s = sessions[profile.id], s.lifecycle.connected else { return nil }
      return RoutePlan.Network(
        id: s.socket, port: s.port, peers: s.lifecycle.peers,
        subnets: profile.subnetRoutes == true ? s.lifecycle.subnets : [])
    }
    let plan = RoutePlan(
      networks: networks, native: primary, local: localSubnets(),
      daemons: sessions.values.reduce(into: [:]) { pids, s in
        if let daemon = s.daemon { pids[s.port] = daemon.processIdentifier }
      })
    if conflicts != plan.conflicts { conflicts = plan.conflicts }
    if skippedRoutes != plan.skipped { skippedRoutes = plan.skipped }
    tunnel.apply(plan.payload)
  }
  func setSubnetRoutes(_ profile: Profile, _ on: Bool) {
    guard let i = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
    profiles[i].subnetRoutes = on
    guard let session = sessions[profile.id] else { return }
    preferences.async {
      guard !session.client.succeeds(["set", "--accept-routes=\(on)"]) else { return }
      DispatchQueue.main.async {
        guard self.sessions[profile.id] === session else { return }
        self.error = "Couldn’t update subnet routes for \(profile.title). Reconnect it to try again."
      }
    }
  }
  func saveResumeProfiles() {
    UserDefaults.standard.set(resumeProfiles.map(\.uuidString).sorted(), forKey: "resumeProfiles")
  }
  func setLoginItem(_ enabled: Bool) {
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      let status = SMAppService.mainApp.status
      loginItemEnabled = status == .enabled
      if status == .requiresApproval {
        error = "Allow TailDeck in System Settings > General > Login Items."
      } else if status == .enabled {
        error = ""
      } else if enabled {
        error = "TailDeck could not be added to Login Items."
      } else {
        error = ""
      }
    } catch {
      loginItemEnabled = SMAppService.mainApp.status == .enabled
      self.error = "Unable to update Login Item: " + error.localizedDescription
    }
  }
  func add(server: String = "", customName: String = "") {
    let profile = Profile(
      name: nextAlias(profiles.map(\.name)), server: server, customName: normalizedName(customName))
    profiles.append(profile)
    selection = .network(profile.id)
    toggle(profile, true, opensBrowser: true)
  }
  func toggle(_ profile: Profile, _ on: Bool, opensBrowser: Bool = false) {
    if !on {
      resumeProfiles.remove(profile.id)
      saveResumeProfiles()
      sessions.removeValue(forKey: profile.id)?.stop()
      sync()
      return
    }
    guard extras.contains(where: { $0.id == profile.id }), !matchesPrimary(profile),
      sessions[profile.id] == nil
    else {
      return
    }
    resumeProfiles.insert(profile.id)
    saveResumeProfiles()
    do {
      let session = try Session(profile, opensBrowser: opensBrowser)
      sessions[profile.id] = session
      let queue = cleanupQueues[profile.id] ?? DispatchQueue(label: "taildeck.cleanup." + profile.id.uuidString)
      cleanupQueues[profile.id] = queue
      queue.async {
        let result = Result { try Session.stopExistingDaemons(socket: session.socket) }
        DispatchQueue.main.async {
          guard self.sessions[profile.id] === session else { return }
          self.cleanupQueues[profile.id] = nil
          self.launch(profile, session, after: result)
        }
      }
    } catch { self.error = error.localizedDescription }
  }
  private func launch(_ profile: Profile, _ session: Session, after cleanup: Result<Void, Error>) {
    do {
      try cleanup.get()
      try session.launch(excluding: Set(sessions.values.map(\.port)))
      DispatchQueue.global().async {
        for _ in 0..<40 {
          if FileManager.default.fileExists(atPath: session.socket) { break }
          Thread.sleep(forTimeInterval: 0.025)
        }
        DispatchQueue.main.async {
          if self.sessions[profile.id] === session { self.refresh(only: profile.id) }
        }
      }
    } catch {
      toggle(profile, false)
      self.error = error.localizedDescription
    }
  }
  func stopAll(preserveResume: Bool = false) {
    if !preserveResume {
      resumeProfiles.removeAll()
      saveResumeProfiles()
    }
    sessions.values.forEach { $0.stop() }
    sessions.removeAll()
    conflicts = DNSConflicts()
    tunnel.apply(nil)
  }
  func refresh(only id: UUID? = nil) {
    if id == nil { checkNative() }
    for profile in profiles where id == nil || id == profile.id {
      guard let s = sessions[profile.id], !s.polling, let daemon = s.daemon else { continue }
      guard daemon.isRunning else {
        perform(s.lifecycle.daemonStopped(portTaken: !portAvailable(s.port)), profile, s)
        continue
      }
      s.polling = true
      DispatchQueue.global().async {
        let status = s.client.status()
        DispatchQueue.main.async {
          s.polling = false
          guard self.sessions[profile.id] === s else { return }
          self.objectWillChange.send()
          self.received(status, profile.id, s)
        }
      }
    }
  }
  private func received(_ status: TailscaleStatus?, _ id: UUID, _ s: Session) {
    guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
    if let status, status.connected {
      if saved[id] == nil, let suffix = savedSuffix(id) {
        saved[id] = suffix
        if suffix == self.suffix {
          toggle(profiles[i], false)
          return
        }
      }
      if let title = status.CurrentTailnet?.Name, !title.isEmpty, profiles[i].displayName != title {
        profiles[i].displayName = title
      }
    }
    let profile = profiles[i]
    let actions = s.lifecycle.observe(status, login: s.loginState) { domain in
      DNSTrust.permits(
        domain, profile: profile.trustedSuffix, installed: DNSTrust.installed(),
        legacy: legacyDomains)
    }
    for action in actions { perform(action, profile, s) }
    if status != nil { sync() }
  }
  private func perform(_ action: ProfileLifecycle.Action, _ profile: Profile, _ s: Session) {
    switch action {
    case .logIn: logIn(profile, s)
    case .openPage(let page): NSWorkspace.shared.open(page)
    case .relaunch: launch(profile, s, after: .success(()))
    case .giveUp:
      toggle(profile, false)
      error = "Couldn’t start " + profile.name + ". Try connecting again."
    }
  }
  private func logIn(_ profile: Profile, _ s: Session) {
    var options = [
      "--accept-dns=false", "--shields-up",
      "--hostname="
        + ((SCDynamicStoreCopyLocalHostName(nil) as String?)
          ?? String(ProcessInfo.processInfo.hostName.prefix { $0 != "." })),
    ]
    if let accept = profile.subnetRoutes { options.append("--accept-routes=\(accept)") }
    if !profile.server.isEmpty { options.append("--login-server=" + profile.server) }
    do {
      s.login = try s.client.logIn(options) { url in
        DispatchQueue.main.async {
          guard self.sessions[profile.id] === s else { return }
          self.objectWillChange.send()
          if let action = s.lifecycle.offered(url) { self.perform(action, profile, s) }
        }
      }
    } catch { s.lifecycle.loginCouldNotStart() }
  }
}

private let actionSize: CGFloat = 32

private struct DeckButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 14, weight: .medium))
      .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
      .padding(.horizontal, 12)
      .frame(height: actionSize)
      .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
      .contentShape(Rectangle())
      .opacity(configuration.isPressed ? 0.6 : 1)
  }
}

@discardableResult func copyToPasteboard(_ text: String) -> Bool {
  NSPasteboard.general.clearContents()
  return NSPasteboard.general.setString(text, forType: .string)
}
struct CopyAddress: View {
  let address: String
  @ViewState var token: UUID?
  var body: some View {
    Button {
      if copyToPasteboard(address) { token = UUID() }
    } label: {
      Image(systemName: token == nil ? "doc.on.doc" : "checkmark").frame(
        width: actionSize, height: actionSize
      )
      .contentShape(Rectangle())
    }.buttonStyle(.plain).help("Copy " + address).accessibilityLabel("Copy " + address)
      .task(id: token) {
        guard token != nil else { return }
        do {
          try await Task.sleep(for: .seconds(1.5))
          token = nil
        } catch {}
      }
  }
}

struct StatusDot: View {
  let color: Color
  var body: some View {
    Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
  }
}
struct NetworkDot: View {
  @ObservedObject var deck: Deck
  let id: UUID?
  var body: some View {
    let life = id.flatMap { deck.sessions[$0]?.lifecycle }
    let on = id == nil ? deck.online : life != nil
    StatusDot(color: !on ? .secondary : id == nil || life?.healthy == true ? .green : .orange)
  }
}
struct NetworkToggle: View {
  @ObservedObject var deck: Deck
  let id: UUID?
  var body: some View {
    Group {
      if let p = deck.profile(id) {
        Toggle(
          p.title,
          isOn: Binding(get: { deck.sessions[p.id] != nil }, set: { deck.toggle(p, $0) })
        ).disabled(deck.matchesPrimary(p))
      } else {
        Toggle("Primary", isOn: Binding(get: { deck.online }, set: { deck.checkNative($0) }))
          .disabled(deck.changing || deck.primary?.BackendState == "Starting")
      }
    }.labelsHidden().toggleStyle(.switch)
  }
}
struct AllToggle: View {
  @ObservedObject var deck: Deck
  var body: some View {
    Toggle("All", isOn: Binding(get: { deck.allOn }, set: { deck.setAll($0) }))
      .toggleStyle(.switch).disabled(!deck.checked || deck.changing)
  }
}
struct Notices: View {
  @ObservedObject var deck: Deck
  var body: some View {
    if !deck.error.isEmpty {
      HStack {
        notice(deck.error)
        Spacer()
        Button {
          deck.error = ""
        } label: {
          Image(systemName: "xmark")
        }.buttonStyle(.plain).foregroundStyle(.secondary).help("Dismiss")
          .accessibilityLabel("Dismiss")
      }
    }
    if !deck.routingError.isEmpty {
      notice(deck.routingError)
      Button("Retry routing") { deck.tunnel.retry() }
    }
    if deck.conflicts.filteredSearch {
      notice("Duplicate device names. Use full names for the marked devices.")
    }
  }
  func notice(_ text: String) -> some View {
    Label(text, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
  }
}

// The menu bar panel: switch networks and copy names. Everything else is in the window.
struct Panel: View {
  @ObservedObject var deck: Deck
  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismiss) private var dismiss
  @ViewState private var expanded: Set<UUID?> = []
  private func open(_ selection: Selection? = nil) {
    if let selection { deck.selection = selection }
    dismiss()
    openWindow(id: mainWindowID)
    NSApp.activate(ignoringOtherApps: true)
  }
  private var listHeight: CGFloat {
    let devices = deck.networks.filter(expanded.contains).reduce(0) { $0 + deck.devices($1).count }
    return CGFloat(min(390, deck.networks.count * 56 + devices * 40))
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 7) {
        Image(systemName: MenuIcon.symbol).font(.system(size: 20, weight: .medium))
          .accessibilityHidden(true)
        Text("TailDeck").font(.title2.weight(.semibold))
        Spacer()
        if deck.hasRows { AllToggle(deck: deck) }
      }
      Divider()
      Notices(deck: deck)
      if !deck.checked {
        ProgressView().controlSize(.small)
      } else if deck.hasRows {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(deck.networks, id: \.self) { id in
              row(id)
              if expanded.contains(id) {
                ForEach(deck.devices(id), id: \.self) { deviceRow($0).padding(.leading, 30) }
              }
            }
          }
        }.frame(height: listHeight)
        Divider()
      }
      HStack {
        Button("Open TailDeck") { open() }
        Spacer()
        Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
      }
    }.font(.system(size: 15)).padding(20).frame(width: 420)
  }
  private func row(_ id: UUID?) -> some View {
    HStack {
      Button {
        expanded.formSymmetricDifference([id])
      } label: {
        HStack(spacing: 10) {
          Image(systemName: expanded.contains(id) ? "chevron.down" : "chevron.right")
            .font(.caption).frame(width: 12)
          NetworkDot(deck: deck, id: id)
          VStack(alignment: .leading, spacing: 2) {
            Text(deck.title(id)).fontWeight(.medium).lineLimit(1)
            Text(id == nil ? "Primary · " + deck.status(id) : deck.status(id)).font(.callout)
              .foregroundStyle(.secondary)
          }
          Spacer()
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
      if let life = id.flatMap({ deck.sessions[$0]?.lifecycle }) {
        if life.pendingSuffix != nil {
          Button("Review DNS") { open(.network(id)) }
        } else if let url = life.signInURL {
          Button("Sign in") { NSWorkspace.shared.open(url) }
        }
      }
      NetworkToggle(deck: deck, id: id)
    }.frame(height: 48)
  }
  private func deviceRow(_ device: Endpoint) -> some View {
    HStack {
      Button {
        open(.device(device.network, device.address))
      } label: {
        HStack {
          StatusDot(color: device.online ? .green : .secondary)
          if deck.conflicts.ambiguous.contains(device.address.lowercased()) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
          }
          Text(device.address).lineLimit(1).truncationMode(.middle)
          Spacer()
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
        .accessibilityLabel(device.address + (device.online ? ", online" : ", offline"))
      CopyAddress(address: device.address)
    }
  }
}
enum MenuIcon {
  static let symbol = "point.3.connected.trianglepath.dotted"
}
let mainWindowID = "main"

final class AppDelegate: NSObject, NSApplicationDelegate {
  // Stay in the menu bar when macOS opens the app at login.
  func applicationDidFinishLaunching(_ notification: Notification) {
    let launch = NSAppleEventManager.shared().currentAppleEvent
    guard launch?.eventID == kAEOpenApplication,
      launch?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    else { return }
    NSApp.windows.first { $0.identifier?.rawValue == mainWindowID }?.close()
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main struct Taildeck: App {
  @NSApplicationDelegateAdaptor private var delegate: AppDelegate
  @StateObject var deck = Deck()
  var body: some Scene {
    Window("TailDeck", id: mainWindowID) { MainWindow(deck: deck) }
      .defaultSize(width: 860, height: 580)
    Settings {
      Form {
        Toggle(
          "Open at Login",
          isOn: Binding(get: { deck.loginItemEnabled }, set: { deck.setLoginItem($0) }))
        if !deck.error.isEmpty { Text(deck.error).font(.callout).foregroundStyle(.orange) }
      }.padding(20).frame(width: 340)
    }
    MenuBarExtra {
      Panel(deck: deck).buttonStyle(DeckButtonStyle()).controlSize(.regular)
    } label: {
      if deck.ready || deck.online {
        Image(systemName: MenuIcon.symbol).fontWeight(.bold)
          .accessibilityLabel("TailDeck connected")
      } else {
        Image(systemName: MenuIcon.symbol).fontWeight(.light).accessibilityLabel(
          "TailDeck disconnected")
      }
    }.menuBarExtraStyle(.window)
  }
}
