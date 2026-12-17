// TouchStats — load, temperatures, fans, network and Claude/Cursor limits in the Touch Bar and menu bar.
//
// Build:  ./build.sh --install   (see README.md)
// Check:  build/TouchStats.app/Contents/MacOS/TouchStats --once

import Cocoa
import IOKit
import IOKit.ps
import ServiceManagement
import SystemConfiguration
import CoreWLAN
import CommonCrypto

// MARK: - SMC (temperatures and fans)

final class SMC {
    private struct Version { var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0; var release: UInt16 = 0 }
    private struct PLimit { var version: UInt16 = 0, length: UInt16 = 0; var cpu: UInt32 = 0, gpu: UInt32 = 0, mem: UInt32 = 0 }
    private struct KeyInfo { var size: UInt32 = 0; var type: UInt32 = 0; var attributes: UInt8 = 0 }
    private typealias Bytes = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                               UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
    private struct Param {   // mirrors the kernel's SMCKeyData_t, 80 bytes
        var key: UInt32 = 0
        var version = Version()
        var pLimit = PLimit()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var command: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: Bytes = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private var connection: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard MemoryLayout<Param>.stride == 80,
              IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess else { return nil }
    }

    deinit { IOServiceClose(connection) }

    private static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    private func call(_ input: inout Param) -> Param? {
        var output = Param()
        var size = MemoryLayout<Param>.stride
        let r = IOConnectCallStructMethod(connection, 2, &input, MemoryLayout<Param>.stride, &output, &size)
        return r == kIOReturnSuccess && output.result == 0 ? output : nil
    }

    func value(_ key: String) -> Double? {
        var input = Param()
        input.key = Self.fourCC(key)
        input.command = 9                       // get the key's type and size
        guard let info = call(&input) else { return nil }
        input.keyInfo.size = info.keyInfo.size
        input.command = 5                       // read the value
        guard let out = call(&input) else { return nil }
        let b = withUnsafeBytes(of: out.bytes) { Array($0.prefix(Int(info.keyInfo.size))) }
        guard !b.isEmpty else { return nil }

        switch info.keyInfo.type {
        case Self.fourCC("sp78") where b.count >= 2:
            return Double(Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))) / 256
        case Self.fourCC("fpe2") where b.count >= 2:
            return Double(UInt16(b[0]) << 8 | UInt16(b[1])) / 4
        case Self.fourCC("flt ") where b.count >= 4:
            return Double(Float(bitPattern: UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24))
        case Self.fourCC("ui8 "):
            return Double(b[0])
        case Self.fourCC("ui16") where b.count >= 2:
            return Double(UInt16(b[0]) << 8 | UInt16(b[1]))
        default:
            return nil
        }
    }

    /// The first plausible temperature from a list of keys.
    func temperature(_ keys: [String]) -> Double? {
        for key in keys { if let t = value(key), t > 1, t < 130 { return t } }
        return nil
    }
}

// MARK: - System stats

struct FanReading {
    var rpm: Double       // average speed of all fans
    var load: Double      // 0% = minimum rpm, 100% = maximum rpm
    var perFan: [Double]
}

final class SystemStats {
    private var previousTicks: host_cpu_load_info?
    private let smc = SMC()

    /// CPU load in percent since the previous call (the first call returns nil).
    func cpu() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        defer { previousTicks = info }
        guard let prev = previousTicks else { return nil }

        let user = Double(info.cpu_ticks.0 &- prev.cpu_ticks.0)
        let system = Double(info.cpu_ticks.1 &- prev.cpu_ticks.1)
        let idle = Double(info.cpu_ticks.2 &- prev.cpu_ticks.2)
        let nice = Double(info.cpu_ticks.3 &- prev.cpu_ticks.3)
        let total = user + system + idle + nice
        return total > 0 ? (user + system + nice) / total * 100 : nil
    }

    /// Memory used in percent (like "Memory Used" in Activity Monitor).
    func memory() -> Double? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let page = Double(vm_kernel_page_size)
        let appPages = Double(stats.internal_page_count) - Double(stats.purgeable_count)
        let used = (appPages + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page
        return used / Double(ProcessInfo.processInfo.physicalMemory) * 100
    }

    /// Intel and AMD GPU load, %.
    func gpus() -> (intel: Double?, amd: Double?) {
        var intel: Double?, amd: Double?
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return (nil, nil)
        }
        defer { IOObjectRelease(iterator) }
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            var name = [CChar](repeating: 0, count: 128)
            IOObjectGetClass(entry, &name)
            let className = String(cString: name)
            if let stats = IORegistryEntryCreateCFProperty(entry, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
               let util = (stats["Device Utilization %"] as? NSNumber)?.doubleValue {
                if className.contains("Intel") { intel = util }
                else { amd = util }   // AMD/Radeon, or the built-in GPU on Apple Silicon
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }
        return (intel, amd)
    }

    /// CPU temperature, °C.
    func cpuTemperature() -> Double? {
        smc?.temperature(["TCXC", "TC0F", "TC0E", "TC0D", "TC0P", "TC0H", "Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D"])
    }

    /// GPU temperature, °C.
    func gpuTemperature() -> Double? {
        smc?.temperature(["TGDD", "TG0D", "TGDE", "TG0P", "TG0H", "Tg05", "Tg0D", "Tg0f", "Tg0j"])
    }

    /// Fan speeds.
    func fans() -> FanReading? {
        guard let smc, let count = smc.value("FNum"), count > 0 else { return nil }
        var rpms: [Double] = [], loads: [Double] = []
        for i in 0..<Int(count) {
            guard let rpm = smc.value("F\(i)Ac") else { continue }
            rpms.append(rpm)
            if let min = smc.value("F\(i)Mn"), let max = smc.value("F\(i)Mx"), max > min {
                loads.append(Swift.max(0, Swift.min(100, (rpm - min) / (max - min) * 100)))
            }
        }
        guard !rpms.isEmpty else { return nil }
        let avg = rpms.reduce(0, +) / Double(rpms.count)
        let load = loads.isEmpty ? 0 : loads.reduce(0, +) / Double(loads.count)
        return FanReading(rpm: avg, load: load, perFan: rpms)
    }

    /// Battery charge and whether it's charging (nil on Macs without a battery).
    func battery() -> (percent: Int, charging: Bool)? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in sources {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            return (current * 100 / max, charging)
        }
        return nil
    }
}

// MARK: - Network (Wi-Fi, or Ethernet through an adapter)

struct NetReading {
    var bsd: String         // en0, en5…
    var name: String        // for the menu: "Wi-Fi", "Ethernet", "VPN"…
    var short: String       // for the Touch Bar: "Wi-Fi", "LAN", "VPN"
    var down: Double        // bytes/s
    var up: Double          // bytes/s
    var linkMbps: Double?   // link speed: the current Wi-Fi link rate, or 100/1000 Mbps on a cable

    /// Link usage, %: how close current traffic is to the link speed.
    var load: Double? {
        guard let link = linkMbps, link > 0 else { return nil }
        return min(100, max(down, up) * 8 / (link * 1_000_000) * 100)
    }
}

/// Bytes per second as megabits per second: "0.4 Mbps", "12.4 Mbps", "245 Mbps".
func mbps(_ bytesPerSecond: Double) -> String {
    let value = bytesPerSecond * 8 / 1_000_000
    return (value < 10 ? String(format: "%.1f", value) : String(format: "%.0f", value)) + " Mbps"
}

