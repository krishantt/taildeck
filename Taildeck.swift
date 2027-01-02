import SwiftUI
import UserNotifications

typealias ViewState<T> = SwiftUI.State<T>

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

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  // Opens the window on a network.
  var show: (UUID) -> Void = { _ in }
  func applicationWillFinishLaunching(_ notification: Notification) {
    UNUserNotificationCenter.current().delegate = self
  }
  // macOS asks for permission the first time, and hides these while TailDeck is in front.
  func notify(_ id: UUID, _ text: String) {
    let content = UNMutableNotificationContent()
    content.title = "TailDeck"
    content.body = text
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert]) { granted, _ in
      guard granted else { return }
      // One per network: a newer message replaces the last.
      center.add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil))
    }
  }
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler done: @escaping () -> Void
  ) {
    if let id = UUID(uuidString: response.notification.request.identifier) { show(id) }
    done()
  }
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

// The menu bar icon is always on screen, so it also connects notifications.
private struct MenuLabel: View {
  @ObservedObject var deck: Deck
  let delegate: AppDelegate
  @Environment(\.openWindow) private var openWindow
  var body: some View {
    let on = deck.ready || deck.online
    Image(systemName: MenuIcon.symbol).fontWeight(on ? .bold : .light)
      .accessibilityLabel(on ? "TailDeck connected" : "TailDeck disconnected")
      .onAppear {
        deck.notify = delegate.notify
        delegate.show = { id in
          deck.selection = .network(id)
          openWindow(id: mainWindowID)
          NSApp.activate(ignoringOtherApps: true)
        }
      }
  }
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
      MenuLabel(deck: deck, delegate: delegate)
    }.menuBarExtraStyle(.window)
  }
}
