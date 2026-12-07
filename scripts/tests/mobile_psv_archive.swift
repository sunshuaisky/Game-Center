import Foundation

private func makeVitaSFO(entries: [(String, String)]) -> Data {
    let sorted = entries.sorted { $0.0 < $1.0 }
    var keyTable = Data()
    var dataTable = Data()
    var indexEntries = Data()

    for (key, value) in sorted {
        let keyOffset = UInt16(keyTable.count)
        keyTable.append(contentsOf: key.utf8)
        keyTable.append(0)

        let valueBytes = Array(value.utf8) + [0]
        let paddedLen = ((valueBytes.count + 3) / 4) * 4
        let dataOffset = UInt32(dataTable.count)
        dataTable.append(contentsOf: valueBytes)
        if paddedLen > valueBytes.count {
            dataTable.append(contentsOf: [UInt8](repeating: 0, count: paddedLen - valueBytes.count))
        }

        func appendLE16(_ v: UInt16) {
            indexEntries.append(UInt8(v & 0xFF))
            indexEntries.append(UInt8((v >> 8) & 0xFF))
        }
        func appendLE32(_ v: UInt32) {
            for shift in [0, 8, 16, 24] {
                indexEntries.append(UInt8((v >> shift) & 0xFF))
            }
        }
        appendLE16(keyOffset)
        appendLE16(0x0204)
        appendLE32(UInt32(valueBytes.count))
        appendLE32(UInt32(paddedLen))
        appendLE32(dataOffset)
    }

    while keyTable.count % 4 != 0 { keyTable.append(0) }
    let keyTableStart = UInt32(20 + indexEntries.count)
    let dataTableStart = keyTableStart + UInt32(keyTable.count)

    var header = Data([0x00, 0x50, 0x53, 0x46, 0x01, 0x01, 0x00, 0x00])
    for v in [keyTableStart, dataTableStart, UInt32(sorted.count)] {
        for shift in [0, 8, 16, 24] {
            header.append(UInt8((v >> shift) & 0xFF))
        }
    }
    return header + indexEntries + keyTable + dataTable
}

private func zipDirectory(_ sourceDir: URL, to zipURL: URL) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    p.arguments = ["-c", "-k", "--keepParent", sourceDir.path, zipURL.path]
    try p.run()
    p.waitUntilExit()
    precondition(p.terminationStatus == 0, "ditto zip creation failed")
}

