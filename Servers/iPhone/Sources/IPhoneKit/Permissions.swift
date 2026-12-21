import ApplicationServices
import CoreGraphics
import Foundation

/// macOS privacy permissions. They are granted to the app that launched this server (Claude,
/// Terminal, iTerm, VS Code, ...), because macOS attributes a child process to its parent app.
public enum Permissions {
    public static var accessibility: Bool { AXIsProcessTrusted() }
    public static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows the system prompts for both permissions (only the first time for each).
    public static func request() {
        _ = CGRequestScreenCaptureAccess()
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    public static func requireAccessibility() throws {
        guard accessibility else {
            throw ToolError("""
            Accessibility permission is missing, so taps and typing can't be sent. Open System Settings > \
            Privacy & Security > Accessibility, turn on the app that runs this MCP server (for example Claude, \
            Terminal or iTerm), then restart that app. `iphone-mcp doctor` shows the current state.
            """)
        }
    }

    public static func requireScreenRecording() throws {
        guard screenRecording else {
            throw ToolError("""
            Screen Recording permission is missing, so the iPhone screen can't be captured. Open System Settings > \
            Privacy & Security > Screen & System Audio Recording, turn on the app that runs this MCP server (for \
            example Claude, Terminal or iTerm), then restart that app. `iphone-mcp doctor` shows the current state.
            """)
        }
    }

    /// Name of the app macOS will most likely ask about: the nearest parent that is a .app bundle.
    public static func responsibleAppName() -> String? {
        var pid = getppid()
        for _ in 0..<8 {
            guard pid > 1, let path = executablePath(of: pid) else { return nil }
            if let range = path.range(of: ".app/", options: .backwards) {
                let appPath = String(path[..<range.lowerBound])
                return (appPath as NSString).lastPathComponent
            }
            guard let parent = parentPID(of: pid), parent != pid else { return nil }
            pid = parent
        }
        return nil
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(cString: buf)
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}
