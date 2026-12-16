import Foundation

/// macOS gates `~/Desktop`, `~/Documents`, `~/Downloads` and removable volumes behind TCC.
///
/// The permission prompt is raised only for the *responsible* process, and only when that
/// process itself touches the file. BoxCutter does its real work through child tools —
/// `hdiutil`, `installer`, `pkgutil` — which inherit the decision but never trigger the
/// prompt. Without an explicit read from the app first, a file in one of those folders
/// fails silently deep inside a tool and surfaces as a misleading message such as
/// "image not recognized".
enum FileAccess {

    /// Touches the item so macOS attributes access to BoxCutter and can ask for permission.
    nonisolated static func prime(_ url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            return (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        do {
            _ = try handle.read(upToCount: 1)
            return true
        } catch {
            return false
        }
    }

    static func deniedMessage(for url: URL) -> String {
        "BoxCutter can't read \(url.lastPathComponent). Grant access to the folder it is in "
        + "under System Settings \u{203A} Privacy & Security \u{203A} Files and Folders."
    }
}
