import Foundation

final class Tunnel {
  var report: (Bool, String) -> Void = { _, _ in }
  private var client: Process?
  private var pipe: Pipe?
  private var desired: Data?
  private var sent: Data?
  private var last = Date.distantPast
  private var failed = false
  private let writer = DispatchQueue(label: "np.com.krishant.taildeck.routes")
  func retry() {
    failed = false
    apply(desired)
  }
  func apply(_ data: Data?) {
    desired = data
    guard let data else {
      let old = pipe
      client = nil
      pipe = nil
      sent = nil
      failed = false
      writer.async { try? old?.fileHandleForWriting.close() }
      report(false, "")
      return
    }
    guard !failed else { return }
    if client == nil {
      let p = process(bundledTool("router"), [])
      let input = Pipe()
      let output = Pipe()
      let errors = Pipe()
      p.standardInput = input
      p.standardOutput = output
      p.standardError = errors
      p.terminationHandler = { _ in
        let text = String(
          decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async {
          guard self.client === p else { return }
          self.failed = true
          self.client = nil
          self.sent = nil
          self.pipe = nil
          self.report(
            false, text.isEmpty ? "Routing helper disconnected." : String(text.prefix(240)))
        }
      }
      do { try p.run() } catch {
        failed = true
        report(false, error.localizedDescription)
        return
      }
      client = p
      pipe = input
      DispatchQueue.global().async {
        let ready = output.fileHandleForReading.availableData
        DispatchQueue.main.async {
          if self.client === p && !ready.isEmpty { self.report(true, "") }
        }
      }
    }
    guard let pipe, let client, sent != data || Date().timeIntervalSince(last) > 15 else { return }
    sent = data
    last = Date()
    writer.async {
      do { try pipe.fileHandleForWriting.write(contentsOf: data + Data([10])) } catch {
        if client.isRunning { client.terminate() }
      }
    }
  }
}