final class NetworkStats {
    private var previous: (bytesIn: UInt64, bytesOut: UInt64, time: TimeInterval, bsd: String)?
    private let store = SCDynamicStoreCreate(nil, "TouchStats" as CFString, nil, nil)

    /// Which interface carries internet traffic right now (en0 — Wi-Fi, en5 — a USB adapter, etc.).
    private func primaryInterface() -> String? {
        guard let store,
              let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        else { return nil }
        return global["PrimaryInterface"] as? String
    }

    /// Interface type: macOS reports any USB/Thunderbolt adapter with a cable as Ethernet.
    func kind(of bsd: String) -> (name: String, short: String) {
        if bsd.hasPrefix("utun") || bsd.hasPrefix("ipsec") || bsd.hasPrefix("ppp") { return ("VPN", "VPN") }
        let all = (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? []
        for interface in all where (SCNetworkInterfaceGetBSDName(interface) as String?) == bsd {
            let type = SCNetworkInterfaceGetInterfaceType(interface) as String? ?? ""
            if type == (kSCNetworkInterfaceTypeIEEE80211 as String) { return ("Wi-Fi", "Wi-Fi") }
            if type == (kSCNetworkInterfaceTypeEthernet as String) { return ("Ethernet", "LAN") }
            return (SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? ?? bsd, "Net")
        }
        return (bsd, "Net")
    }

    /// The interface's 64-bit byte counters and link speed from the kernel.
    private func counters(_ bsd: String) -> (bytesIn: UInt64, bytesOut: UInt64, baud: UInt64)? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0 else { return nil }
        let index = if_nametoindex(bsd)
        return buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= length {
                    let info = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    if UInt32(info.ifm_index) == index {
                        return (info.ifm_data.ifi_ibytes, info.ifm_data.ifi_obytes, UInt64(info.ifm_data.ifi_baudrate))
                    }
                }
                guard header.ifm_msglen > 0 else { break }
                offset += Int(header.ifm_msglen)
            }
            return nil
        }
    }

    /// nil means offline. Traffic is measured between two calls (every 2 seconds).
    func read() -> NetReading? {
        guard let bsd = primaryInterface(), let now = counters(bsd) else {
            previous = nil
            return nil
        }
        let time = ProcessInfo.processInfo.systemUptime
        defer { previous = (now.bytesIn, now.bytesOut, time, bsd) }

        let (name, short) = kind(of: bsd)
        var link: Double?
        if name == "Wi-Fi" {
            link = CWWiFiClient.shared().interface(withName: bsd)?.transmitRate()
        } else if now.baud > 0 {
            link = Double(now.baud) / 1_000_000
        }

        var down = 0.0, up = 0.0
        if let p = previous, p.bsd == bsd, time > p.time {
            let dt = time - p.time
            if now.bytesIn >= p.bytesIn { down = Double(now.bytesIn - p.bytesIn) / dt }
            if now.bytesOut >= p.bytesOut { up = Double(now.bytesOut - p.bytesOut) / dt }
        }
        return NetReading(bsd: bsd, name: name, short: short, down: down, up: up, linkMbps: link)
    }
}

// MARK: - Internet speed test (macOS built-in networkQuality, Apple's servers)

struct SpeedResult: Codable {
    var down: Double      // Mbps
    var up: Double        // Mbps
    var date: Date
    var network: String   // "Wi-Fi", "Ethernet"… — a new test runs when this changes
}

final class SpeedTest {
    /// A test saturates the connection for ~30 seconds, so automatic tests run at most once an hour.
    static let autoInterval: TimeInterval = 3600
    private static let storageKey = "lastSpeedTest"

    private(set) var isRunning = false
    private(set) var last: SpeedResult? = UserDefaults.standard.data(forKey: storageKey)
        .flatMap { try? JSONDecoder().decode(SpeedResult.self, from: $0) }

    /// True when there is no result yet, it's over an hour old, or the network type changed.
    func isDue(network: String) -> Bool {
        guard let last else { return true }
        return last.network != network || Date().timeIntervalSince(last.date) > Self.autoInterval
    }

    func run(interface bsd: String, network: String, completion: @escaping () -> Void) {
        guard !isRunning, FileManager.default.isExecutableFile(atPath: "/usr/bin/networkQuality") else { return }
        isRunning = true
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality")
            // -c JSON output, -s download and upload one after another (more accurate), -I this interface
            process.arguments = ["-c", "-s"] + (bsd.hasPrefix("en") ? ["-I", bsd] : [])
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            var result: SpeedResult?
            if (try? process.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let down = (json["dl_throughput"] as? NSNumber)?.doubleValue,
                   let up = (json["ul_throughput"] as? NSNumber)?.doubleValue, down > 0 {
                    result = SpeedResult(down: down / 1_000_000, up: up / 1_000_000, date: Date(), network: network)
                }
            }
            DispatchQueue.main.async {
                self.isRunning = false
                if let result {
                    self.last = result
                    UserDefaults.standard.set(try? JSONEncoder().encode(result), forKey: Self.storageKey)
                }
                completion()
            }
        }
    }
}

// MARK: - Claude limit

struct ClaudeUsage {
    var fiveHourLeft: Double?   // how much of the 5-hour window is left, %
    var fiveHourReset: Date?
    var weekLeft: Double?       // how much of the weekly limit is left, %
    var weekReset: Date?
    var asOf: Date?             // nil = live from the server; otherwise when the Claude app last recorded it
}

enum ClaudeError: Error {
    case notLoggedIn
    case expired
    case http(Int)
    case badResponse

    var message: String {
        switch self {
        case .notLoggedIn: return "No usage yet — open the Claude app and send a message"
        case .expired:     return "Sign-in expired — run claude to refresh it"
        case .http(let c): return "Server error \(c)"
        case .badResponse: return "Unexpected server response"
        }
    }
}

final class ClaudeClient {
    private static let home = FileManager.default.homeDirectoryForCurrentUser

    /// The Claude app or Claude Code is on this Mac.
    static var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") != nil
            || FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude").path)
    }

    /// The Claude app records your plan usage in a small file: no sign-in or Keychain needed.
    /// It is written when the app talks to Claude, so it can be a little behind.
    private func appUsage() -> ClaudeUsage? {
        let file = Self.home.appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let samples = json["samples"] as? [[String: Any]],
              let last = samples.last(where: { ($0["u"] as? [String: Any])?.isEmpty == false }),
              let u = last["u"] as? [String: Any], let t = (last["t"] as? NSNumber)?.doubleValue
        else { return nil }
        let date = Date(timeIntervalSince1970: t / 1000)
        let age = Date().timeIntervalSince(date)
        // A window older than its length has certainly reset
        let five = age > 5 * 3600 ? 0 : (u["fh"] as? NSNumber)?.doubleValue
        let week = age > 7 * 86400 ? 0 : (u["sd"] as? NSNumber)?.doubleValue
        guard five != nil || week != nil else { return nil }
        return ClaudeUsage(fiveHourLeft: five.map { 100 - $0 }, fiveHourReset: nil,
                           weekLeft: week.map { 100 - $0 }, weekReset: nil, asOf: date)
    }

    /// Claude Code's OAuth token: from the Keychain, otherwise from ~/.claude/.credentials.json.
    private func readToken() -> String? {
        var data = Data()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus != 0 { data = Data() }
        }

        if data.isEmpty {
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude/.credentials.json")
            data = (try? Data(contentsOf: file)) ?? Data()
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty
        else { return nil }
        return token
    }

    private static func parseDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)
    }

    private static func left(_ window: Any?) -> (Double?, Date?) {
        guard let w = window as? [String: Any] else { return (nil, nil) }
        let used = (w["utilization"] as? NSNumber)?.doubleValue
        return (used.map { max(0, 100 - $0) }, parseDate(w["resets_at"]))
    }

    func fetch(completion: @escaping (Result<ClaudeUsage, ClaudeError>) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            // Live numbers through Claude Code's sign-in when there is one, otherwise the Claude app's file
            let fallback: (ClaudeError) -> Void = { error in
                if let usage = self.appUsage() { completion(.success(usage)) } else { completion(.failure(error)) }
            }
            guard let token = self.readToken() else { return fallback(.notLoggedIn) }

            var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 15

            URLSession.shared.dataTask(with: request) { data, response, _ in
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if code == 401 { return fallback(.expired) }
                guard code == 200, let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { return fallback(code == 0 || code == 200 ? .badResponse : .http(code)) }

                let five = Self.left(json["five_hour"])
                let week = Self.left(json["seven_day"])
                completion(.success(ClaudeUsage(fiveHourLeft: five.0, fiveHourReset: five.1,
                                                weekLeft: week.0, weekReset: week.1)))
            }.resume()
        }
    }
}

