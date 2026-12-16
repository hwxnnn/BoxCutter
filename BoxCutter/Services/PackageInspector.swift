import Foundation
import AppKit

enum PackageInspector {

    enum InspectionError: LocalizedError {
        case fileNotFound(URL)
        case notAPackage(URL)
        case invalidPackage(URL)
        case detailsUnavailable

        var errorDescription: String? {
            switch self {
            case .fileNotFound(let url): return "File not found: \(url.path)"
            case .notAPackage(let url): return "Not a .pkg file: \(url.lastPathComponent)"
            case .invalidPackage(let url):
                return "macOS could not read \(url.lastPathComponent) as an installer package. Try downloading a fresh copy."
            case .detailsUnavailable: return "Some package details could not be read."
            }
        }
    }

    // MARK: - Quick Inspection (fast — runs on file drop)

    nonisolated static func inspectQuick(url: URL) async throws -> PackageInfo {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw InspectionError.fileNotFound(url)
        }
        guard url.pathExtension.lowercased() == "pkg" else {
            throw InspectionError.notAPackage(url)
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0

        var info = PackageInfo(
            fileURL: url,
            fileName: url.lastPathComponent,
            fileSize: fileSize
        )

        // Run pkginfo and signature check in TRUE parallel (detached from actor)
        async let pkgInfo = Task.detached { try Self.fetchPackageInfo(url: url) }.value
        async let sigInfo = Task.detached { try? Self.fetchSignatureInfo(url: url) }.value

        let (pkg, sig) = try await (pkgInfo, sigInfo)

        info.packageName = pkg.name
        info.packageIdentifier = pkg.identifier
        info.version = pkg.version
        info.installLocation = pkg.location
        if let sig {
            info.isSigned = sig.isSigned
            info.signingStatus = sig.status
            info.certificateChain = sig.chain
        }

        return info
    }

    // MARK: - Detail Inspection (lazy — runs on "Details" tap)

    nonisolated static func inspectDetails(info: inout PackageInfo) async {
        let url = info.fileURL

        async let files = Task.detached { try? Self.fetchPayloadFiles(url: url) }.value
        async let scriptsAndLicense = Task.detached { try? Self.fetchScriptAndLicenseInfo(url: url) }.value

        let (payloadFiles, detail) = await (files, scriptsAndLicense)

        if let payloadFiles {
            info.payloadFiles = payloadFiles
        }
        if let detail {
            info.hasPreinstallScript = detail.hasPreinstall
            info.hasPostinstallScript = detail.hasPostinstall
            info.licenseText = detail.license
        }
        if payloadFiles == nil || detail == nil {
            info.detailWarning = InspectionError.detailsUnavailable.localizedDescription
        }
        info.detailsLoaded = true
    }

    // MARK: - CLI Wrappers

    private struct PkgMetadata {
        let name: String
        let identifier: String
        let version: String
        let location: String
    }

    nonisolated private static func fetchPackageInfo(url: URL) throws -> PkgMetadata {
        let result = try runProcess("/usr/sbin/installer", arguments: ["-pkginfo", "-pkg", url.path])
        guard result.status == 0 else { throw InspectionError.invalidPackage(url) }
        return parsePkgInfo(result.output)
    }

    private struct SignatureInfo {
        let isSigned: Bool
        let status: String
        let chain: [String]
    }

    nonisolated private static func fetchSignatureInfo(url: URL) throws -> SignatureInfo {
        // pkgutil reports unsigned packages with a nonzero exit status. Read the
        // status text independently of structural validation via installer -pkginfo.
        let result = try runProcess("/usr/sbin/pkgutil", arguments: ["--check-signature", url.path])
        return parseSignatureInfo(result.output)
    }

