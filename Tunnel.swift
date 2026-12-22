import Foundation
import NetworkExtension
import SystemExtensions

final class Tunnel: NSObject, OSSystemExtensionRequestDelegate {
  static let identifier = "np.com.krishant.taildeck.tunnel"
  var report: (Bool, String) -> Void = { _, _ in }
  private var manager: NETunnelProviderManager?
  private var desired: Data?
  private var sent: Data?
  private var busy = false
  private var failed = false
  private var observer: NSObjectProtocol?
  private var installed = false
  private var lastSent = Date.distantPast

  func apply(_ data: Data?) {
    desired = data
    if data == nil {
      manager?.connection.stopVPNTunnel()
      sent = nil
      failed = false
      report(false, "")
      return
    }
    reconcile()
  }
  func retry() {
    failed = false
    reconcile()
  }
  private func fail(_ message: String) {
    busy = false
    failed = true
    report(false, message)
  }
  private func reconcile() {
    guard !busy, !failed, let data = desired else { return }
    if !installed {
      guard
        Bundle.main.url(
          forResource: "embedded", withExtension: "provisionprofile", subdirectory: nil) != nil
          || FileManager.default.fileExists(
            atPath: Bundle.main.bundlePath + "/Contents/embedded.provisionprofile")
      else {
        fail("Install the provisioned Taildeck build to enable VPN routing.")
        return
      }
      busy = true
      let req = OSSystemExtensionRequest.activationRequest(
        forExtensionWithIdentifier: Self.identifier, queue: .main)
      req.delegate = self
      OSSystemExtensionManager.shared.submitRequest(req)
      return
    }
    guard let manager else {
      configure()
      return
    }
    guard let session = manager.connection as? NETunnelProviderSession else {
      fail("Missing VPN session.")
      return
    }
    do {
      switch session.status {
      case .connected:
        guard sent != data || Date().timeIntervalSince(lastSent) > 15 else { return }
        busy = true
        try session.sendProviderMessage(data) { [weak self] result in
          DispatchQueue.main.async {
            guard let self else { return }
            self.busy = false
            guard self.desired != nil else { return }
            guard result == Data([1]) else {
              self.fail("Could not update VPN routes.")
              return
            }
            self.sent = data
            self.lastSent = Date()
            self.report(true, "")
            self.reconcile()
          }
        }
      case .disconnected:
        sent = nil
        try session.startTunnel(options: ["routes": data as NSData])
      case .invalid: fail("Taildeck VPN configuration is unavailable.")
      default: break
      }
    } catch { fail(error.localizedDescription) }
  }
  private func configure() {
    busy = true
    NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
      guard let self else { return }
      if let error {
        self.fail(error.localizedDescription)
        return
      }
      let existing = managers?.first {
        ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
          == Self.identifier
      }
      let manager = existing ?? NETunnelProviderManager()
      if existing != nil && manager.isEnabled {
        self.attach(manager)
        return
      }
      guard self.desired != nil else {
        self.busy = false
        return
      }
      let config = NETunnelProviderProtocol()
      config.providerBundleIdentifier = Self.identifier
      config.serverAddress = "Taildeck"
      manager.protocolConfiguration = config
      manager.localizedDescription = "Taildeck"
      manager.isEnabled = true
      manager.saveToPreferences { error in
        if let error {
          self.fail(error.localizedDescription)
          return
        }
        manager.loadFromPreferences { error in
          if let error {
            self.fail(error.localizedDescription)
            return
          }
          self.attach(manager)
        }
      }
    }
  }
  private func attach(_ manager: NETunnelProviderManager) {
    self.manager = manager
    observer = NotificationCenter.default.addObserver(
      forName: .NEVPNStatusDidChange, object: manager.connection, queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      switch manager.connection.status {
      case .connected:
        if self.desired == nil { manager.connection.stopVPNTunnel() } else { self.reconcile() }
      case .disconnected:
        self.sent = nil
        if self.desired != nil { self.fail("Taildeck VPN disconnected.") }
      default: break
      }
    }
    busy = false
    reconcile()
  }
  func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
    report(false, "Allow Taildeck in System Settings to continue.")
  }
  func request(
    _ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result
  ) {
    guard result == .completed else {
      fail("Restart your Mac to finish enabling Taildeck.")
      return
    }
    installed = true
    busy = false
    reconcile()
  }
  func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
    fail(error.localizedDescription)
  }
  func request(
    _ request: OSSystemExtensionRequest,
    actionForReplacingExtension existing: OSSystemExtensionProperties,
    withExtension ext: OSSystemExtensionProperties
  ) -> OSSystemExtensionRequest.ReplacementAction { .replace }
}