// MARK: - Cursor limit

struct CursorUsage {
    var left: Double?      // how much of the plan's limit is left, %
    var reset: Date?       // end of the billing period
    var detail: String     // e.g. "$12.40 of $20" or "312 of 500 requests"
}

enum CursorError: Error {
    case notInstalled
    case notLoggedIn
    case keychainDenied
    case http(Int)
    case badResponse(String)

    var message: String {
        switch self {
        case .notInstalled:          return "Cursor is not installed"
        case .notLoggedIn:           return "Not signed in — open Cursor and sign in"
        case .keychainDenied:        return "Allow TouchStats to read “Cursor Safe Storage” in the Keychain"
        case .http(let c):           return "Cursor server error \(c)"
        case .badResponse(let keys): return "Unexpected response (\(keys))"
        }
    }
}

final class CursorClient {
    static let bundleID = "com.todesktop.230313mzl4w4u92"
    static var appURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }
    static var isInstalled: Bool { appURL != nil }

    private let database = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb").path

    /// The sign-in token stored by the Cursor app.
    private func accessToken() -> String? {
        guard FileManager.default.fileExists(atPath: database) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-readonly", database, "SELECT value FROM ItemTable WHERE key='cursorAuth/accessToken';"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return token.isEmpty ? nil : token
    }

    // Newer Cursor (Grok Build) versions encrypt the stored token with Electron's safeStorage:
    // "cursor-safe-storage:v1:" + base64("v10" + AES-128-CBC ciphertext). The AES key is derived
    // (PBKDF2-SHA1, salt "saltysalt", 1003 rounds) from the "Cursor Safe Storage" Keychain password.
    private static let encryptedPrefix = "cursor-safe-storage:v1:"
    private var safeStorageKey: Data?
    private(set) var keychainDenied = false

    private func keychainPassword() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "Cursor Safe Storage", "-w"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return process.terminationStatus == 0 && !text.isEmpty ? text : nil
    }

    private func decrypt(_ stored: String) -> String? {
        guard stored.hasPrefix(Self.encryptedPrefix) else { return stored }   // older, unencrypted
        guard let blob = Data(base64Encoded: String(stored.dropFirst(Self.encryptedPrefix.count))),
              blob.count > 3, blob.prefix(3) == Data("v10".utf8) else { return nil }
        if safeStorageKey == nil {
            guard let password = keychainPassword() else { keychainDenied = true; return nil }
            keychainDenied = false
            var key = Data(count: kCCKeySizeAES128)
            let salt = Data("saltysalt".utf8)
            let status = key.withUnsafeMutableBytes { k in salt.withUnsafeBytes { sl in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                                     sl.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                     k.bindMemory(to: UInt8.self).baseAddress, kCCKeySizeAES128)
            } }
            guard status == kCCSuccess else { return nil }
            safeStorageKey = key
        }
        guard let key = safeStorageKey else { return nil }
        let cipher = blob.dropFirst(3)
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)   // 16 spaces
        var out = Data(count: cipher.count + kCCBlockSizeAES128)
        var outLength = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { o in cipher.withUnsafeBytes { c in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
            CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    k.baseAddress, key.count, v.baseAddress, c.baseAddress, cipher.count,
                    o.baseAddress, outCapacity, &outLength)
        } } } }
        guard status == kCCSuccess else { safeStorageKey = nil; return nil }
        return String(data: out.prefix(outLength), encoding: .utf8)
    }

    /// The user ID from the token (the sub claim, like "auth0|user_…").
    private static func userID(from token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = json["sub"] as? String
        else { return nil }
        return sub.split(separator: "|").last.map(String.init)
    }

    private static func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }

    private static func date(_ v: Any?) -> Date? {
        if let ms = v as? NSNumber { return Date(timeIntervalSince1970: ms.doubleValue / (ms.doubleValue > 1e11 ? 1000 : 1)) }
        guard let text = v as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)
    }

    private func get(_ url: String, token: String, user: String) -> (Int, [String: Any]?) {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("WorkosCursorSessionToken=\(user)%3A%3A\(token)", forHTTPHeaderField: "Cookie")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
        request.setValue("https://cursor.com/dashboard", forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        var result: (Int, [String: Any]?) = (0, nil)
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            result = (code, data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            done.signal()
        }.resume()
        done.wait()
        return result
    }

    /// New format (plans with a dollar limit).
    private static func parseSummary(_ json: [String: Any]) -> CursorUsage? {
        guard let individual = json["individualUsage"] as? [String: Any],
              let plan = individual["plan"] as? [String: Any] else { return nil }
        let used = number(plan["used"]), limit = number(plan["limit"])
        var usedPct = number(plan["totalPercentUsed"]) ?? number(plan["percentUsed"])
        if usedPct == nil, let used, let limit, limit > 0 { usedPct = used / limit * 100 }
        guard let usedPct else { return nil }
        var detail = ""
        // "Auto 22% · API 4% used" — the plan's two usage pools, like Cursor's own dashboard
        if let auto = number(plan["autoPercentUsed"]), let api = number(plan["apiPercentUsed"]) {
            detail = "Auto \(Int(auto.rounded()))% · API \(Int(api.rounded()))%"
        } else if let used, let limit, limit > 0 {
            detail = String(format: "$%.2f of $%.0f used", used / 100, limit / 100)
        }
        return CursorUsage(left: max(0, 100 - usedPct), reset: date(json["billingCycleEnd"]), detail: detail)
    }

    /// Legacy format (a request limit).
    private static func parseLegacy(_ json: [String: Any]) -> CursorUsage? {
        guard let premium = json["gpt-4"] as? [String: Any],
              let used = number(premium["numRequests"]),
              let max = number(premium["maxRequestUsage"]), max > 0 else { return nil }
        let reset = date(json["startOfMonth"]).flatMap { Calendar.current.date(byAdding: .month, value: 1, to: $0) }
        return CursorUsage(left: Swift.max(0, 100 - used / max * 100), reset: reset,
                           detail: "\(Int(used)) of \(Int(max)) requests")
    }

    func fetch(completion: @escaping (Result<CursorUsage, CursorError>) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            guard Self.isInstalled else { return completion(.failure(.notInstalled)) }
            let token = self.accessToken().flatMap { self.decrypt($0) }
            if token == nil, self.keychainDenied {
                return completion(.failure(.keychainDenied))
            }
            guard let token, let user = Self.userID(from: token) else {
                return completion(.failure(.notLoggedIn))
            }

            let (code, summary) = self.get("https://cursor.com/api/usage-summary", token: token, user: user)
            if ProcessInfo.processInfo.environment["TOUCHSTATS_DEBUG"] != nil, let summary,
               let text = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) {
                FileHandle.standardError.write(text)
            }
            if code == 200, let summary, let usage = Self.parseSummary(summary) { return completion(.success(usage)) }

            let (code2, legacy) = self.get("https://cursor.com/api/usage?user=\(user)", token: token, user: user)
            if code2 == 200, let legacy, let usage = Self.parseLegacy(legacy) { return completion(.success(usage)) }

            if code == 401 || code2 == 401 { return completion(.failure(.notLoggedIn)) }
            if code != 200 && code2 != 200 { return completion(.failure(.http(code))) }
            let keys = ((summary ?? [:]).keys.sorted() + (legacy ?? [:]).keys.sorted()).joined(separator: ", ")
            completion(.failure(.badResponse(keys)))
        }
    }
}

