import Foundation
import MCPKit

/// One-shot check of the routes this server can use with a phone, including the open question
/// whether QuickTime-style USB capture and the iOS 27 developer connection can run at the same
/// time over one cable. It sends no touches or buttons; opening the picture stream makes the
/// phone show that the Mac is controlling it for a few seconds.
public struct SelfCheck {
    public struct Step {
        public var name: String
        public var ok: Bool?
        public var detail: String
        public var json: JSONValue {
            ["step": .string(name), "result": .string(ok == nil ? "skipped" : (ok! ? "ok" : "failed")), "detail": .string(detail)]
        }
    }

    let devicectl: Devicectl
    let deviceQuery: String?
    let coreDevice: CoreDeviceDriver?
    let capture: USBScreenCapture

    public init(devicectl: Devicectl, device: String?, coreDevice: CoreDeviceDriver?, capture: USBScreenCapture = .shared) {
        self.devicectl = devicectl
        self.deviceQuery = device
        self.coreDevice = coreDevice
        self.capture = capture
    }

    /// The verdict on sharing one cable, from the frame counts seen.
    public static func sharingVerdict(usbAlone: Bool, streamOpened: Bool, usbFramesDuring: Int, usbStillRunning: Bool, streamPackets: Int) -> String {
        guard usbAlone else { return "Couldn't tell: USB capture didn't work on its own." }
        guard streamOpened else { return "Couldn't tell: the developer connection's picture stream didn't open." }
        if usbStillRunning && usbFramesDuring > 0 && streamPackets > 0 {
            return "Yes: USB capture kept delivering frames (\(usbFramesDuring)) while the developer connection streamed (\(streamPackets) packets)."
        }
        if !usbStillRunning || streamPackets == 0 {
            return "No: one route stopped while both were open (USB capture running: \(usbStillRunning), stream packets: \(streamPackets))."
        }
        return "Probably: both stayed open, but the USB picture sent no new frame while the screen was still. Run it again while something moves on the phone."
    }

    func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }

    public func run() async -> (steps: [Step], verdict: String) {
        var steps: [Step] = []
        let device: DeviceInfo
        do {
            device = try devicectl.resolve(deviceQuery)
            steps.append(Step(name: "Find the phone", ok: true,
                              detail: "\(device.name), iOS \(device.osVersion ?? "?"), \(device.transport ?? "unknown link"), tunnel \(device.tunnelState ?? "?")"))
        } catch {
            steps.append(Step(name: "Find the phone", ok: false, detail: String(describing: error)))
            return (steps, "Couldn't tell: no phone found.")
        }

        // 1. USB capture alone.
        var usbAlone = false
        do {
            let image = try await capture.frame(udid: device.udid, name: device.name, timeout: 12)
            let before = capture.frameCount
            await sleep(2)
            usbAlone = true
            steps.append(Step(name: "USB picture alone (QuickTime's route)", ok: true,
                              detail: "\(image.width)x\(image.height), \(capture.frameCount - before) frames in 2 s"))
        } catch {
            steps.append(Step(name: "USB picture alone (QuickTime's route)", ok: false, detail: String(describing: error)))
        }

        // 2. The developer connection, with USB capture still running.
        var streamOpened = false
        var framesDuring = 0
        var packets = 0
        guard let cd = coreDevice else {
            steps.append(Step(name: "Developer connection (Device Hub's route)", ok: nil, detail: "Turned off by --backend wda."))
            return (steps, "Couldn't tell: the developer connection is turned off.")
        }
        if !CoreDeviceDriver.frameworkAvailable {
            steps.append(Step(name: "Developer connection (Device Hub's route)", ok: nil, detail: "Xcode 27's CoreDevice framework isn't installed on this Mac."))
            return (steps, "Couldn't tell: Xcode 27 isn't installed.")
        }
        do {
            try cd.checkSupported()
            _ = try cd.socket(CoreDeviceHIDWire.buttonFeature)
            let before = capture.frameCount
            try cd.ensureStream()
            streamOpened = true
            await sleep(3)
            packets = cd.streamGate?.packets ?? 0
            framesDuring = capture.frameCount - before
            steps.append(Step(name: "Developer connection and picture stream (Device Hub's route)", ok: packets > 0,
                              detail: "\(packets) stream packets in 3 s via \(cd.streamGate?.hostInterface.map { "\($0.name) \($0.address)" } ?? "?")"))
        } catch {
            steps.append(Step(name: "Developer connection and picture stream (Device Hub's route)", ok: false, detail: String(describing: error)))
        }
        if usbAlone {
            steps.append(Step(name: "USB picture while the developer connection is open", ok: capture.isCapturing && framesDuring > 0,
                              detail: "capture running: \(capture.isCapturing), \(framesDuring) frames during the stream"))
        }
        // 3. A devicectl screenshot over the same link, then close the stream.
        do {
            let data = try devicectl.screenshot(device: device)
            steps.append(Step(name: "devicectl screenshot with both open", ok: true, detail: "\(data.count) bytes"))
        } catch {
            steps.append(Step(name: "devicectl screenshot with both open", ok: false, detail: String(describing: error)))
        }
        let stillRunning = capture.isCapturing
        cd.releaseStream()
        if usbAlone {
            let before = capture.frameCount
            await sleep(2)
            steps.append(Step(name: "USB picture after closing the stream", ok: capture.isCapturing,
                              detail: "\(capture.frameCount - before) frames in 2 s"))
        }
        capture.stop()
        return (steps, Self.sharingVerdict(usbAlone: usbAlone, streamOpened: streamOpened, usbFramesDuring: framesDuring,
                                           usbStillRunning: stillRunning, streamPackets: packets))
    }
}
