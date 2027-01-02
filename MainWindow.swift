import SwiftUI

struct MainWindow: View {
  @ObservedObject var deck: Deck
  @ViewState private var query = ""
  @ViewState private var collapsed: Set<UUID?> = []
  @ViewState private var addingServer = false

  var body: some View {
    NavigationSplitView {
      List(selection: $deck.selection) {
        ForEach(deck.networks, id: \.self) { id in
          let devices = matches(id)
          if query.isEmpty || !devices.isEmpty {
            DisclosureGroup(isExpanded: expansion(id)) {
              ForEach(devices, id: \.address) { device in
                DeviceRow(
                  device: device,
                  ambiguous: deck.conflicts.ambiguous.contains(device.address.lowercased())
                ).tag(Selection.device(id, device.address))
              }
            } label: {
              NetworkRow(deck: deck, id: id).tag(Selection.network(id))
            }
          }
        }
      }
      .searchable(text: $query, placement: .sidebar, prompt: "Search devices")
      .overlay {
        if !query.isEmpty && deck.networks.allSatisfy({ matches($0).isEmpty }) {
          ContentUnavailableView.search(text: query)
        }
      }
      .safeAreaInset(edge: .bottom) {
        HStack {
          AddMenu(deck: deck, addingServer: $addingServer).menuStyle(.borderlessButton).fixedSize()
          Spacer()
          if deck.hasRows { AllToggle(deck: deck).controlSize(.small) }
        }.padding(12).background(.bar)
      }
      .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 380)
    } detail: {
      VStack(alignment: .leading, spacing: 0) {
        VStack(alignment: .leading, spacing: 8) { Notices(deck: deck) }
          .padding([.horizontal, .top], deck.hasNotices ? 24 : 0)
        page
      }
    }
    .frame(minWidth: 700, minHeight: 440)
    .sheet(isPresented: $addingServer) { ServerForm(deck: deck) }
    .onChange(of: deck.networks, initial: true) { _, networks in
      if let selection = deck.selection, networks.contains(selection.network) { return }
      deck.selection = networks.first.map { .network($0) }
    }
  }
  private func matches(_ id: UUID?) -> [Endpoint] {
    deck.devices(id).filter {
      query.isEmpty || $0.address.localizedCaseInsensitiveContains(query) || $0.ip.contains(query)
    }
  }
  private func expansion(_ id: UUID?) -> Binding<Bool> {
    Binding(
      get: { !query.isEmpty || !collapsed.contains(id) },
      set: { if $0 { collapsed.remove(id) } else { collapsed.insert(id) } })
  }
  @ViewBuilder private var page: some View {
    if !deck.checked {
      ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let selection = deck.selection, deck.networks.contains(selection.network) {
      // A device that left its network falls back to the network's page.
      if case .device(let id, let address) = selection,
        let device = deck.devices(id).first(where: { $0.address == address })
      {
        DevicePage(
          device: device, network: deck.title(id),
          blocked: device.managed && deck.conflicts.blocked.contains(address),
          addressIssue: device.managed ? deck.issue(device.ip) : nil
        ).id(selection)
      } else {
        NetworkPage(deck: deck, id: selection.network).id(selection.network)
      }
    } else {
      ContentUnavailableView {
        Label("No networks yet", systemImage: MenuIcon.symbol)
      } description: {
        Text("Add a Tailscale or Headscale network to reach its devices from this Mac.")
      } actions: {
        AddMenu(deck: deck, addingServer: $addingServer).fixedSize()
      }
    }
  }
}

private struct AddMenu: View {
  let deck: Deck
  @Binding var addingServer: Bool
  var body: some View {
    Menu {
      Button("Sign in with Tailscale") { deck.add() }
      Button("Custom server…") { addingServer = true }
    } label: {
      Label("Add tailnet", systemImage: "plus")
    }
  }
}

private struct ServerForm: View {
  let deck: Deck
  @Environment(\.dismiss) private var dismiss
  @ViewState private var name = ""
  @ViewState private var value = ""
  var body: some View {
    let server = value.trimmingCharacters(in: .whitespacesAndNewlines)
    VStack(alignment: .leading, spacing: 14) {
      Text("Custom server").font(.headline)
      TextField("Tailnet name (optional)", text: $name)
      TextField("https://headscale.example.com", text: $value)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Sign in") {
          deck.add(server: server, customName: name)
          dismiss()
        }.keyboardShortcut(.defaultAction).disabled(!validControlURL(server))
      }
    }.textFieldStyle(.roundedBorder).padding(20).frame(width: 380)
  }
}