// MARK: - Formatting and colors

func pct(_ v: Double?) -> String { v.map { "\(Int($0.rounded()))%" } ?? "—" }
func deg(_ v: Double?) -> String { v.map { "\(Int($0.rounded()))°" } ?? "—" }

func resetText(_ date: Date?) -> String {
    guard let date else { return "" }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US")
    f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "MMM d, HH:mm"
    return " (resets \(f.string(from: date)))"
}

let idleColor = NSColor(white: 0.78, alpha: 1)   // light gray

/// Load color: ≤15% light gray, up to 50% yellow, up to 85% orange, above that red.
func loadColor(_ load: Double?) -> NSColor {
    guard let load else { return idleColor }
    switch load {
    case ...15: return idleColor
    case ...50: return .systemYellow
    case ...85: return .systemOrange
    default:    return .systemRed
    }
}

/// Temperature color: below 65° light gray, below 80° yellow, below 90° orange, above that red.
func temperatureColor(_ t: Double?) -> NSColor {
    guard let t else { return idleColor }
    switch t {
    case ..<65: return idleColor
    case ..<80: return .systemYellow
    case ..<90: return .systemOrange
    default:    return .systemRed
    }
}

/// Limits are shown as used: 0% = fresh start, 100% = everything used up.
func used(_ left: Double?) -> Double? { left.map { max(0, min(100, 100 - $0)) } }

/// Used limit color: under 50% green, 50–75% yellow, 75–85% orange, above 85% red.
func limitColor(_ used: Double?) -> NSColor {
    guard let used else { return idleColor }
    switch used {
    case ..<50: return .systemGreen
    case ..<75: return .systemYellow
    case ..<85: return .systemOrange
    default:    return .systemRed
    }
}

func appIcon(_ url: URL?, size: CGFloat) -> NSImage? {
    guard let url else { return nil }
    let image = NSWorkspace.shared.icon(forFile: url.path).copy() as! NSImage
    image.size = NSSize(width: size, height: size)
    return image
}

// MARK: - Chip-with-pulse icon (app, Touch Bar, menu bar)

enum ChipIcon {
    enum Style { case app, touchBar, template }

    static let lime = NSColor(red: 0.62, green: 1.0, blue: 0.12, alpha: 1)   // neon lime

    /// Draws the icon in a 104×104 coordinate space (as in the mockup).
    /// sweep is the position of the pulse running left to right (Touch Bar animation only).
    static func image(size: CGFloat, style: Style, sweep: CGFloat? = nil) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            // app: with background and margins per macOS guidelines; otherwise just the chip, large
            let k = style == .app ? 0.8 * size / 96 : size / 68
            let offset = style == .app ? 0.1 * size - 4 * k : -18 * k
            ctx.translateBy(x: offset, y: offset)
            ctx.scaleBy(x: k, y: k)

            let black = NSColor.black
            if style == .app {
                NSColor(red: 0.114, green: 0.114, blue: 0.122, alpha: 1).setFill()   // #1d1d1f
                NSBezierPath(roundedRect: NSRect(x: 4, y: 4, width: 96, height: 96), xRadius: 22, yRadius: 22).fill()
            }

            // pins
            let pins = NSBezierPath()
            for c: CGFloat in [38, 52, 66] {
                pins.move(to: NSPoint(x: c, y: 20)); pins.line(to: NSPoint(x: c, y: 28))
                pins.move(to: NSPoint(x: c, y: 76)); pins.line(to: NSPoint(x: c, y: 84))
                pins.move(to: NSPoint(x: 20, y: c)); pins.line(to: NSPoint(x: 28, y: c))
                pins.move(to: NSPoint(x: 76, y: c)); pins.line(to: NSPoint(x: 84, y: c))
            }
            pins.lineWidth = style == .app ? 3 : 5
            pins.lineCapStyle = .round
            (style == .template ? black : NSColor(white: style == .app ? 0.37 : 0.6, alpha: 1)).setStroke()
            pins.stroke()

            // body
            let body = NSBezierPath(roundedRect: NSRect(x: 28, y: 28, width: 48, height: 48), xRadius: 8, yRadius: 8)
            if style != .template {
                NSColor(red: 0.173, green: 0.173, blue: 0.18, alpha: 1).setFill()   // #2c2c2e
                body.fill()
            }
            body.lineWidth = style == .app ? 2 : 4
            (style == .template ? black : NSColor(white: style == .app ? 0.37 : 0.6, alpha: 1)).setStroke()
            body.stroke()

            // pulse
            let pulse = NSBezierPath()
            let points: [(CGFloat, CGFloat)] = [(32, 56), (42, 56), (47, 44), (54, 66), (60, 50), (64, 56), (72, 56)]
            pulse.move(to: NSPoint(x: points[0].0, y: points[0].1))
            for p in points.dropFirst() { pulse.line(to: NSPoint(x: p.0, y: p.1)) }
            pulse.lineWidth = style == .app ? 3.5 : 5
            pulse.lineJoinStyle = .round
            pulse.lineCapStyle = .round
            if style == .template {
                black.setStroke()
                pulse.stroke()
                return true
            }
            let glow = NSShadow()   // neon glow
            glow.shadowColor = lime.withAlphaComponent(0.85)
            glow.shadowBlurRadius = max(1.5, size * 0.06)
            if let head = sweep {
                lime.withAlphaComponent(0.22).setStroke()   // dim trail
                pulse.stroke()
                ctx.saveGState()
                NSBezierPath(rect: NSRect(x: head - 26, y: 0, width: 26, height: 104)).addClip()
                glow.set()
                lime.setStroke()
                pulse.stroke()
                ctx.restoreGState()
            } else {
                ctx.saveGState()
                glow.set()
                lime.setStroke()
                pulse.stroke()
                ctx.restoreGState()
            }
            return true
        }
        image.isTemplate = style == .template
        return image
    }

    /// Frames of the running pulse for the Touch Bar button (drawn once and cached).
    static let sweepFrameCount = 20
    private static var sweepCache: [Int: NSImage] = [:]
    static func sweepFrame(_ index: Int, size: CGFloat) -> NSImage {
        let i = index % sweepFrameCount
        if let cached = sweepCache[i] { return cached }
        let head = 30 + (98 - 30) * CGFloat(i) / CGFloat(sweepFrameCount - 1)
        let image = self.image(size: size, style: .touchBar, sweep: head)
        sweepCache[i] = image
        return image
    }

    /// Writes the PNG set for iconutil (AppIcon.iconset).
    static func writeIconset(to dir: String) throws {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let px = base * scale
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                image(size: CGFloat(px), style: .app).draw(in: NSRect(x: 0, y: 0, width: px, height: px))
                NSGraphicsContext.restoreGraphicsState()
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir + "/" + name))
            }
        }
    }
}

