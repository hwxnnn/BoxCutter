import Foundation
import Darwin

// Compile this target without the real installer transports. Never send a package
// to installer/osascript or talk to the registered service during these tests.
final class DirectInstaller {
    var onOutputLine: ((String) -> Void)?
    static var calls: [(path: String, target: String)] = []
    func installPackage(atPath path: String, target: String) async -> (Bool, String) {
        Self.calls.append((path, target))
        return (true, "Test only")
    }
}

final class HelperManager {
    static let shared = HelperManager()
    var isHelperInstalled = false
    func installHelper() { preconditionFailure("Tests do not register the helper") }
}

final class XPCClient {
    var onOutputLine: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    static var result: HelperInstallResult = .outcomeUnknown("Reply lost")
    func installPackage(atPath _: String, target _: String) async -> HelperInstallResult {
        Self.result
    }
}

@main
struct InstallerRegressionTests {
    enum Failure: Error { case check(String) }

    static func check(_ condition: Bool, _ name: String) throws {
        guard condition else { throw Failure.check(name) }
        print("PASS: \(name)")
    }

    static func run(_ tool: String, _ arguments: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw Failure.check("\(tool) failed") }
    }

    static func wait(for condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.check("Timed out waiting for state transition")
    }

    static func finished(_ model: AppViewModel) -> Bool {
        switch model.state {
        case .completed, .failed, .dmgCompleted, .dmgFailed: true
        default: false
        }
    }

    static func main() async {
        do {
            try await regressions()
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    static func regressions() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fm = FileManager.default
        let suite = "BoxCutter.InstallerRegression.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.playSoundOnComplete = false
        settings.autoOpenSingleDMGApp = false
        settings.autoRevealSingleDMGApp = false
        settings.trashAfterInstall = false
        settings.trashDMGAfterInstall = false
        settings.universalAppThinningMode = .never

        func directory(_ name: String) throws -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let destination = try directory("Applications")
        let pkgPayload = try directory("fixture-payload")
        let packages = try directory("packages")
        let good = packages.appendingPathComponent("Good.pkg")
        let broken = packages.appendingPathComponent("Truncated.pkg")
        try Data("ordinary synthetic fixture".utf8).write(to: pkgPayload.appendingPathComponent("test.txt"))
        try run("/usr/bin/pkgbuild", ["--root", pkgPayload.path, "--identifier", "org.example.BoxCutterFixture",
                                    "--version", "1.0", "--install-location", "/Applications", good.path])
        try Data(Data(contentsOf: good).prefix(7)).write(to: broken)
        func model() -> AppViewModel { AppViewModel(settings: settings, applicationsDirectory: destination) }

        let pkg = model()
        for confirmation in [true, false] {
            settings.confirmBeforeInstall = confirmation
            pkg.handleFile(url: broken)
            try await wait { finished(pkg) || { if case .packageReady = pkg.state { return true }; return false }() }
            guard case .failed(_, let message) = pkg.state else { throw Failure.check("Malformed PKG reached preview") }
            try check(message.contains("could not read") && DirectInstaller.calls.isEmpty,
                      "malformed package is rejected before privileged dispatch (confirmation: \(confirmation))")
            pkg.reset()
        }
        settings.confirmBeforeInstall = true
        pkg.handleFile(url: good)
        try await wait { if case .packageReady = pkg.state { return !pkg.detailsLoading }; return false }
        guard case .packageReady(let package) = pkg.state else { throw Failure.check("Valid PKG preview missing") }
        try check(package.detailsLoaded && package.detailWarning == nil && !package.isSigned,
                  "valid unsigned package can still be inspected")

        let testVolume = root.appendingPathComponent("volume.dmg")
        let mount = try directory("MountedDestination")
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "8m", "-fs", "HFS+",
                                    "-volname", "BoxCutter Regression", testVolume.path])
        try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, testVolume.path])
        var attached = true
        defer { if attached { try? run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path]) } }
        settings.rememberInstallTarget = true
        pkg.installTarget = mount.path
        pkg.install(package: package)
        try await wait { finished(pkg) }
        try check(DirectInstaller.calls.last?.target == mount.path, "a mounted volume is passed to the installer")
        pkg.reset()
        settings.rememberInstallTarget = false
        settings.confirmBeforeInstall = false
        pkg.handleFile(url: good)
        try await wait { finished(pkg) }
        try check(DirectInstaller.calls.last?.target == "/", "disabling Remember affects the next job without a relaunch")
        pkg.reset()
        settings.rememberInstallTarget = true
        settings.confirmBeforeInstall = true
        pkg.handleFile(url: good)
        try await wait { if case .packageReady = pkg.state { return !pkg.detailsLoading }; return false }
        pkg.installTarget = mount.path
        try run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path])
        attached = false
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        let before = DirectInstaller.calls.count
        pkg.install(package: package)
        try await wait { finished(pkg) }
        guard case .failed(_, let unavailable) = pkg.state else { throw Failure.check("Unavailable volume was accepted") }
        try check(unavailable.contains("no longer available") && DirectInstaller.calls.count == before
                  && settings.lastInstallTarget == mount.path,
                  "unmounted selection stays remembered and is never redirected to the boot disk")

        settings.rememberInstallTarget = false
        settings.confirmBeforeInstall = false
        settings.privilegeMethod = .helper
        HelperManager.shared.isHelperInstalled = true
        for outcome: HelperInstallResult in [.outcomeUnknown("Reply lost"), .failed("Installer failed"), .notDispatched("Unavailable")] {
            pkg.reset()
            XPCClient.result = outcome
            let requests = DirectInstaller.calls.count
            pkg.handleFile(url: good)
            try await wait { finished(pkg) }
            let expected: Int
            if case .notDispatched = outcome { expected = 1 } else { expected = 0 }
            try check(DirectInstaller.calls.count - requests == expected,
                      "fallback only occurs when the helper did not start: \(outcome)")
        }
        HelperManager.shared.isHelperInstalled = false
        settings.privilegeMethod = .appleScript

        let packageImage = root.appendingPathComponent("Packages.dmg")
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-srcfolder", packages.path, "-format", "UDZO",
                                    "-volname", "BoxCutter PKG \(UUID().uuidString.prefix(8))", packageImage.path])
        let queue = model()
        queue.handleFile(url: packageImage)
        try await wait { if case .dmgReady = queue.state { return true }; return false }
        defer { queue.reset() }
        guard case .dmgReady(let packagePreview) = queue.state else { throw Failure.check("Package queue missing") }
        packagePreview.pkgs.forEach(queue.togglePkgSelection)
        let count = DirectInstaller.calls.count
        queue.installSelected()
        try await wait { finished(queue) }
        guard case .dmgCompleted(_, let completed) = queue.state else { throw Failure.check("Valid queued package failed") }
        try check(completed.map(\.packageName) == ["Good"] && queue.dmgInstallErrors.count == 1 &&
                  DirectInstaller.calls.count == count + 1,
                  "mixed-validity PKG queue skips the malformed member")

        let appContents = try directory("image/Fixture.app/Contents/MacOS").deletingLastPathComponent()
        let appSource = appContents.deletingLastPathComponent()
        let source = appSource.deletingLastPathComponent()
        let executable = appContents.appendingPathComponent("MacOS/Fixture")
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        func writePlist(_ contents: URL, id: String) throws {
            try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": id, "CFBundleExecutable": "Fixture",
                                   "CFBundlePackageType": "APPL", "CFBundleVersion": "1.0"],
                format: .xml, options: 0
            ).write(to: contents.appendingPathComponent("Info.plist"))
        }
        try writePlist(appContents, id: "org.example.BoxCutterAppFixture")
        _ = try directory("image/Empty.app")
        try Data("not an app".utf8).write(to: source.appendingPathComponent("Text.app"))
        let initial = try DMGService.findApps(at: source, applicationsDirectory: destination)
        try check(initial.map(\.appName) == ["Fixture"], "discovery ignores a file and an empty directory named .app")
        let hiddenBytes = 2_000_000
        let hiddenResource = appContents.appendingPathComponent(".test-resource")
        try Data(repeating: 0, count: hiddenBytes).write(to: hiddenResource)
        let preview = try DMGService.findApps(at: source, applicationsDirectory: destination)
        try check(preview[0].appSize - initial[0].appSize == hiddenBytes, "preview includes hidden resource bytes")

        let image = root.appendingPathComponent("Apps.dmg")
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-srcfolder", source.path, "-format", "UDZO",
                                    "-volname", "BoxCutter DMG \(UUID().uuidString.prefix(8))", image.path])
        let app = model()
        defer { app.reset() }
        app.handleFile(url: image)
        try await wait { if case .dmgReady = app.state { return true }; return false }
        app.installSelected()
        try await wait { finished(app) }
        guard case .dmgCompleted(let apps, _) = app.state else { throw Failure.check("Valid DMG app failed") }
        try check(apps.count == 1 && apps[0].appName == "Fixture", "real DMG import installs only the valid app")

        let collision = try directory("DifferentApplications/Fixture.app/Contents").deletingLastPathComponent()
        let collisionPlist = collision.appendingPathComponent("Contents/Info.plist")
        try writePlist(collisionPlist.deletingLastPathComponent(), id: "org.example.DifferentApp")
        let original = try Data(contentsOf: collisionPlist)
        do {
            _ = try await DMGService.copyApp(from: preview[0], applicationsDirectory: collision.deletingLastPathComponent()) { _ in }
            throw Failure.check("Same-name collision wasn't blocked")
        } catch is DMGError {
            let remaining = try Data(contentsOf: collisionPlist)
            try check(remaining == original, "same-name different app is left in place")
        }
        try fm.removeItem(at: executable)
        do {
            _ = try await DMGService.copyApp(from: preview[0], applicationsDirectory: try directory("InvalidCopies")) { _ in }
            throw Failure.check("Invalid app was finalized")
        } catch is DMGError {
            try check(true, "staging copy is revalidated before finalization")
        }
    }
}