@main
struct MobilePSVArchiveTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gc-psv-archive-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Multi-content MaiDump ZIP: outer release folder containing PCSH10079 (gd v01.00),
        //    PCSH10079_patch (gp v01.05), PCSH10079_addc/DSCSHMDLC0000001 (ac for PCSH10059), plus __MACOSX junk.
        let releaseDir = root.appendingPathComponent("-数码宝贝[PCSH10079][1.05][DLC][Mai]", isDirectory: true)
        let baseDir = releaseDir.appendingPathComponent("PCSH10079", isDirectory: true)
        let patchDir = releaseDir.appendingPathComponent("PCSH10079_patch", isDirectory: true)
        let dlcDir = releaseDir.appendingPathComponent("PCSH10079_addc/DSCSHMDLC0000001", isDirectory: true)

        try fm.createDirectory(at: baseDir.appendingPathComponent("sce_sys"), withIntermediateDirectories: true)
        try Data("EBOOT_V100".utf8).write(to: baseDir.appendingPathComponent("eboot.bin"))
        try Data("BASE_RES".utf8).write(to: baseDir.appendingPathComponent("resources/data.bin").creatingParent())
        try makeVitaSFO(entries: [
            ("TITLE_ID", "PCSH10079"),
            ("CATEGORY", "gd"),
            ("APP_VER", "01.00"),
            ("CONTENT_ID", "HP0700-PCSH10079_00-DSHACKERSMEMORY1")
        ]).write(to: baseDir.appendingPathComponent("sce_sys/param.sfo"))

        try fm.createDirectory(at: patchDir.appendingPathComponent("sce_sys"), withIntermediateDirectories: true)
        try Data("EBOOT_V105_PATCHED".utf8).write(to: patchDir.appendingPathComponent("eboot.bin"))
        try makeVitaSFO(entries: [
            ("TITLE_ID", "PCSH10079"),
            ("CATEGORY", "gp"),
            ("APP_VER", "01.05"),
            ("CONTENT_ID", "HP0700-PCSH10079_00-DSHACKERSMEMORY1")
        ]).write(to: patchDir.appendingPathComponent("sce_sys/param.sfo"))

        try fm.createDirectory(at: dlcDir.appendingPathComponent("sce_sys"), withIntermediateDirectories: true)
        try Data("DLC_PAYLOAD_01".utf8).write(to: dlcDir.appendingPathComponent("dlc.bin"))
        try makeVitaSFO(entries: [
            ("TITLE_ID", "PCSH10059"),
            ("CATEGORY", "ac"),
            ("CONTENT_ID", "HP0700-PCSH10059_00-DSCSHMDLC0000001")
        ]).write(to: dlcDir.appendingPathComponent("sce_sys/param.sfo"))

        let multiZip = root.appendingPathComponent("Digimon_Mai.zip")
        try zipDirectory(releaseDir, to: multiZip)

        guard let summary = VitaContentInstaller.scanArchive(at: multiZip) else {
            fatalError("Failed to scan multi-content Mai ZIP")
        }
        precondition(summary.specs.count == 3, "Expected 3 SFO specs, got \(summary.specs.count)")
        precondition(summary.preferredBaseApp?.titleID == "PCSH10079", "Preferred base app must be PCSH10079 gd")
        precondition(summary.preferredBaseApp?.appVer == "01.00")

        let vitaFS = root.appendingPathComponent("Vita3K/vita", isDirectory: true)
        let staging = root.appendingPathComponent("Vita3K/imports", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let outcome = VitaContentInstaller.installBaseAppFromArchive(
            archiveURL: multiZip,
            summary: summary,
            stagingDir: staging
        ) { stagedPath in
            let stagedURL = URL(fileURLWithPath: stagedPath, isDirectory: true)
            // Verify staged folder has eboot.bin + sce_sys/param.sfo directly at root (depth 0),
            // which is what Vita3KCore's dir_has_app_content requires!
            precondition(fm.fileExists(atPath: stagedURL.appendingPathComponent("eboot.bin").path))
            precondition(fm.fileExists(atPath: stagedURL.appendingPathComponent("sce_sys/param.sfo").path))
            let dest = vitaFS.appendingPathComponent("ux0/app/PCSH10079", isDirectory: true)
            try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! fm.copyItem(at: stagedURL, to: dest)
            return (0, "installed PCSH10079")
        }
        precondition(outcome.rc == 0 && outcome.detectedTitleID == "PCSH10079")

        // Apply bundled 1.05 update + DLCs in one streaming pass
        try VitaContentInstaller.installBundledExtras(rom: multiZip, titleID: "PCSH10079", vitaFS: vitaFS, stagingDir: staging)

        let installedApp = vitaFS.appendingPathComponent("ux0/app/PCSH10079")
        precondition(MobileLibraryFormat.sfoString("APP_VER", at: installedApp.appendingPathComponent("sce_sys/param.sfo")) == "01.05")
        let patchedEboot = try String(contentsOf: installedApp.appendingPathComponent("eboot.bin"), encoding: .utf8)
        precondition(patchedEboot == "EBOOT_V105_PATCHED")
        let baseResource = try String(contentsOf: installedApp.appendingPathComponent("resources/data.bin"), encoding: .utf8)
        precondition(baseResource == "BASE_RES", "Base game files untouched by patch must remain intact")
        let installedDLC = vitaFS.appendingPathComponent("ux0/addcont/PCSH10059/DSCSHMDLC0000001/dlc.bin")
        let dlcPayload = try String(contentsOf: installedDLC, encoding: .utf8)
        precondition(dlcPayload == "DLC_PAYLOAD_01")

        // 2. Test nested VPK-inside-ZIP support
        let innerVPKRoot = root.appendingPathComponent("InnerApp", isDirectory: true)
        try fm.createDirectory(at: innerVPKRoot.appendingPathComponent("sce_sys"), withIntermediateDirectories: true)
        try Data("HOMEBREW_EBOOT".utf8).write(to: innerVPKRoot.appendingPathComponent("eboot.bin"))
        try makeVitaSFO(entries: [("TITLE_ID", "VITA00001"), ("CATEGORY", "gd"), ("APP_VER", "01.00")])
            .write(to: innerVPKRoot.appendingPathComponent("sce_sys/param.sfo"))
        let wrapperDir = root.appendingPathComponent("Wrapper", isDirectory: true)
        try fm.createDirectory(at: wrapperDir, withIntermediateDirectories: true)
        let innerVPK = wrapperDir.appendingPathComponent("game.vpk")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", innerVPKRoot.path, innerVPK.path]
        try p.run(); p.waitUntilExit()
        let outerZip = root.appendingPathComponent("WrappedVPK.zip")
        try zipDirectory(wrapperDir, to: outerZip)

        guard let nestedSummary = VitaContentInstaller.scanArchive(at: outerZip) else {
            fatalError("Failed to scan nested VPK zip")
        }
        let nestedOutcome = VitaContentInstaller.installBaseAppFromArchive(
            archiveURL: outerZip,
            summary: nestedSummary,
            stagingDir: staging
        ) { stagedPath in
            let stagedURL = URL(fileURLWithPath: stagedPath, isDirectory: true)
            precondition(fm.fileExists(atPath: stagedURL.appendingPathComponent("eboot.bin").path))
            return (0, "installed VITA00001")
        }
        precondition(nestedOutcome.rc == 0 && nestedOutcome.detectedTitleID == "VITA00001")

        print("mobile_psv_archive tests passed")
    }
}

private extension URL {
    func creatingParent() throws -> URL {
        try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
        return self
    }
}