private struct RenameForm: View {
  let deck: Deck
  let profile: Profile
  @Environment(\.dismiss) private var dismiss
  @ViewState private var name: String
  init(deck: Deck, profile: Profile) {
    self.deck = deck
    self.profile = profile
    _name = ViewState(initialValue: profile.customName ?? "")
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Rename \(profile.title)").font(.headline)
      TextField(profile.displayName ?? profile.name, text: $name).textFieldStyle(.roundedBorder)
      Text("Only changes the name in TailDeck. Leave it empty to use the network’s own name.")
        .font(.callout).foregroundStyle(.secondary)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Rename") {
          deck.rename(profile.id, name)
          dismiss()
        }.keyboardShortcut(.defaultAction)
      }
    }.padding(20).frame(width: 380)
  }
}

private struct NetworkRow: View {
  @ObservedObject var deck: Deck
  let id: UUID?
  var body: some View {
    HStack(spacing: 8) {
      NetworkDot(deck: deck, id: id)
      VStack(alignment: .leading, spacing: 1) {
        Text(deck.title(id)).fontWeight(.semibold).lineLimit(1)
        Text(deck.status(id)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
      Spacer()
      NetworkToggle(deck: deck, id: id).controlSize(.mini)
    }.padding(.vertical, 4)
  }
}

private struct DeviceRow: View {
  let device: Endpoint
  let ambiguous: Bool
  var body: some View {
    HStack(spacing: 8) {
      StatusDot(color: device.online ? .green : .secondary)
      VStack(alignment: .leading, spacing: 1) {
        Text(device.name).lineLimit(1)
        if device.name != device.ip {
          Text(device.ip).font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
      }
      Spacer()
      if ambiguous {
        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
          .help("Another network has a device with this name. Use the full name.")
          .accessibilityLabel("Duplicate name")
      }
    }
    .padding(.vertical, 2).help(device.address)
    .accessibilityElement(children: .combine).accessibilityValue(device.online ? "Online" : "Offline")
    .contextMenu {
      Button("Copy name") { copyToPasteboard(device.address) }
      Button("Copy IP address") { copyToPasteboard(device.ip) }
      Divider()
      OpenActions(address: device.address)
    }
  }
}

private struct OpenActions: View {
  let address: String
  var body: some View {
    action("Open in browser", "globe", "http")
    action("SSH", "terminal", "ssh")
    action("File sharing", "folder", "smb")
  }
  @ViewBuilder private func action(_ title: String, _ icon: String, _ scheme: String) -> some View {
    if let url = serviceURL(scheme, address) {
      Button(title, systemImage: icon) { NSWorkspace.shared.open(url) }.help(url.absoluteString)
    }
  }
}

private struct AddressRow: View {
  let label: String
  let value: String
  init(_ label: String, _ value: String) {
    self.label = label
    self.value = value
  }
  var body: some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text(label).font(.callout).foregroundStyle(.secondary)
        Text(value).monospacedDigit().textSelection(.enabled)
      }
      Spacer()
      CopyAddress(address: value)
    }
  }
}

// A titled group of rows with a hairline border.
private struct Card<Content: View>: View {
  let title: String
  @ViewBuilder let content: Content
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(.headline)
      VStack(alignment: .leading, spacing: 12) { content }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }
  }
}

private struct SpreadRow: LabeledContentStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack {
      configuration.label.foregroundStyle(.secondary)
      Spacer()
      configuration.content.textSelection(.enabled)
    }
  }
}

