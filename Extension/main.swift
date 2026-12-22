import Foundation
import NetworkExtension

@objc(TaildeckProvider)
final class TaildeckProvider: NEPacketTunnelProvider {
  private var generation = UUID()
  // Stop stale routes if the host crashes and its loopback ports are released.
  private var expiry: DispatchWorkItem?
  private func renewLease() {
    expiry?.cancel()
    let item = DispatchWorkItem { [weak self] in
      self?.cancelTunnelWithError(NSError(domain: "Taildeck.HostUnavailable", code: 1))
    }
    expiry = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: item)
  }
  private var domains: [String] = []
  private let reader = DispatchQueue(label: "np.com.krishant.taildeck.output")
  private func update(_ data: Data, completion: @escaping (Error?) -> Void) {
    guard let routes = try? JSONDecoder().decode([String: Route].self, from: data),
      !routes.isEmpty,
      routes.allSatisfy({ magicName($0.key, suffix: nil) == $0.key && $0.value.valid })
    else {
      completion(NSError(domain: "Taildeck.InvalidRoutes", code: 1))
      return
    }
    let names = routes.keys.sorted()
    func commit() {
      data.withUnsafeBytes { bytes in
        var json = Array(bytes) + [UInt8(0)]
        json.withUnsafeMutableBytes {
          TDUpdate($0.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
      }
      self.renewLease()
      self.domains = names
      completion(nil)
    }
    if names == domains {
      commit()
      return
    }
    let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
    let ipv4 = NEIPv4Settings(addresses: ["198.19.255.254"], subnetMasks: ["255.255.255.255"])
    ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "198.19.0.0", subnetMask: "255.255.0.0")]
    settings.ipv4Settings = ipv4
    settings.mtu = 1400
    let dns = NEDNSSettings(servers: ["198.19.255.253"])
    dns.matchDomains = names
    dns.matchDomainsNoSearch = true
    settings.dnsSettings = dns
    let token = generation
    setTunnelNetworkSettings(settings) { error in
      DispatchQueue.main.async {
        guard token == self.generation else {
          completion(CancellationError())
          return
        }
        if let error { completion(error) } else { commit() }
      }
    }
  }
  override func startTunnel(
    options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void
  ) {
    DispatchQueue.main.async {
      guard let data = options?["routes"] as? Data, TDStart() == 1 else {
        completionHandler(NSError(domain: "Taildeck.Start", code: 1))
        return
      }
      self.update(data) { error in
        if let error {
          TDStop()
          completionHandler(error)
          return
        }
        self.readPackets(self.generation)
        self.reader.async {
          var packet = [UInt8](repeating: 0, count: 65536)
          while true {
            let count = packet.withUnsafeMutableBytes { TDRead($0.baseAddress, Int32($0.count)) }
            if count <= 0 { break }
            self.packetFlow.writePackets(
              [Data(packet.prefix(Int(count)))], withProtocols: [NSNumber(value: AF_INET)])
          }
        }
        completionHandler(nil)
      }
    }
  }
  private func readPackets(_ token: UUID) {
    packetFlow.readPackets { packets, protocols in
      DispatchQueue.main.async {
        guard self.generation == token else { return }
        for (packet, family) in zip(packets, protocols) where family.int32Value == AF_INET {
          packet.withUnsafeBytes {
            TDInput(UnsafeMutableRawPointer(mutating: $0.baseAddress), Int32($0.count))
          }
        }
        self.readPackets(token)
      }
    }
  }
  override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
    DispatchQueue.main.async {
      self.update(messageData) { error in completionHandler?(Data([error == nil ? 1 : 0])) }
    }
  }
  override func stopTunnel(
    with reason: NEProviderStopReason, completionHandler: @escaping () -> Void
  ) {
    DispatchQueue.main.async {
      self.expiry?.cancel()
      self.expiry = nil
      self.generation = UUID()
      self.domains = []
      TDStop()
      self.reader.async { completionHandler() }
    }
  }
}
struct Route: Decodable {
  let IP: String
  let Port: Int
  var valid: Bool {
    var addr = in_addr()
    return (20000...55000).contains(Port) && inet_pton(AF_INET, IP, &addr) == 1
      && (UInt32(bigEndian: addr.s_addr) & 0xffc0_0000) == 0x6440_0000
  }
}
autoreleasepool { NEProvider.startSystemExtensionMode() }
dispatchMain()
