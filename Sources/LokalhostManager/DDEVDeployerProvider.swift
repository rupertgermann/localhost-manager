import CryptoKit
import Darwin
import Foundation

final class DDEVDeployerProvider {
    static let provider = "providers/typo3-deployer.yaml"
    static let helper = "typo3-deployer-pull/pull.sh"
    static let license = "typo3-deployer-pull/COPYING"
    static let resourceName = "ddev-typo3-deployer-pull-v3.0.1"

    static func resourceDirectory() throws -> URL {
        // SwiftPM's Bundle.module embeds a build-machine path. Locate the copied resources
        // relative to the installed app, the swift run executable, or the XCTest bundle.
        let bundle = Bundle(for: DDEVDeployerProvider.self)
        let root = bundle.bundleURL.pathExtension == "xctest"
            ? bundle.bundleURL.deletingLastPathComponent() : bundle.resourceURL
        let source = root?.appendingPathComponent("LokalhostManager_LokalhostManager.bundle")
            .appendingPathComponent(resourceName)
        guard let source, FileManager.default.isReadableFile(atPath: source.appendingPathComponent("install.yaml").path) else {
            throw ManagerError("The bundled TYPO3 Deployer provider is missing. Reinstall Localhost Manager.")
        }
        return source
    }

    // Only known upstream files may be replaced when renaming the provider or updating the helper.
    private static let legacyProviderHash = "6f6cc1d04df4ff181d73237c6ba300338ca42ebecc916f76535b316ebcef8079"
    private static let legacyHelperHashes: Set<String> = [
        "10a6311432e0a3c61b032dd6404333c6beb800673f42205c41ad4f1b37867512",
        "22c469f4114e93062266afedb04a752e85101b1df879c9eb2bf11a12e7c43296",
        "48a7fb5aa3e5ec3d67bc5c79dde2eb48cf8313a9076946fb903d3779324d4b4c",
        "693c7861002d64aea2f3bd55d0c3d9bab88d679fa9f78e408ab03122ba492cd8",
        "a5cb67323eddca96e12bb5363e2e5f9d208aa5470a3d72b63619e56342c11660" // Unpatched v3.0.1
    ]

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func conflict(_ url: URL) -> ManagerError {
        ManagerError("The bundled TYPO3 Deployer provider conflicts with " + url.path
            + ". Review and back up your project changes before replacing them, or run your customized provider from DDEV.")
    }

    // DDEV writes through directory links. Verify each destination and its parents before installation.
    private static func exists(_ url: URL, type: mode_t) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == type else { throw conflict(url) }
        return true
    }

    private static func contents(_ url: URL) throws -> Data? {
        try exists(url, type: S_IFREG) ? Data(contentsOf: url) : nil
    }

    // DDEV replaces the entire manifest on install. Only accept the generated layout
    // of known releases, including their exact file list and empty removal actions.
    private static func isManagedManifest(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let lines = text.split(whereSeparator: \.isNewline)
        let installDate = #/install_date: "\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(Z|[+-]\d{2}:\d{2})"/#
        guard lines.count == 10, lines[0] == "name: typo3-deployer-pull",
              lines[3].wholeMatch(of: installDate) != nil else { return false }
        let expectedProvider: String
        if lines[1].lowercased() == "repository: erhaweb/ddev-typo3-deployer-pull" {
            switch lines[2] {
            case "version: v1.0.0", "version: v1.0.1", "version: v2.0.0", "version: v2.0.1":
                expectedProvider = "providers/deployer.yaml"
            case "version: v3.0.0", "version: v3.0.1":
                expectedProvider = provider
            default: return false
            }
        } else {
            guard lines[1].hasPrefix("repository: /"), lines[1].hasSuffix("/" + resourceName),
                  !lines[1].contains(" #"), lines[2] == "version: \"\"" else { return false }
            expectedProvider = provider
        }
        return lines.dropFirst(4).elementsEqual([
            "project_files:",
            "    - \(expectedProvider)",
            "    - \(helper)",
            "    - \(license)",
            "global_files: []",
            "removal_actions: []"
        ])
    }

    static func installationSource(in directory: URL) throws -> URL? {
        let config = directory.appendingPathComponent(".ddev")
        guard try exists(config, type: S_IFDIR) else { throw ManagerError("The project's .ddev folder is missing.") }
        let source = try resourceDirectory()
        _ = try exists(config.appendingPathComponent("providers"), type: S_IFDIR)
        let modernURL = config.appendingPathComponent(provider)
        let modern = try contents(modernURL)
        if let modern, modern != (try Data(contentsOf: source.appendingPathComponent(provider))) {
            throw conflict(modernURL)
        }
        _ = try exists(config.appendingPathComponent("typo3-deployer-pull"), type: S_IFDIR)
        let helperURL = config.appendingPathComponent(helper)
        let installedHelper = try contents(helperURL)
        let bundledHelper = try Data(contentsOf: source.appendingPathComponent(helper))
        if modern != nil, installedHelper == bundledHelper { return nil }
        if let installedHelper, installedHelper != bundledHelper, !legacyHelperHashes.contains(digest(installedHelper)) {
            throw conflict(helperURL)
        }
        let legacyURL = config.appendingPathComponent("providers/deployer.yaml")
        if let legacy = try contents(legacyURL), String(decoding: legacy, as: UTF8.self).contains(helper),
           digest(legacy) != legacyProviderHash {
            throw conflict(legacyURL)
        }
        let licenseURL = config.appendingPathComponent(license)
        if let installed = try contents(licenseURL), installed != (try Data(contentsOf: source.appendingPathComponent(license))) {
            throw conflict(licenseURL)
        }
        let metadata = config.appendingPathComponent("addon-metadata")
        let addon = metadata.appendingPathComponent("typo3-deployer-pull")
        _ = try exists(metadata, type: S_IFDIR)
        _ = try exists(addon, type: S_IFDIR)
        let manifest = addon.appendingPathComponent("manifest.yaml")
        if let data = try contents(manifest), !isManagedManifest(data) { throw conflict(manifest) }
        return source
    }
}

extension DDEVCLI {
    func ensureDeployerProvider(in directory: URL, onOutput: (@MainActor @Sendable (String) -> Void)? = nil) async throws {
        guard let source = try DDEVDeployerProvider.installationSource(in: directory) else { return }
        _ = try await run(["add-on", "get", source.path, "--skip-deps"], directory: directory, timeout: 60, onOutput: onOutput)
        // DDEV can exit successfully after skipping a conflicting file.
        for file in [DDEVDeployerProvider.provider, DDEVDeployerProvider.helper, DDEVDeployerProvider.license] {
            let installed = directory.appendingPathComponent(".ddev").appendingPathComponent(file)
            guard FileManager.default.contentsEqual(atPath: installed.path, andPath: source.appendingPathComponent(file).path) else {
                throw ManagerError("DDEV did not install the bundled version of .ddev/" + file + ". Review the project before retrying.")
            }
        }
    }
}