private struct Page<Header: View, Content: View>: View {
  @ViewBuilder let header: Header
  @ViewBuilder let content: Content
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        HStack { header }
        content
      }.labeledContentStyle(SpreadRow()).padding(24).frame(maxWidth: 640, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

// Sends this Mac's internet traffic through a device on the Primary.
private struct ExitNodeCard: View {
  @ObservedObject var deck: Deck
  private static let missing = "missing"
  var body: some View {
    let nodes = deck.primary?.exitNodes ?? []
    let using = deck.primary?.ExitNodeStatus != nil
    let current = deck.exitNode
    if using || !nodes.isEmpty {
      Card(title: "Exit node") {
        Picker(
          "Send internet traffic through",
          selection: Binding(
            get: { using ? current?.ip ?? Self.missing : "" }, set: { deck.setExitNode($0) })
        ) {
          Text("None").tag("")
          if using && current == nil { Text("Unavailable device").tag(Self.missing) }
          ForEach(nodes, id: \.ip) { node in
            Text(node.address + (node.device.Online == true ? "" : " (offline)")).tag(node.ip)
          }
        }
        if using, current?.online != true {
          Text("This exit node is offline. Internet access may stop until it returns or you choose None.")
            .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        if using, let lan = deck.lanAccess {
          Toggle(isOn: Binding(get: { lan }, set: { deck.setLANAccess($0) })) {
            Text("Allow local network access").frame(maxWidth: .infinity, alignment: .leading)
          }.toggleStyle(.switch)
        }
      }.disabled(deck.changing)
    }
  }
}

private struct NetworkPage: View {
  @ObservedObject var deck: Deck
  let id: UUID?
  @ViewState private var forgetting = false
  @ViewState private var deleting = false
  @ViewState private var renaming = false
  var body: some View {
    let devices = deck.devices(id)
    let profile = deck.profile(id)
    let life = id.flatMap { deck.sessions[$0]?.lifecycle }
    Page {
      VStack(alignment: .leading, spacing: 4) {
        Text(deck.title(id)).font(.title.bold()).textSelection(.enabled)
        HStack(spacing: 6) {
          NetworkDot(deck: deck, id: id)
          Text(deck.status(id)).foregroundStyle(.secondary)
        }
      }
      Spacer()
      if let url = life?.signInURL {
        Button("Sign in") { NSWorkspace.shared.open(url) }.buttonStyle(.borderedProminent)
      } else if life?.opensBrowser == true {
        ProgressView().controlSize(.small)
      }
      NetworkToggle(deck: deck, id: id)
    } content: {
      if let profile, let domain = life?.pendingSuffix { trust(profile, domain) }
      Card(title: "Network") {
        LabeledContent(
          "Account", value: profile == nil ? "Primary, from the Tailscale app" : "Managed by TailDeck")
        if let profile {
          LabeledContent("Server", value: profile.server.isEmpty ? "Tailscale" : profile.server)
        }
        if !devices.isEmpty {
          LabeledContent(
            "Devices", value: "\(devices.filter(\.online).count) online of \(devices.count)")
        }
        if let last = life?.health.lastSuccess {
          LabeledContent("Last checked", value: last.formatted(date: .abbreviated, time: .standard))
        }
        if let domain = profile?.trustedSuffix, !DNSTrust.builtIn(domain),
          !DNSTrust.legacy().contains(domain)
        {
          LabeledContent("Trusted DNS domain") {
            Text(domain)
            Button("Forget trust") { forgetting = true }
          }
        }
      }
      if id == nil, deck.online { ExitNodeCard(deck: deck) }
      if let mac = deck.thisMac(id) {
        Card(title: "This Mac") {
          if let name = mac.name { AddressRow("Full name", name) }
          ForEach(mac.TailscaleIPs ?? [], id: \.self) { AddressRow("IP address", $0) }
          if profile != nil {
            Text("Devices on this network can’t open connections to this Mac through TailDeck.")
              .font(.callout).foregroundStyle(.secondary)
          }
        }
      }
      if let profile, let life, life.connected { subnets(profile, life.subnets) }
      if profile != nil {
        HStack {
          Button("Rename…") { renaming = true }
          Button("Delete tailnet…", role: .destructive) { deleting = true }
        }
      }
    }
    .sheet(isPresented: $renaming) {
      if let profile { RenameForm(deck: deck, profile: profile) }
    }
    .alert("Forget DNS trust for \(deck.title(id))?", isPresented: $forgetting) {
      Button("Forget trust", role: .destructive) {
        guard let profile else { return }
        deck.toggle(profile, false)
        if let i = deck.profiles.firstIndex(where: { $0.id == id }) {
          deck.profiles[i].trustedSuffix = nil
        }
      }
    } message: {
      Text(
        "Disconnect this profile and require approval for \(profile?.trustedSuffix ?? "its domain") next time. Other profiles and the Mac helper’s approval stay unchanged."
      )
    }
    .alert("Delete \(deck.title(id)) from TailDeck?", isPresented: $deleting) {
      Button("Delete", role: .destructive) {
        guard let profile else { return }
        deck.toggle(profile, false)
        deck.profiles.removeAll { $0.id == id }
      }
    } message: {
      Text(
        "This disconnects the profile. Its local sign-in files and remote device registration remain."
      )
    }
  }
  private func trust(_ profile: Profile, _ domain: String) -> some View {
    Card(title: "Trust DNS for this network?") {
      Text(verbatim: domain).font(.body.monospaced()).textSelection(.enabled)
      Text(
        "This network can redirect matching device names on this Mac. Only trust a domain you recognize. First approval may require a Mac administrator."
      ).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Disconnect") { deck.toggle(profile, false) }
        Spacer()
        Button("Trust") { deck.trust(profile, domain: domain) }.buttonStyle(.borderedProminent)
      }.disabled(deck.approving)
    }
  }
  private func subnets(_ profile: Profile, _ routes: [String]) -> some View {
    let on = profile.subnetRoutes == true
    return Card(title: "Subnet routes") {
      Toggle(isOn: Binding(get: { on }, set: { deck.setSubnetRoutes(profile, $0) })) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Use subnet routes")
          Text("Let apps on this Mac reach the private networks behind this tailnet")
            .font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
      }.toggleStyle(.switch)
      Divider()
      if routes.isEmpty { Text("No private subnets advertised").foregroundStyle(.secondary) }
      ForEach(routes, id: \.self) { route in
        HStack {
          Text(route).monospacedDigit().textSelection(.enabled)
          Spacer()
          if on, let issue = deck.issue(route) {
            Text("Skipped: " + issue).foregroundStyle(.orange)
          }
        }.font(.callout).foregroundStyle(on ? .primary : .secondary)
      }
    }
  }
}

