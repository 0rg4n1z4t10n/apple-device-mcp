import Foundation
import MCPKit

/// Prepares a phone and reports which routes it offers, including the experimental ones, so a
/// first run on real hardware shows what works:
/// - Device Hub input and picture (dtuhidd, dtremotedisplayd) from Xcode 27's disk image;
/// - testmanagerd's remote automation service, a possible way to send input to iOS 17 to 26
///   with nothing installed on the phone (only its presence is checked for now);
/// - AssistiveTouch, which a USB or Bluetooth pointer can drive on any iOS;
/// - pairing, Developer Mode and mounting the disk image without opening Xcode.
public struct PhoneSetup {
    let devicectl: Devicectl
    let lockdown: Lockdown?

    public init(devicectl: Devicectl, lockdown: Lockdown? = Lockdown.shared) {
        self.devicectl = devicectl
        self.lockdown = lockdown
    }

    public struct Options {
        public var pair = false
        public var mountDiskImage = false
        public var revealDeveloperMode = false
        public var assistiveTouch: Bool?
        public init() {}
    }

    public static let knownServices: [(needles: [String], meaning: String)] = [
        (["remote.hid", "com.apple.coredevice.hid", "dtuhidd", "universalhidservice"], "Device Hub input (touch, buttons, keyboard)"),
        (["startmediastream", "mediastream", "displayservice", "remotedisplay"], "Device Hub live picture"),
        (["capturescreenshot", "screencapture", "screenshot"], "Screenshots through devicectl"),
        (["testmanagerd.remote.automation"], "Remote automation (experimental input for iOS 17 to 26)"),
        (["testmanagerd"], "XCTest (WebDriverAgent's route)"),
        (["pasteboard"], "Clipboard"),
    ]

    // Xcode 27 lists the Device Hub services among the features, not in ddiServices.
    public static func services(in json: JSONValue, features: [String] = []) -> [String: Bool] {
        let text = (json.jsonString() + " " + features.joined(separator: " ")).lowercased()
        var out: [String: Bool] = [:]
        for s in knownServices { out[s.meaning] = s.needles.contains { text.contains($0.lowercased()) } }
        return out
    }

    public func run(device query: String?, options: Options) async -> JSONValue {
        var report: [String: JSONValue] = [:]
        var log: [JSONValue] = []
        func note(_ s: String) { log.append(.string(s)) }

        var device: DeviceInfo
        do {
            device = try devicectl.resolve(query)
        } catch {
            return ["error": .string(String(describing: error))]
        }
        report["device"] = device.json

        if options.pair {
            do {
                try devicectl.pair(device: device)
                note("Paired through devicectl (the phone asked to Trust this Mac).")
                if let d = try? devicectl.resolve(device.identifier) { device = d }
            } catch {
                note("Pairing failed: \(error)")
            }
        }

        // Developer Mode and AssistiveTouch through lockdown (works without Developer Mode).
        if let lockdown {
            do {
                let dm = try lockdown.developerMode(udid: device.udid)
                report["developerMode"] = dm.map { JSONValue.bool($0) } ?? .string("unknown")
            } catch {
                if let on = devicectl.developerMode(device: device) {
                    report["developerMode"] = .bool(on)
                } else {
                    report["developerMode"] = .string("couldn't read: \(error)")
                }
            }
            if options.revealDeveloperMode {
                do {
                    let result = try lockdown.revealDeveloperMode(udid: device.udid)
                    note("Developer Mode switch: \(result). Turn it on in Settings > Privacy & Security > Developer Mode; the phone restarts.")
                } catch {
                    note("Couldn't show the Developer Mode switch: \(error)")
                }
            }
            if let on = options.assistiveTouch {
                do {
                    try lockdown.setAssistiveTouch(on, udid: device.udid)
                    note("AssistiveTouch turned \(on ? "on" : "off").")
                } catch {
                    note("Couldn't change AssistiveTouch: \(error)")
                }
            }
            do {
                let at = try lockdown.assistiveTouch(udid: device.udid)
                report["assistiveTouch"] = at.map { JSONValue.bool($0) } ?? .string("unknown")
            } catch {
                report["assistiveTouch"] = .string("couldn't read: \(error). AssistiveTouch is read through a USB (or synced Wi-Fi) lockdown connection; over Device Hub's Wi-Fi link alone it can't be read.")
            }
        } else {
            report["lockdown"] = "macOS's MobileDevice framework isn't available"
        }

        // Developer disk image services.
        do {
            let json = try devicectl.ddiServices(device: device, mount: options.mountDiskImage)
            if options.mountDiskImage { note("Asked devicectl to mount or update Xcode's developer disk image.") }
            report["services"] = .object(Self.services(in: json, features: device.capabilities).mapValues { JSONValue.bool($0) })
        } catch {
            if device.capabilities.isEmpty {
                report["services"] = .string("couldn't list: \(error)\(options.mountDiskImage ? "" : " (try mount_disk_image: true)")")
            } else {
                report["services"] = .object(Self.services(in: .null, features: device.capabilities).mapValues { JSONValue.bool($0) })
                note("devicectl's ddiServices failed (\(String(describing: error).prefix(200))); services are read from the device's features.")
            }
        }

        if let major = CoreDeviceDriver.majorVersion(device.osVersion) {
            report["expectedInputRoute"] = .string(major >= 27 ? "Device Hub (CoreDevice)" :
                major == 26 ? "Device Hub if the phone accepts it, else WebDriverAgent" : "WebDriverAgent")
        }
        report["log"] = .array(log)
        return .object(report)
    }
}