// MARK: - Pixel critter (animation)

enum Mascot {
    // O — body, E — eyes, . — empty
    private static let idle = [
        "............",
        "..OOOOOOOO..",
        "..OEOOOOEO..",
        "OOOEOOOOEOOO",
        "..OOOOOOOO..",
        "..OOOOOOOO..",
        "..O.O..O.O..",
        "..O.O..O.O..",
    ]
    private static let jump = [
        "..OOOOOOOO..",
        "O.OEOOOOEO.O",
        "OOOEOOOOEOOO",
        "..OOOOOOOO..",
        "..OOOOOOOO..",
        "..O.O..O.O..",
        "..O.O..O.O..",
        "............",
    ]
    private static let blink = [
        "............",
        "..OOOOOOOO..",
        "..OOOOOOOO..",
        "OOOEOOOOEOOO",
        "..OOOOOOOO..",
        "..OOOOOOOO..",
        "..O.O..O.O..",
        "..O.O..O.O..",
    ]
    private static let stepLeft = [
        "............",
        "..OOOOOOOO..",
        "..OEOOOOEO..",
        "OOOEOOOOEOOO",
        "..OOOOOOOO..",
        "..OOOOOOOO..",
        "..O.O..O.O..",
        ".O...O..O.O.",
    ]
    private static let stepRight = [
        "............",
        "..OOOOOOOO..",
        "..OEOOOOEO..",
        "OOOEOOOOEOOO",
        "..OOOOOOOO..",
        "..OOOOOOOO..",
        "..O.O..O.O..",
        "..O.O..O...O",
    ]

    /// Frame order: shuffles, hops, blinks.
    private static let sequence = [idle, stepLeft, idle, stepRight, idle, stepLeft, idle, stepRight,
                                   idle, jump, idle, jump, idle, idle, blink, idle]
    static var frameCount: Int { sequence.count }

    private static var cache: [String: NSImage] = [:]

    static func frame(_ index: Int, height: CGFloat) -> NSImage {
        let key = "\(index % sequence.count)-\(height)"
        if let cached = cache[key] { return cached }
        let rows = sequence[index % sequence.count]
        let px = height / CGFloat(rows.count)
        let width = CGFloat(rows[0].count) * px
        let body = NSColor(red: 0.85, green: 0.47, blue: 0.34, alpha: 1)   // #D97757
        let eye = NSColor(white: 0.08, alpha: 1)
        let image = NSImage(size: NSSize(width: width, height: height), flipped: true) { _ in
            NSGraphicsContext.current?.shouldAntialias = false
            for (y, row) in rows.enumerated() {
                for (x, ch) in row.enumerated() where ch != "." {
                    (ch == "E" ? eye : body).setFill()
                    NSRect(x: CGFloat(x) * px, y: CGFloat(y) * px, width: px + 0.5, height: px + 0.5).fill()
                }
            }
            return true
        }
        cache[key] = image
        return image
    }
}

// MARK: - Snapshot of all readings

struct Snapshot {
    var cpu: Double?
    var memory: Double?
    var gpuIntel: Double?
    var gpuAMD: Double?
    var cpuTemp: Double?
    var gpuTemp: Double?
    var fan: FanReading?
    var net: NetReading?
    var speed: SpeedResult?
    var speedTesting = false
    var battery: (percent: Int, charging: Bool)?
    var usage: ClaudeUsage?
    var claudeError: ClaudeError?
    var cursor: CursorUsage?
    var cursorError: CursorError?

    var claudeFiveLeft: Double? { claudeError == nil ? usage?.fiveHourLeft : nil }
    var claudeWeekLeft: Double? { claudeError == nil ? usage?.weekLeft : nil }
    var cursorLeft: Double? { cursorError == nil ? cursor?.left : nil }

    var batteryText: String { battery.map { "\($0.charging ? "⚡︎" : "🔋")\($0.percent)%" } ?? "" }
    var batteryColor: NSColor {
        guard let b = battery, !b.charging else { return idleColor }
        return b.percent <= 15 ? .systemRed : (b.percent <= 30 ? .systemOrange : idleColor)
    }
}

// MARK: - Framed tile with a load bar

final class MeterView: NSView {
    let label = NSTextField(labelWithString: "—")
    var level: Double = 0 { didSet { needsDisplay = true } }          // 0…100
    var barColor: NSColor = idleColor { didSet { needsDisplay = true } }

    private let showsBar: Bool