    nonisolated private static func fetchPayloadFiles(url: URL) throws -> [String] {
        let result = try runProcess("/usr/sbin/pkgutil", arguments: ["--payload-files", url.path])
        guard result.status == 0 else { throw InspectionError.detailsUnavailable }
        return result.output.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    private struct PackageDetail {
        let hasPreinstall: Bool
        let hasPostinstall: Bool
        let license: String
    }

    nonisolated private static func fetchScriptAndLicenseInfo(url: URL) throws -> PackageDetail {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BoxCutter-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fm = FileManager.default
        let isBundle = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let scanRoot: URL
        if isBundle {
            scanRoot = url.appendingPathComponent("Contents")
        } else {
            let result = try runProcess("/usr/sbin/pkgutil", arguments: ["--expand", url.path, tmpDir.path])
            guard result.status == 0 else { throw InspectionError.detailsUnavailable }
            scanRoot = tmpDir
        }
        guard let enumerator = fm.enumerator(atPath: scanRoot.path) else {
            throw InspectionError.detailsUnavailable
        }

        var hasPreinstall = false
        var hasPostinstall = false
        var license = ""

        while let file = enumerator.nextObject() as? String {
            let name = (file as NSString).lastPathComponent.lowercased()
            if name == "preinstall" { hasPreinstall = true }
            if name == "postinstall" { hasPostinstall = true }

            // Look for license files
            if license.isEmpty {
                if name.hasPrefix("license") || name.hasPrefix("licence") {
                    let fullPath = scanRoot.appendingPathComponent(file)
                    if name.hasSuffix(".rtf") {
                        // Convert RTF to plain text
                        if let rtfData = try? Data(contentsOf: fullPath),
                           let attrStr = NSAttributedString(rtf: rtfData, documentAttributes: nil) {
                            license = attrStr.string
                        }
                    } else if name.hasSuffix(".txt") || name.hasSuffix(".md") {
                        license = (try? String(contentsOf: fullPath, encoding: .utf8)) ?? ""
                    } else if name.hasSuffix(".html") || name.hasSuffix(".htm") {
                        if let htmlData = try? Data(contentsOf: fullPath),
                           let attrStr = NSAttributedString(html: htmlData, documentAttributes: nil) {
                            license = attrStr.string
                        }
                    }
                }
            }
        }

        return PackageDetail(hasPreinstall: hasPreinstall, hasPostinstall: hasPostinstall, license: license)
    }

    // MARK: - Process Runner

    nonisolated private static func runProcess(
        _ path: String, arguments: [String]
    ) throws -> (output: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return (String(decoding: data, as: UTF8.self), process.terminationStatus)
    }

    // MARK: - Parsers

    nonisolated private static func parsePkgInfo(_ output: String) -> PkgMetadata {
        var name = ""
        var identifier = ""
        var version = ""
        var location = "/"

        for line in output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Package name:") {
                name = String(trimmed.dropFirst("Package name:".count)).trimmingCharacters(in: .whitespaces)
            }
            if trimmed.hasPrefix("pkgid:") {
                identifier = String(trimmed.dropFirst("pkgid:".count)).trimmingCharacters(in: .whitespaces)
            }
            if trimmed.hasPrefix("version:") {
                version = String(trimmed.dropFirst("version:".count)).trimmingCharacters(in: .whitespaces)
            }
            if trimmed.hasPrefix("location:") {
                location = String(trimmed.dropFirst("location:".count)).trimmingCharacters(in: .whitespaces)
            }
        }

        return PkgMetadata(name: name, identifier: identifier, version: version, location: location)
    }

    nonisolated private static func parseSignatureInfo(_ output: String) -> SignatureInfo {
        let lines = output.components(separatedBy: "\n")
        var isSigned = false
        var status = "Unsigned"
        var chain: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.contains("signed by") {
                isSigned = true
                status = "Signed"
            }
            if trimmed.contains("Status: ") {
                status = String(trimmed.dropFirst("Status: ".count)).trimmingCharacters(in: .whitespaces)
            }
            if let range = trimmed.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
                let cert = String(trimmed[range.upperBound...])
                chain.append(cert)
            }
        }

        if !isSigned && chain.isEmpty {
            status = "Unsigned"
        }

        return SignatureInfo(isSigned: isSigned, status: status, chain: chain)
    }
}
