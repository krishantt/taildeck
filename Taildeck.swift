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
final class Deck: ObservableObject {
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

struct CopyAddress: View {
  let address: String
  @ViewState var token: UUID?
  var body: some View {
    Button {
      let board = NSPasteboard.general
      board.clearContents()
      if board.setString(address, forType: .string) { token = UUID() }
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
struct Endpoint {
  let network: String
  let address: String
  let ip: String
  let client: TailscaleClient
  var managed: Bool { client.socket != nil }
}
struct DevicePage: View {
  let device: Endpoint
  let active: Bool
  let blocked: Bool
  let addressIssue: String?
  @ViewState var port = ""
  let back: () -> Void
  @ViewState var running = false
  @ViewState var result = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Button(action: back) {
        Label("TailDeck", systemImage: "chevron.left").frame(height: actionSize)
      }.buttonStyle(.plain)
        .foregroundStyle(.tint)
      Text(device.address.components(separatedBy: ".").first ?? device.address).font(.title2.bold())
      Text(device.network).foregroundStyle(.secondary)
      Divider()
      HStack {
        Text(device.address).textSelection(.enabled)
        Spacer()
        CopyAddress(address: device.address)
      }
      if device.address != device.ip {
        HStack {
          Text(device.ip).monospacedDigit()
          Spacer()
          CopyAddress(address: device.ip)
        }
      }
      if let addressIssue {
        Text(addressIssue + ". Use the full name instead of the IP address.")
          .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      Divider()
      if blocked {
        Text("Duplicate full name. TailDeck has disabled this route.").foregroundStyle(.orange)
      }
      HStack {
        TextField("TCP port (optional)", text: $port).frame(width: 150)
          .disabled(running || blocked)
        Spacer()
        Button("Test connectivity") {
          let service = UInt16(port)
          running = true
          result = ""
          DispatchQueue.global().async {
            let lines = DeviceCheck(
              address: device.address, ip: device.ip, client: device.client, blocked: blocked
            ).run(port: service)
            DispatchQueue.main.async { [lines] in
              running = false
              result = lines.joined(separator: "\n")
            }
          }
        }.disabled(running || !active || (!port.isEmpty && (UInt16(port) ?? 0) == 0))
      }
      if !active {
        Text("Disconnected").foregroundStyle(.secondary)
      } else if running {
        ProgressView().controlSize(.small)
      } else if !result.isEmpty {
        Text(result).monospacedDigit().lineSpacing(5)
      }
    }.padding(20).frame(width: 420)
  }
}

struct Panel: View {
  @ObservedObject var deck: Deck
  @ViewState var adding = false
  @ViewState var value = ""
  @ViewState var customName = ""
  @ViewState var expanded: UUID?
  @ViewState var selected: Endpoint?
  @ViewState var revoke: UUID?
  @ViewState var review: UUID?
  @ViewState var remove: Profile?
  var server: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
  @ViewState var showPrimary = false
  @ViewBuilder var primaryRow: some View {
    HStack(spacing: 12) {
      Button {
        showPrimary.toggle()
      } label: {
        HStack(spacing: 10) {
          Image(systemName: showPrimary ? "chevron.down" : "chevron.right").font(.caption)
            .frame(width: 12)
          Circle().fill(deck.online ? Color.green : Color.secondary).frame(
            width: 9, height: 9)
          VStack(alignment: .leading, spacing: 3) {
            Text(deck.primary?.CurrentTailnet?.Name ?? "Tailscale").font(
              .body.weight(.medium)
            ).lineLimit(1)
            Text("Primary").font(.callout).foregroundStyle(.secondary)
          }
          Spacer()
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
      Toggle("Primary", isOn: Binding(get: { deck.online }, set: { deck.checkNative($0) }))
        .labelsHidden().toggleStyle(.switch).disabled(
          deck.changing || deck.primary?.BackendState == "Starting")
    }
    if showPrimary {
      ForEach(deck.primary?.addresses ?? [], id: \.self) { address in
        if let ip = deck.primary?.peerIP(address) {
          deviceRow(
            Endpoint(
              network: deck.primary?.CurrentTailnet?.Name ?? "Primary", address: address,
              ip: ip, client: .native),
            online: deck.primary?.peerOnline(address) == true
          ).padding(.leading, 30)
        }
      }
    }
  }
  var listHeight: CGFloat {
    let devices = showPrimary ? (deck.primary?.addresses.count ?? 0) : 0
    let rows = (deck.primary == nil ? 0 : 52) + deck.extras.count * 56 + devices * 48
    return CGFloat(min(390, rows + (expanded == nil ? 0 : 220)))
  }
  func deviceRow(_ endpoint: Endpoint, online: Bool) -> some View {
    HStack {
      Button {
        selected = endpoint
      } label: {
        HStack {
          Circle().fill(online ? Color.green : Color.secondary).frame(width: 7, height: 7)
            .accessibilityLabel(online ? "Online" : "Offline")
          if deck.conflicts.ambiguous.contains(endpoint.address.lowercased()) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
          }
          Text(endpoint.address).lineLimit(1).truncationMode(.middle)
          Spacer()
          Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
      CopyAddress(address: endpoint.address)
    }
  }
  func active(_ endpoint: Endpoint) -> Bool {
    if let socket = endpoint.client.socket {
      return deck.sessions.values.contains {
        $0.socket == socket && $0.lifecycle.connected
          && $0.lifecycle.peers.values.contains(endpoint.ip)
      }
    }
    return deck.online && deck.primary?.peerIP(endpoint.address) == endpoint.ip
  }
  var body: some View {
    if let selected {
      DevicePage(device: selected, active: active(selected), blocked: selected.managed && deck.conflicts.blocked.contains(selected.address), addressIssue: selected.managed && active(selected) ? deck.issue(selected.ip) : nil) { self.selected = nil }
    } else {
      list
    }
  }
  var list: some View {

    VStack(alignment: .leading, spacing: 16) {
      HStack {
        HStack(spacing: 7) {
          Image(systemName: MenuIcon.symbol)
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(
              Color.primary
            )
            .accessibilityHidden(true)
          Text("TailDeck").font(.title2.weight(.semibold))
        }
        Spacer()
        if deck.hasRows {
          Toggle(
            "All",
            isOn: Binding(
              get: { deck.allOn },
              set: { on in
                if deck.primary != nil { deck.checkNative(on) }
                if on {
                  deck.extras.filter { !deck.matchesPrimary($0) }.forEach {
                    deck.toggle($0, true)
                  }
                } else {
                  deck.stopAll()
                }
              })
          ).toggleStyle(.switch).disabled(!deck.checked || deck.changing)
        }
      }
      Divider()
      if !deck.error.isEmpty {
        Text(deck.error).foregroundStyle(.orange).font(.callout).fixedSize(
          horizontal: false, vertical: true)
      }
      if !deck.routingError.isEmpty {
        Text(deck.routingError).foregroundStyle(.orange).font(.callout).fixedSize(
          horizontal: false, vertical: true)
        Button("Retry routing") { deck.tunnel.retry() }
      }
      if deck.conflicts.filteredSearch {
        Text("Duplicate device names. Use full names for the marked devices.")
          .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      if let revoke, let p = deck.extras.first(where: { $0.id == revoke }),
        let domain = p.trustedSuffix {
        Text("Forget DNS trust for \(p.title)?").font(.headline)
        Text("Disconnect this profile and require approval for \(domain) next time. Other profiles and the Mac helper’s approval stay unchanged.")
          .fixedSize(horizontal: false, vertical: true)
        HStack {
          Spacer()
          Button("Cancel") { self.revoke = nil }
          Button("Forget trust", role: .destructive) {
            deck.toggle(p, false)
            if let i = deck.profiles.firstIndex(where: { $0.id == p.id }) {
              deck.profiles[i].trustedSuffix = nil
            }
            self.revoke = nil
          }
        }
      } else if let review, let p = deck.extras.first(where: { $0.id == review }),
        let domain = deck.sessions[review]?.lifecycle.pendingSuffix
      {
        Text("Trust DNS for \(p.title)?").font(.headline)
        Text(verbatim: p.server.isEmpty ? "Tailscale" : p.server).font(.callout).foregroundStyle(
          .secondary)
        Text(verbatim: domain).font(.body.monospaced()).textSelection(.enabled).fixedSize(
          horizontal: false, vertical: true)
        Text(
          "This network can redirect matching device names on this Mac. Only trust a domain you recognize. First approval may require a Mac administrator."
        ).font(.callout).fixedSize(horizontal: false, vertical: true)
        HStack {
          Button("Disconnect") {
            deck.toggle(p, false)
            self.review = nil
          }
          Spacer()
          Button("Cancel") { self.review = nil }
          Button("Trust") { deck.trust(p, domain: domain) }
        }.disabled(deck.approving)
      } else if let pending = remove {
        Text("Delete \(pending.title) from TailDeck?").font(.headline)
        Text(
          "This disconnects the profile. Its local sign-in files and remote device registration remain."
        ).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
          Spacer()
          Button("Cancel") { remove = nil }
          Button("Delete", role: .destructive) {
            deck.toggle(pending, false)
            deck.profiles.removeAll { $0.id == pending.id }
            expanded = nil
            remove = nil
          }
        }
      } else if adding {
        Text("Custom server").font(.headline)
        TextField("Tailnet name (optional)", text: $customName).textFieldStyle(.roundedBorder)
        TextField("https://headscale.example.com", text: $value).textFieldStyle(.roundedBorder)
        HStack {
          Spacer()
          Button("Cancel") { adding = false }
          Button("Sign in") {
            deck.add(server: server, customName: customName)
            adding = false
          }.keyboardShortcut(.defaultAction).disabled(!validControlURL(server))
        }
      } else {
        if deck.checked && deck.hasRows {
          ScrollView {
            VStack(alignment: .leading, spacing: 16) {
              if deck.primary != nil { primaryRow }
              ForEach(deck.extras) { p in row(p) }
            }.padding(.vertical, 3)
          }.frame(height: listHeight)
        } else if !deck.checked {
          ProgressView().controlSize(.small)
        }
      }
      if !adding && remove == nil && revoke == nil
        && !deck.extras.contains(where: {
          $0.id == review && deck.sessions[$0.id]?.lifecycle.pendingSuffix != nil
        })
      {
        if deck.hasRows { Divider() }
        HStack {
          HStack(spacing: 0) {
            Button {
              deck.add()
            } label: {
              Label("Add tailnet", systemImage: "plus").padding(.horizontal, 12).frame(
                height: actionSize
              )
              .contentShape(Rectangle())
            }.help("Sign in with Tailscale")
            Divider().frame(height: 18)
            Button {
              customName = ""
              value = ""
              adding = true
            } label: {
              Image(systemName: "chevron.down").font(.callout.weight(.semibold)).frame(
                width: actionSize, height: actionSize
              ).contentShape(Rectangle())
            }.accessibilityLabel("Custom server").help("Use a custom control server")
          }.font(.system(size: 14, weight: .medium)).buttonStyle(.plain).background(
            .quaternary, in: RoundedRectangle(cornerRadius: 8))
          Spacer()
          Toggle(
            "Open at Login", isOn: Binding(
              get: { deck.loginItemEnabled }, set: { deck.setLoginItem($0) })
          ).toggleStyle(.switch)
          Button("Quit") {
            deck.stopAll(preserveResume: true)
            NSApp.terminate(nil)
          }.keyboardShortcut("q")
        }
      }
    }.font(.system(size: 15)).padding(20).frame(width: 420)
  }
  @ViewBuilder func subnets(_ p: Profile, _ s: Session) -> some View {
    let routes = s.lifecycle.subnets
    Toggle(
      isOn: Binding(get: { p.subnetRoutes == true }, set: { deck.setSubnetRoutes(p, $0) })
    ) {
      Text("Use subnet routes").frame(maxWidth: .infinity, alignment: .leading)
    }.toggleStyle(.switch).controlSize(.small)
      .help("Let apps on this Mac reach the private networks behind this tailnet")
    if routes.isEmpty {
      Text("No private subnets advertised").font(.callout).foregroundStyle(.secondary)
    }
    ForEach(routes, id: \.self) { route in
      let issue = p.subnetRoutes == true ? deck.issue(route) : nil
      HStack {
        Text(route).monospacedDigit().textSelection(.enabled)
        Spacer()
        if let issue { Text("Skipped: " + issue).foregroundStyle(.orange) }
      }.font(.callout).foregroundStyle(p.subnetRoutes == true ? .primary : .secondary)
    }
  }
  @ViewBuilder func row(_ p: Profile) -> some View {
    let s = deck.sessions[p.id]
    let life = s?.lifecycle
    HStack {
      Button {
        expanded = expanded == p.id ? nil : p.id
      } label: {
        HStack {
          Image(systemName: expanded == p.id ? "chevron.down" : "chevron.right").font(.caption)
            .frame(width: 12)
          Circle().fill(life == nil ? Color.secondary : life?.healthy == true ? .green : .orange)
            .frame(width: 9, height: 9)
          VStack(alignment: .leading) {
            Text(p.title).font(.body.weight(.medium)).lineLimit(1)
            Text(
              deck.matchesPrimary(p)
                ? "Same as Primary"
                : life?.health.stale == true ? "Status out of date"
                : life?.connected == true && !deck.ready ? "Starting routing" : life?.state.label ?? "Off"
            )
            .font(.callout).foregroundStyle(.secondary)
          }
          Spacer()
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
      if life?.pendingSuffix != nil {
        Button("Review DNS") { review = p.id }
      } else if let url = life?.signInURL {
        Button("Sign in") { NSWorkspace.shared.open(url) }
      } else if life?.opensBrowser == true {
        ProgressView().controlSize(.small)
        Button("Sign in") {}.disabled(true)
      }
      Button {
        remove = p
      } label: {
        Image(systemName: "trash").frame(width: actionSize, height: actionSize).contentShape(
          Rectangle())
      }.buttonStyle(.plain).foregroundStyle(.secondary).help("Delete tailnet").accessibilityLabel(
        "Delete tailnet")
      Toggle(p.title, isOn: Binding(get: { s != nil }, set: { deck.toggle(p, $0) })).labelsHidden()
        .toggleStyle(.switch).disabled(deck.matchesPrimary(p))
    }
    if expanded == p.id {
      VStack(alignment: .leading, spacing: 8) {
        Text(p.server.isEmpty ? "Tailscale" : p.server).font(.caption).foregroundStyle(.secondary)
        if let domain = p.trustedSuffix, !DNSTrust.builtIn(domain), !DNSTrust.legacy().contains(domain) {
          HStack {
            Text(domain).font(.callout).lineLimit(1)
            Spacer()
            Button("Forget trust") { revoke = p.id }
          }
        }
        if let s {
          if let last = s.lifecycle.health.lastSuccess {
            Text("Last checked \(last.formatted(date: .abbreviated, time: .standard))")
              .font(.caption).foregroundStyle(.secondary)
          }
          if s.lifecycle.connected { subnets(p, s) }
          ForEach(s.lifecycle.peers.keys.sorted(), id: \.self) { name in
            if let ip = s.lifecycle.peers[name] {
              deviceRow(
                Endpoint(network: p.title, address: name, ip: ip, client: s.client),
                online: s.lifecycle.healthy && s.lifecycle.onlinePeers.contains(name))
            }
          }
        }
      }.padding(.leading, 20)
    }
  }
}
private enum MenuIcon {
  static let symbol = "point.3.connected.trianglepath.dotted"

}

@main struct Taildeck: App {
  @StateObject var deck = Deck()
  var body: some Scene {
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