    init(font: NSFont, showsBar: Bool = true) {
        self.showsBar = showsBar
        super.init(frame: .zero)
        label.font = font
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            showsBar ? label.topAnchor.constraint(equalTo: topAnchor, constant: 3)
                     : label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        border.lineWidth = 1
        NSColor(white: 0.28, alpha: 1).setStroke()
        border.stroke()
        guard showsBar else { return }

        let track = NSRect(x: 8, y: 4, width: bounds.width - 16, height: 3)
        NSColor(white: 0.22, alpha: 1).setFill()
        NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
        var fill = track
        fill.size.width = max(3, track.width * CGFloat(min(100, max(0, level))) / 100)
        barColor.setFill()
        NSBezierPath(roundedRect: fill, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

// MARK: - Touch Bar
//
// macOS has a single slot for an extra button in the Control Strip (right side of the Touch Bar),
// shared with the music button. Our button takes that slot. Tapping it opens our strip over the
// whole Touch Bar (✕ closes it); the strip scrolls left and right.
// These are private macOS APIs — the same approach as MTMR and Pock.

final class TouchBarController: NSObject, NSTouchBarDelegate {
    static let trayID = NSTouchBarItem.Identifier("app.touchstats.tray")
    private static let contentID = NSTouchBarItem.Identifier("app.touchstats.content")
    private static let closeID = NSTouchBarItem.Identifier("app.touchstats.close")

    private let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
    private let trayButton = NSButton(title: "—", target: nil, action: nil)
    private let mascotView = NSImageView()
    private lazy var cpu = MeterView(font: font)
    private lazy var ram = MeterView(font: font)
    private lazy var intel = MeterView(font: font)
    private lazy var amd = MeterView(font: font)
    private lazy var fan = MeterView(font: font)
    private lazy var net: MeterView = {
        let meter = MeterView(font: font, showsBar: false)
        meter.label.wantsLayer = true
        meter.label.layer?.masksToBounds = true
        // Fixed width (fits "Wi-Fi ↓ 8888 Mbps") so neighbours don't jump when the text changes
        let widest = NSAttributedString(string: "Wi-Fi ↓ 8888 Mbps", attributes: [.font: font]).size().width
        meter.label.alignment = .center
        meter.label.widthAnchor.constraint(equalToConstant: ceil(widest) + 2).isActive = true
        return meter
    }()
    private var netShowsUpload = false   // the network tile alternates download / upload
    private var lastSnapshot: Snapshot?
    private let batteryLabel = NSTextField(labelWithString: "")
    private let claudeLabel = NSTextField(labelWithString: "—")
    /// Claude and Cursor appear only when there is usage to show (the app is installed and connected).
    private var claudeGroup: NSView?
    private var cursorGroup: NSView?
    private let cursorLabel = NSTextField(labelWithString: "—")
    private var frame = 0
    private var tick = 0

    private lazy var bar: NSTouchBar = {
        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [Self.closeID, Self.contentID]
        return bar
    }()

    override init() {
        super.init()
        for label in [batteryLabel, claudeLabel, cursorLabel] { label.font = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium) }
        mascotView.imageScaling = .scaleNone
        mascotView.image = Mascot.frame(0, height: 20)
    }

    private static let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW)

    /// Puts our button in the Control Strip.
    func showInControlStrip() {
        guard let dfr = Self.dfr, let sym = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") else { return }
        typealias SetPresence = @convention(c) (CFString, Bool) -> Void
        unsafeBitCast(sym, to: SetPresence.self)(Self.trayID.rawValue as CFString, true)
    }

    /// Returns false if this macOS lacks the needed system API.
    func install() -> Bool {
        trayButton.target = self
        trayButton.action = #selector(present)
        trayButton.font = font
        trayButton.image = ChipIcon.image(size: 20, style: .touchBar)
        trayButton.imagePosition = .imageOnly   // just the logo, no text next to it
        trayButton.title = ""

        let tray = NSCustomTouchBarItem(identifier: Self.trayID)
        tray.view = trayButton

        let itemClass: AnyObject = NSTouchBarItem.self
        let addTray = NSSelectorFromString("addSystemTrayItem:")
        guard itemClass.responds(to: addTray) else { return false }
        _ = itemClass.perform(addTray, with: tray)
        showInControlStrip()
        return true
    }

    /// Called 10 times a second. Only draws what's on screen right now.
    func animate() {
        guard !UserDefaults.standard.bool(forKey: "animationsOff") else { return }
        tick += 1
        if trayButton.window != nil {
            trayButton.image = ChipIcon.sweepFrame(tick, size: 20)
        }
        if tick % 2 == 0, mascotView.window != nil {
            frame = (frame + 1) % Mascot.frameCount
            mascotView.image = Mascot.frame(frame, height: 20)
        }
    }

    @objc func present() {
        let cls: AnyClass = NSTouchBar.self
        let id = Self.trayID.rawValue as NSString
        let new = NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
        let old = NSSelectorFromString("presentSystemModalFunctionBar:systemTrayItemIdentifier:")
        if let m = class_getClassMethod(cls, new) {
            typealias F = @convention(c) (AnyClass, Selector, NSTouchBar, Int64, NSString) -> Void
            unsafeBitCast(method_getImplementation(m), to: F.self)(cls, new, bar, 1, id)
        } else if let m = class_getClassMethod(cls, old) {
            typealias F = @convention(c) (AnyClass, Selector, NSTouchBar, NSString) -> Void
            unsafeBitCast(method_getImplementation(m), to: F.self)(cls, old, bar, id)
        }
    }

    /// Closes the strip and brings back the normal Touch Bar.
    @objc func dismiss() {
        let cls: AnyClass = NSTouchBar.self
        // "minimize" hands the Touch Bar back to the system; "dismiss" can leave it blank
        for name in ["minimizeSystemModalTouchBar:", "minimizeSystemModalFunctionBar:", "dismissSystemModalTouchBar:"] {
            let sel = NSSelectorFromString(name)
            if let m = class_getClassMethod(cls, sel) {
                typealias F = @convention(c) (AnyClass, Selector, NSTouchBar) -> Void
                unsafeBitCast(method_getImplementation(m), to: F.self)(cls, sel, bar)
                break
            }
        }
        showInControlStrip()
    }

    private func group(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.spacing = spacing
        return stack
    }

    /// All content is one scrollable strip.
    private func makeContent() -> NSView {
        let tap = NSClickGestureRecognizer(target: self, action: #selector(networkTapped))
        tap.allowedTouchTypes = .direct
        net.addGestureRecognizer(tap)
        var views: [NSView] = [cpu, ram, intel, amd, fan, net, batteryLabel]
        let claude = group([mascotView, claudeLabel])
        claudeGroup = claude
        views.append(claude)
        var cursorViews: [NSView] = []
        if let icon = appIcon(CursorClient.appURL, size: 20) { cursorViews.append(NSImageView(image: icon)) }
        cursorViews.append(cursorLabel)
        cursorGroup = group(cursorViews)
        views.append(cursorGroup!)
        claude.isHidden = true
        cursorGroup?.isHidden = true

        let row = NSStackView(views: views)
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 8)
        row.setCustomSpacing(16, after: batteryLabel)
        row.setCustomSpacing(16, after: claude)
        row.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.horizontalScrollElasticity = .allowed
        scroll.verticalScrollElasticity = .none
        scroll.drawsBackground = false
        scroll.documentView = row
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentView.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
        ])
        return scroll
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        let item = NSCustomTouchBarItem(identifier: id)
        switch id {
        case Self.closeID:
            item.view = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")!,
                                 target: self, action: #selector(dismiss))
        case Self.contentID:
            item.view = makeContent()
        default:
            return nil
        }
        return item
    }

    private func colored(_ text: String, _ color: NSColor, size: CGFloat = 13) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .foregroundColor: color,
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium),
        ])
    }

    /// "CPU 4% 65°": label in white, percent and degrees in their own colors.
    private func setMeter(_ meter: MeterView, title: String, load: Double?, temp: Double? = nil, value: String? = nil) {
        let text = NSMutableAttributedString(attributedString: colored(title + " ", NSColor(white: 0.9, alpha: 1)))
        text.append(colored(value ?? pct(load), loadColor(load)))
        if let temp { text.append(colored(" " + deg(temp), temperatureColor(temp))) }
        meter.label.attributedStringValue = text
        meter.level = load ?? 0
        meter.barColor = loadColor(load)
    }

    /// Internet speed from the last speed test: "Wi-Fi ↓ 800 Mbps", then "Wi-Fi ↑ 395 Mbps".
    /// "LAN" on a cable through an adapter. Tap the tile to test again.
    private func renderNetwork(_ s: Snapshot) {
        guard let n = s.net else {
            setMeter(net, title: "Offline", load: nil, value: "")
            return
        }
        if s.speedTesting {
            setMeter(net, title: n.short, load: nil, value: "testing…")
        } else if let r = s.speed {
            let value = netShowsUpload ? r.up : r.down
            setMeter(net, title: n.short + (netShowsUpload ? " ↑" : " ↓"), load: nil, value: "\(Int(value.rounded())) Mbps")
        } else {
            setMeter(net, title: n.short, load: nil, value: "tap to test")
        }
    }

    /// Called when the network tile is tapped.
    var onNetworkTap: (() -> Void)?
    @objc private func networkTapped() { onNetworkTap?() }

    /// Switches the network tile between download and upload, sliding the text.
    func flipNetworkDirection(animated: Bool) {
        netShowsUpload.toggle()
        if animated {
            let slide = CATransition()
            slide.type = .push
            slide.subtype = netShowsUpload ? .fromTop : .fromBottom
            slide.duration = 0.35
            slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            net.label.layer?.add(slide, forKey: "flip")
        }
        if let s = lastSnapshot { renderNetwork(s) }
    }

    func update(_ s: Snapshot) {
        let five = s.claudeFiveLeft
        setMeter(cpu, title: "CPU", load: s.cpu, temp: s.cpuTemp)
        setMeter(ram, title: "RAM", load: s.memory)
        intel.isHidden = s.gpuIntel == nil
        setMeter(intel, title: "Intel", load: s.gpuIntel)
        amd.isHidden = s.gpuAMD == nil
        setMeter(amd, title: s.gpuIntel == nil ? "GPU" : "AMD", load: s.gpuAMD, temp: s.gpuTemp)
        fan.isHidden = s.fan == nil
        setMeter(fan, title: "Fan", load: s.fan?.load, value: s.fan.map { "\(Int($0.rpm.rounded()))" })

        lastSnapshot = s
        renderNetwork(s)

        batteryLabel.stringValue = s.batteryText
        batteryLabel.textColor = s.batteryColor

        // Claude: "37% used · week 19%", each number in its own color
        let claude = NSMutableAttributedString()
        claudeGroup?.isHidden = s.claudeError != nil || s.usage == nil
        cursorGroup?.isHidden = s.cursorError != nil || s.cursor == nil
        if s.claudeError != nil {
            claude.append(colored("—", idleColor, size: 14))
        } else {
            let week = s.claudeWeekLeft
            claude.append(colored(pct(used(five)), limitColor(used(five)), size: 14))
            claude.append(colored(" used · week ", idleColor, size: 14))
            claude.append(colored(pct(used(week)), limitColor(used(week)), size: 14))
        }
        claudeLabel.attributedStringValue = claude

        cursorLabel.attributedStringValue = s.cursorError == nil
            ? { let t = NSMutableAttributedString(attributedString: colored(pct(used(s.cursorLeft)), limitColor(used(s.cursorLeft)), size: 14))
                t.append(colored(" used", idleColor, size: 14)); return t }()
            : colored("sign in", idleColor, size: 14)
    }
}

