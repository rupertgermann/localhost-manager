import XCTest
@testable import LokalhostManager

final class DDEVDeployerProviderTests: XCTestCase {
    let files = FileManager.default
    let project = FileManager.default.temporaryDirectory.appendingPathComponent("Deployer tests " + UUID().uuidString)
    var config: URL { project.appendingPathComponent(".ddev") }

    override func setUpWithError() throws {
        try files.createDirectory(at: config, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try files.removeItem(at: project)
    }

    func testInstallsPackagedProviderOnceAndRefusesChangedPhaseMappingsOrHelper() async throws {
        let ddev = project.appendingPathComponent("ddev")
        try """
        #!/bin/sh
        set -eu
        test "$1" = add-on && test "$2" = get && test "$4" = --skip-deps
        test -f "$3/install.yaml" && test -f "$3/LICENSE.txt"
        mkdir -p .ddev/providers .ddev/typo3-deployer-pull
        cp "$3/providers/typo3-deployer.yaml" .ddev/providers/
        cp "$3/typo3-deployer-pull/pull.sh" "$3/typo3-deployer-pull/COPYING" .ddev/typo3-deployer-pull/
        """.write(to: ddev, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ddev.path)
        let cli = DDEVCLI(executable: ddev.path)
        try await cli.ensureDeployerProvider(in: project)
        try files.removeItem(at: ddev)
        try await cli.ensureDeployerProvider(in: project)
        let provider = config.appendingPathComponent(DDEVDeployerProvider.provider)
        let original = try String(contentsOf: provider)
        let swapped = original.replacingOccurrences(of: "db_import_command:", with: "phase_placeholder:")
            .replacingOccurrences(of: "files_import_command:", with: "db_import_command:")
            .replacingOccurrences(of: "phase_placeholder:", with: "files_import_command:")
        try swapped.write(to: provider, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try DDEVDeployerProvider.installationSource(in: project)) {
            XCTAssertTrue($0.localizedDescription.contains("providers/typo3-deployer.yaml"))
        }
        XCTAssertEqual(try String(contentsOf: provider), swapped)

        try original.write(to: provider, atomically: true, encoding: .utf8)
        let helper = config.appendingPathComponent(DDEVDeployerProvider.helper)
        let truncated = "#!/bin/bash\nexit 0\n"
        try truncated.write(to: helper, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try DDEVDeployerProvider.installationSource(in: project)) {
            XCTAssertTrue($0.localizedDescription.contains("typo3-deployer-pull/pull.sh"))
        }
        XCTAssertEqual(try String(contentsOf: helper), truncated)
    }

    func testCustomizedLegacyHelperAndLinkedDestinationStopBeforeInstall() throws {
        let helper = config.appendingPathComponent(DDEVDeployerProvider.helper)
        try files.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        let custom = "#ddev-generated\n# My changes\n"
        try custom.write(to: helper, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try DDEVDeployerProvider.installationSource(in: project)) {
            XCTAssertTrue($0.localizedDescription.contains("typo3-deployer-pull/pull.sh"))
        }
        XCTAssertEqual(try String(contentsOf: helper), custom)

        let external = project.appendingPathComponent("shared")
        try files.createDirectory(at: external, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: config.appendingPathComponent("providers"), withDestinationURL: external)
        XCTAssertThrowsError(try DDEVDeployerProvider.installationSource(in: project)) {
            XCTAssertTrue($0.localizedDescription.contains("providers"))
        }
    }

    func testOnlyUnmodifiedReleaseAndBundledManifestsAllowReinstallation() throws {
        let manifest = config.appendingPathComponent("addon-metadata/typo3-deployer-pull/manifest.yaml")
        try files.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let current = """
        name: typo3-deployer-pull
        repository: ErHaWeb/ddev-typo3-deployer-pull
        version: v3.0.1
        install_date: "2026-12-11T21:44:44+01:00"
        project_files:
            - providers/typo3-deployer.yaml
            - typo3-deployer-pull/pull.sh
            - typo3-deployer-pull/COPYING
        global_files: []
        removal_actions: []

        """
        let legacy = current.replacingOccurrences(of: "v3.0.1", with: "v2.0.1")
            .replacingOccurrences(of: "providers/typo3-deployer.yaml", with: "providers/deployer.yaml")
        let bundled = current.replacingOccurrences(of: "ErHaWeb/ddev-typo3-deployer-pull",
                                                    with: "/Applications/Localhost Manager.app/Contents/Resources/" + DDEVDeployerProvider.resourceName)
            .replacingOccurrences(of: "version: v3.0.1", with: "version: \"\"")
        for original in [current, legacy, bundled] {
            try original.write(to: manifest, atomically: true, encoding: .utf8)
            XCTAssertNotNil(try DDEVDeployerProvider.installationSource(in: project))
        }
        for custom in [
            current.replacingOccurrences(of: "removal_actions: []", with: "removal_actions:\n    - echo cleanup"),
            current.replacingOccurrences(of: "global_files: []", with: "global_files: [global/custom]"),
            legacy.replacingOccurrences(of: "providers/deployer.yaml", with: "providers/custom.yaml"),
            bundled + "dependencies: [custom]\n",
            current.replacingOccurrences(of: "v3.0.1", with: "custom-branch")
        ] {
            try custom.write(to: manifest, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try DDEVDeployerProvider.installationSource(in: project)) {
                XCTAssertTrue($0.localizedDescription.contains("manifest.yaml"))
            }
            XCTAssertEqual(try Data(contentsOf: manifest), Data(custom.utf8))
        }
    }

    func testSuccessfulExitWithoutInstalledFilesIsReported() async throws {
        do {
            try await DDEVCLI(executable: "/usr/bin/true").ensureDeployerProvider(in: project)
            XCTFail("DDEV skipped the provider")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("did not install"), error.localizedDescription)
        }
    }
}
