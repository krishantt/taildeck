import Foundation

// Tests one device the way a person would ask: is it up, does its name resolve,
// does this port answer.
struct DeviceCheck {
  let address: String
  let ip: String
  let client: TailscaleClient
  // The name is a duplicate, so nothing routes it.
  let blocked: Bool

  func run(port: UInt16?) -> [String] {
    var lines = ["Peer: " + client.ping(ip), "System DNS: " + dns]
    if let port {
      lines.append("TCP \(port): " + (blocked ? "Skipped" : answers(port) ? "Open" : "Unreachable"))
    }
    return lines
  }
  private var dns: String {
    if blocked { return "Conflict" }
    if address == ip { return "IP only" }
    guard let found = resolved else { return "Failed or unexpected address" }
    return (client.socket == nil ? found == ip : found.hasPrefix("198.19."))
      ? "Resolved" : "Failed or unexpected address"
  }
  private var resolved: String? {
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var records: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(address + ".", nil, &hints, &records) == 0, let first = records else {
      return nil
    }
    defer { freeaddrinfo(first) }
    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard
      getnameinfo(
        first.pointee.ai_addr, first.pointee.ai_addrlen, &buffer,
        socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0
    else { return nil }
    return String(cString: buffer)
  }
  // The router accepts a connection before it reaches the device, so connecting
  // through macOS would call every port open. Ask the managed daemon instead.
  private func answers(_ port: UInt16) -> Bool {
    if client.socket != nil { return client.run(["nc", ip, String(port)], timeout: 6).succeeded }
    let nc = process(
      URL(fileURLWithPath: "/usr/bin/nc"), ["-nz", "-G", "4", ip, String(port)])
    do { try nc.run() } catch { return false }
    nc.waitUntilExit()
    return nc.terminationStatus == 0
  }
}