private struct DevicePage: View {
  let device: Endpoint
  let network: String
  let blocked: Bool
  let addressIssue: String?
  @ViewState private var port = ""
  @ViewState private var running = false
  @ViewState private var result = ""
  var body: some View {
    Page {
      VStack(alignment: .leading, spacing: 4) {
        Text(device.name).font(.title.bold()).textSelection(.enabled)
        HStack(spacing: 6) {
          StatusDot(color: device.online ? .green : .secondary)
          Text((device.online ? "Online" : "Offline") + " · " + network).foregroundStyle(.secondary)
        }
      }
    } content: {
      Card(title: "Addresses") {
        if device.address != device.ip {
          AddressRow("Full name", device.address)
          Divider()
        }
        AddressRow("IP address", device.ip)
        ForEach((device.details.TailscaleIPs ?? []).filter { $0 != device.ip }, id: \.self) {
          AddressRow(
            !$0.contains(":") ? "IP address"
              : device.managed ? "IPv6 address (use the full name instead)" : "IPv6 address", $0)
        }
        if blocked {
          Text("Duplicate full name. TailDeck has disabled this route.").foregroundStyle(.orange)
        }
        if let addressIssue {
          Text(addressIssue + ". Use the full name instead of the IP address.")
            .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
      }
      if !blocked {
        HStack { OpenActions(address: device.address) }
      }
      if !details.isEmpty {
        Card(title: "Details") {
          ForEach(details, id: \.label) { LabeledContent($0.label, value: $0.value) }
        }
      }
      Card(title: "Connectivity") {
        HStack {
          TextField("TCP port (optional)", text: $port).textFieldStyle(.roundedBorder)
            .frame(width: 150).disabled(running || blocked)
          Spacer()
          if running { ProgressView().controlSize(.small) }
          Button("Test connectivity", action: test)
            .disabled(running || (!port.isEmpty && (UInt16(port) ?? 0) == 0))
        }
        if !result.isEmpty {
          Divider()
          Text(result).monospacedDigit().lineSpacing(5).textSelection(.enabled)
        }
      }
    }
  }
  private var details: [(label: String, value: String)] {
    let routes = (device.details.PrimaryRoutes ?? []).joined(separator: ", ")
    let seen = device.online ? nil : statusDate(device.details.LastSeen)
    let expiry = statusDate(device.details.KeyExpiry)
    return [
      ("System", device.details.OS),
      ("Last seen", seen?.formatted(date: .abbreviated, time: .shortened)),
      (expiry.map { $0 < Date() } == true ? "Key expired" : "Key expires",
        expiry?.formatted(date: .abbreviated, time: .omitted)),
      ("Routes", routes),
    ].compactMap { label, value in value.flatMap { $0.isEmpty ? nil : (label, $0) } }
  }
  private func test() {
    let service = UInt16(port)
    let check = DeviceCheck(
      address: device.address, ip: device.ip, client: device.client, blocked: blocked)
    running = true
    result = ""
    DispatchQueue.global().async {
      let lines = check.run(port: service)
      DispatchQueue.main.async {
        running = false
        result = lines.joined(separator: "\n")
      }
    }
  }
}