// MARK: - Launch at login (Login Items in System Settings)

enum LoginItem {
    private static let agent = SMAppService.agent(plistName: "app.touchstats.agent.plist")

    static var isEnabled: Bool { agent.status == .enabled || SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do {
            if on {
                do { try agent.register() } catch { try SMAppService.mainApp.register() }
            } else {
                try? agent.unregister()
                try? SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("TouchStats: could not enable launch at login: \(error)")
        }
        if agent.status == .requiresApproval || SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let stats = SystemStats()
    private let network = NetworkStats()
    private let speedTest = SpeedTest()
    private let launchedAt = Date()
    private let claude = ClaudeClient()
    private let cursor = CursorClient()
    private let touchBar = TouchBarController()
    private var snapshot = Snapshot()

    private let cpuItem = NSMenuItem(), memItem = NSMenuItem(), gpuItem = NSMenuItem(),
                tempItem = NSMenuItem(), fanItem = NSMenuItem(), netItem = NSMenuItem(), speedItem = NSMenuItem(), batteryItem = NSMenuItem(),
                claudeFiveItem = NSMenuItem(), claudeWeekItem = NSMenuItem(), cursorItem = NSMenuItem()
    private let animationItem = NSMenuItem(title: "Touch Bar Animation", action: #selector(toggleAnimation), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A fixed name so macOS and Hidden Bar remember the icon's position after a ⌘-drag
        statusItem.autosaveName = "TouchStats"
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        statusItem.button?.image = ChipIcon.image(size: 16, style: .template)
        statusItem.button?.imagePosition = .imageLeading

        let menu = NSMenu()
        for item in [cpuItem, memItem, gpuItem, tempItem, fanItem, netItem, speedItem, batteryItem] { item.isEnabled = false; menu.addItem(item) }
        menu.addItem(.separator())
        for item in [claudeFiveItem, claudeWeekItem] { item.isEnabled = false; menu.addItem(item) }
        if CursorClient.isInstalled { cursorItem.isEnabled = false; menu.addItem(cursorItem) }
        menu.addItem(.separator())
        let refresh = NSMenuItem(title: "Refresh Limits", action: #selector(refreshLimits), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        let speed = NSMenuItem(title: "Run Speed Test", action: #selector(runSpeedTest), keyEquivalent: "t")
        speed.target = self
        menu.addItem(speed)
        animationItem.target = self
        animationItem.state = UserDefaults.standard.bool(forKey: "animationsOff") ? .off : .on
        menu.addItem(animationItem)
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem(title: "Quit TouchStats", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu

        // Turn on launch at login on first run
        if !UserDefaults.standard.bool(forKey: "loginItemConfigured") {
            UserDefaults.standard.set(true, forKey: "loginItemConfigured")
            LoginItem.set(true)
        }
        loginItem.state = LoginItem.isEnabled ? .on : .off

        // Lets other processes open or close the TouchStats strip on the Touch Bar
        DistributedNotificationCenter.default().addObserver(forName: .init("app.touchstats.showPanel"), object: nil, queue: .main) {
            [weak self] _ in self?.touchBar.present()
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("app.touchstats.hidePanel"), object: nil, queue: .main) {
            [weak self] _ in self?.touchBar.dismiss()
        }

        touchBar.onNetworkTap = { [weak self] in self?.runSpeedTest() }

        if !touchBar.install() {
            FileHandle.standardError.write("TouchStats: this macOS has no Touch Bar system API\n".data(using: .utf8)!)
        }

        _ = stats.cpu()   // first sample, so the next one has a delta
        refreshSystem()
        refreshLimits()
        startTimers()

        // Display asleep (lid closed, sleep): the Touch Bar isn't visible, so do nothing
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stopTimers()
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refreshSystem()
            self?.refreshLimits()
            self?.startTimers()
        }
    }

    private var timers: [Timer] = []

    private func addTimer(_ interval: TimeInterval, tolerance: TimeInterval, _ block: @escaping () -> Void) {
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in block() }
        timer.tolerance = tolerance   // lets macOS coalesce wakeups, saving battery
        timers.append(timer)
    }

    private func startTimers() {
        stopTimers()
        addTimer(2, tolerance: 0.5) { [weak self] in self?.refreshSystem() }
        addTimer(300, tolerance: 30) { [weak self] in self?.refreshLimits() }
        // Without Claude Code's sign-in, Claude usage comes from the Claude app's local file: check it often
        addTimer(30, tolerance: 5) { [weak self] in
            guard let self, self.snapshot.usage?.asOf != nil || self.snapshot.claudeError != nil else { return }
            self.refreshClaude()
        }
        if !UserDefaults.standard.bool(forKey: "animationsOff") {
            addTimer(0.1, tolerance: 0.02) { [weak self] in self?.touchBar.animate() }
        }
        // Chrome and other players take the Control Strip slot; put our button back
        addTimer(15, tolerance: 3) { [weak self] in self?.touchBar.showInControlStrip() }
        // Network tile: download for 10 seconds, then upload for 10 seconds
        addTimer(10, tolerance: 0.5) { [weak self] in
            self?.touchBar.flipNetworkDirection(animated: !UserDefaults.standard.bool(forKey: "animationsOff"))
        }
    }

    private func stopTimers() {
        timers.forEach { $0.invalidate() }
        timers.removeAll()
    }

    /// For slower Macs: with no animation the app barely uses the CPU.
    @objc private func toggleAnimation() {
        let off = !UserDefaults.standard.bool(forKey: "animationsOff")
        UserDefaults.standard.set(off, forKey: "animationsOff")
        animationItem.state = off ? .off : .on
        startTimers()
    }

    @objc private func toggleLogin() {
        LoginItem.set(!LoginItem.isEnabled)
        loginItem.state = LoginItem.isEnabled ? .on : .off
    }

    private func refreshSystem() {
        snapshot.cpu = stats.cpu() ?? snapshot.cpu
        snapshot.memory = stats.memory()
        (snapshot.gpuIntel, snapshot.gpuAMD) = stats.gpus()
        snapshot.cpuTemp = stats.cpuTemperature()
        snapshot.gpuTemp = stats.gpuTemperature()
        snapshot.fan = stats.fans()
        snapshot.net = network.read()
        snapshot.battery = stats.battery()
        // Automatic speed test: 20 s after launch, when the network type changes, and hourly
        if let n = snapshot.net, Date().timeIntervalSince(launchedAt) > 20, speedTest.isDue(network: n.name) {
            runSpeedTest()
        }
        render()
    }

    @objc private func runSpeedTest() {
        guard let n = snapshot.net else { return }
        speedTest.run(interface: n.bsd, network: n.name) { [weak self] in self?.render() }
        render()
    }

    @objc private func refreshLimits() {
        touchBar.showInControlStrip()   // macOS sometimes drops the button; put it back
        refreshClaude()
        refreshCursor()
    }

    private func refreshClaude() {
        guard ClaudeClient.isInstalled else { return }
        claude.fetch { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let u): self?.snapshot.usage = u; self?.snapshot.claudeError = nil
                case .failure(let e): self?.snapshot.claudeError = e
                }
                self?.render()
            }
        }
    }

    private func refreshCursor() {
        guard CursorClient.isInstalled else { return }
        cursor.fetch { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success(let u): self?.snapshot.cursor = u; self?.snapshot.cursorError = nil
                case .failure(let e): self?.snapshot.cursorError = e
                }
                self?.render()
            }
        }
    }

    private func render() {
        snapshot.speed = speedTest.last
        snapshot.speedTesting = speedTest.isRunning
        let s = snapshot
        statusItem.button?.title = s.claudeError == nil && s.usage != nil ? " " + pct(used(s.claudeFiveLeft)) : ""

        cpuItem.title = "CPU: \(pct(s.cpu)), \(deg(s.cpuTemp))"
        memItem.title = "Memory: \(pct(s.memory)) used"
        gpuItem.title = s.gpuIntel == nil ? "GPU: \(pct(s.gpuAMD))"
                                          : "GPUs: Intel \(pct(s.gpuIntel)) · AMD \(pct(s.gpuAMD))"
        tempItem.title = "Temperature: CPU \(deg(s.cpuTemp)) · \(s.gpuIntel == nil ? "GPU" : "AMD") \(deg(s.gpuTemp))"
        fanItem.title = s.fan.map { "Fans: " + $0.perFan.map { "\(Int($0.rounded())) rpm" }.joined(separator: " · ") }
            ?? "Fans: no data"
        if let n = s.net {
            let link = n.linkMbps.map { "link \(Int($0.rounded())) Mbps" } ?? "connected"
            netItem.title = "Network: \(n.name), \(link) · traffic now ↓ \(mbps(n.down)) ↑ \(mbps(n.up))"
        } else {
            netItem.title = "Network: offline"
        }
        if speedTest.isRunning {
            speedItem.title = "Internet speed: testing… (about 30 seconds)"
        } else if let r = speedTest.last {
            let f = DateFormatter()
            f.dateFormat = Calendar.current.isDateInToday(r.date) ? "HH:mm" : "MMM d, HH:mm"
            speedItem.title = "Internet speed: ↓ \(Int(r.down.rounded())) Mbps ↑ \(Int(r.up.rounded())) Mbps (\(r.network), tested \(f.string(from: r.date)))"
        } else {
            speedItem.title = "Internet speed: not tested yet"
        }
        batteryItem.title = s.battery.map { "Battery: \($0.percent)%\($0.charging ? ", charging" : "")" } ?? "Battery: none"

        claudeFiveItem.isHidden = !ClaudeClient.isInstalled
        if let e = s.claudeError {
            claudeFiveItem.title = "Claude: \(e.message)"
            claudeWeekItem.isHidden = true
        } else if let u = s.usage {
            var asOf = ""
            if let d = u.asOf {
                let f = DateFormatter()
                f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "MMM d, HH:mm"
                asOf = " (as of \(f.string(from: d)))"
            }
            claudeFiveItem.title = "Claude, 5-hour: \(pct(used(u.fiveHourLeft))) used\(resetText(u.fiveHourReset))\(asOf)"
            claudeWeekItem.title = "Claude, weekly: \(pct(used(u.weekLeft))) used\(resetText(u.weekReset))\(asOf)"
            claudeWeekItem.isHidden = false
        } else {
            claudeFiveItem.title = "Claude: loading…"
            claudeWeekItem.isHidden = true
        }

        if let e = s.cursorError {
            cursorItem.title = "Cursor: \(e.message)"
        } else if let c = s.cursor {
            let detail = c.detail.isEmpty ? "" : " (\(c.detail))"
            cursorItem.title = "Cursor: \(pct(used(c.left))) used\(detail)\(resetText(c.reset))"
        } else {
            cursorItem.title = "Cursor: loading…"
        }

        touchBar.update(s)
    }
}

