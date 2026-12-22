import Foundation

enum DNSTrust {
  static func suffix(_ raw: String?) -> String? {
    guard var raw, !raw.isEmpty else { return nil }
    if raw.last == "." { raw.removeLast() }
    let name = raw.lowercased()
    guard !name.hasPrefix("."), !name.hasSuffix("."), name.utf8.count <= 251,
      name != "localhost", name != "local", name != "arpa",
      !name.hasSuffix(".local"),
      !name.hasSuffix(".arpa") || name == "home.arpa" || name.hasSuffix(".home.arpa"),
      magicName("x." + name, suffix: nil) == "x." + name
    else { return nil }
    return name
  }

  static func builtIn(_ suffix: String) -> Bool {
    suffix.hasSuffix(".internal")
      || (suffix.hasSuffix(".ts.net") && suffix.split(separator: ".").count == 3)
  }

  static func installed() -> Set<String> {
    let uid = getuid()
    let primary = URL(fileURLWithPath: "/var/db/np.com.krishant.taildeck.dns-\(uid).json")
    let fallback = URL(fileURLWithPath: "/var/db/local.taildeck.dns-\(uid).json")
    let file = FileManager.default.fileExists(atPath: primary.path) ? primary : fallback
    let domains = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: file))) ?? []
    return Set(domains)
  }

  static func legacy() -> Set<String> {
    let primary = URL(fileURLWithPath: "/Library/LaunchDaemons/np.com.krishant.taildeck.helper.plist")
    let fallback = URL(fileURLWithPath: "/Library/LaunchDaemons/local.taildeck.helper.plist")
    let file = FileManager.default.fileExists(atPath: primary.path) ? primary : fallback
    guard let data = try? Data(contentsOf: file),
      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any],
      let args = plist["ProgramArguments"] as? [String]
    else { return [] }
    return Set(args.dropFirst(2))
  }

  static func permits(
    _ domain: String, profile: String?, installed: Set<String>, legacy: Set<String>
  ) -> Bool {
    builtIn(domain) || legacy.contains(domain) || (profile == domain && installed.contains(domain))
  }

  static func approve(_ domain: String) -> Bool {
    guard suffix(domain) == domain else { return false }
    if installed().contains(domain) { return true }
    let validator = Process()
    validator.executableURL = URL(
      fileURLWithPath: "/Library/PrivilegedHelperTools/np.com.krishant.taildeck.helper")
    validator.arguments = ["--validate-suffix", domain]
    validator.standardError = FileHandle.nullDevice
    do {
      try validator.run()
      validator.waitUntilExit()
    } catch { return false }
    guard validator.terminationStatus == 0 else { return false }
    // Pass the suffix as an argument, never as AppleScript or shell source.
    let script = """
      on run argv
        set zone to item 1 of argv
        set ownerID to item 2 of argv
        do shell script ("/Library/PrivilegedHelperTools/np.com.krishant.taildeck.helper --approve " & quoted form of ownerID & " " & quoted form of zone) with administrator privileges with prompt ("Allow TailDeck to route device names under " & zone & " for this Mac user.")
      end run
      """
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", script, domain, String(getuid())]
    p.standardError = FileHandle.nullDevice
    do {
      try p.run()
      p.waitUntilExit()
    } catch { return false }
    return p.terminationStatus == 0 && installed().contains(domain)
  }
}