// MARK: - Launch

if let i = CommandLine.arguments.firstIndex(of: "--make-iconset"), i + 1 < CommandLine.arguments.count {
    try ChipIcon.writeIconset(to: CommandLine.arguments[i + 1])
    exit(0)
}

if CommandLine.arguments.contains("--once") {
    let stats = SystemStats()
    let network = NetworkStats()
    _ = stats.cpu()
    _ = network.read()
    Thread.sleep(forTimeInterval: 1)
    let gpu = stats.gpus()
    print("CPU: \(pct(stats.cpu())), \(deg(stats.cpuTemperature()))")
    print("RAM: \(pct(stats.memory()))")
    print("GPU: Intel \(pct(gpu.intel)) · AMD \(pct(gpu.amd)), \(deg(stats.gpuTemperature()))")
    if let f = stats.fans() {
        print("Fans: " + f.perFan.map { "\(Int($0.rounded())) rpm" }.joined(separator: " · ") + " (load \(pct(f.load)))")
    } else {
        print("Fans: no data")
    }
    if let n = network.read() {
        print("Network: \(n.name)" + (n.linkMbps.map { ", link \(Int($0.rounded())) Mbps" } ?? "") + " · traffic now ↓ \(mbps(n.down)) ↑ \(mbps(n.up))")
    } else {
        print("Network: offline")
    }
    if let r = SpeedTest().last {
        print("Internet speed (last test): ↓ \(Int(r.down.rounded())) Mbps ↑ \(Int(r.up.rounded())) Mbps, \(r.network)")
    } else {
        print("Internet speed: not tested yet")
    }
    print("Battery: \(stats.battery().map { "\($0.percent)%\($0.charging ? " (charging)" : "")" } ?? "none")")

    let done = DispatchSemaphore(value: 0)
    ClaudeClient().fetch { result in
        switch result {
        case .success(let u):
            print("Claude, 5-hour: \(pct(used(u.fiveHourLeft))) used\(resetText(u.fiveHourReset))")
            print("Claude, weekly: \(pct(used(u.weekLeft))) used\(resetText(u.weekReset))")
            if let d = u.asOf { print("  (from the Claude app, recorded \(d))") }
        case .failure(let e):
            print("Claude: \(e.message)")
        }
        done.signal()
    }
    done.wait()
    CursorClient().fetch { result in
        switch result {
        case .success(let c): print("Cursor: \(pct(used(c.left))) used (\(c.detail))\(resetText(c.reset))")
        case .failure(let e): print("Cursor: \(e.message)")
        }
        done.signal()
    }
    done.wait()
    exit(0)
}

// Don't run a second copy
if let bundleID = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
       .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
