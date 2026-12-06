import Foundation

// Minimal MacGameSaveStorage stub for isolated unit testing of SystemFileRestorer.
enum GamePlatform { case ps1, ps2, ps3, psv }
enum MacGameSaveStorage {
    static func iniValue(at url: URL, section: String, key: String) -> String? { nil }
    static func setINI(at url: URL, section: String, key: String, value: String) throws {}
}

@main
enum SystemFirmwareImportTests {
    static func main() throws {
        let fm = FileManager.default
        let fakeHome = fm.temporaryDirectory.appendingPathComponent("gc-fw-test-\(UUID().uuidString)", isDirectory: true)
        let staging = fakeHome.appendingPathComponent("Inputs", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fakeHome) }

        let support = SystemFileRestorer.applicationSupport(home: fakeHome)

        // Initially all 4 targets should be unready in an empty fake home (unless repo build/system-files exists).
        // 1. Test PS1 BIOS import & propagation
        let ps1Bin = staging.appendingPathComponent("SCPH5501.BIN")
        try Data(repeating: 0xAA, count: 512 * 1024).write(to: ps1Bin)
        _ = try SystemFileRestorer.importItems([ps1Bin], for: .ps1, home: fakeHome)
        assert(SystemFileRestorer.status(for: .ps1, support: support).ready, "PS1 should be ready after import")
        assert(fm.fileExists(atPath: support.appendingPathComponent("Game Center/CoreSystem/ps1/scph5501.bin").path),
               "PS1 BIOS must sync to embedded CoreSystem/ps1")

        // 2. Test PS2 BIOS import & propagation (including replacing a pre-existing empty CoreSystem/ps2/pcsx2/bios folder)
        let emptyEmbeddedPS2 = support.appendingPathComponent("Game Center/CoreSystem/ps2/pcsx2/bios", isDirectory: true)
        try fm.createDirectory(at: emptyEmbeddedPS2, withIntermediateDirectories: true)
        let ps2Bin = staging.appendingPathComponent("scph39001.bin")
        let ps2Nvm = staging.appendingPathComponent("scph39001.nvm")
        try Data(repeating: 0xBB, count: 4 * 1024 * 1024).write(to: ps2Bin)
        try Data(repeating: 0xCC, count: 1024).write(to: ps2Nvm)
        _ = try SystemFileRestorer.importItems([ps2Bin, ps2Nvm], for: .ps2, home: fakeHome)
        assert(SystemFileRestorer.status(for: .ps2, support: support).ready, "PS2 should be ready after import")
        assert(fm.fileExists(atPath: emptyEmbeddedPS2.appendingPathComponent("scph39001.bin").path),
               "PS2 BIOS must populate embedded CoreSystem/ps2/pcsx2/bios")

        // 3. Test invalid PUP rejection + valid PS3 PUP staging
        let badPUP = staging.appendingPathComponent("corrupt.pup")
        try Data("NOT_A_PUP".utf8).write(to: badPUP)
        var rejectedInvalidPUP = false
        do {
            _ = try SystemFileRestorer.importItems([badPUP], for: .ps3, home: fakeHome)
        } catch {
            rejectedInvalidPUP = true
        }
        assert(rejectedInvalidPUP, "Invalid PUP header must be rejected")

        var validPUPBytes = Data([0x53, 0x43, 0x45, 0x55, 0x46, 0x00, 0x00, 0x01])
        validPUPBytes.append(Data(repeating: 0, count: 256))
        let ps3PUP = staging.appendingPathComponent("PS3UPDAT.PUP")
        try validPUPBytes.write(to: ps3PUP)
        _ = try SystemFileRestorer.importItems([ps3PUP], for: .ps3, home: fakeHome)
        assert(SystemFileRestorer.status(for: .ps3, support: support).ready, "PS3 should be ready after PUP import")
        assert(fm.fileExists(atPath: SystemFileRestorer.managedFolder(for: .ps3, support: support).appendingPathComponent("PS3UPDAT.PUP").path))

        // 4. Test PS Vita dual PUP import (PSVUPDAT.PUP + PSP2UPDAT.PUP)
        let psvPUP = staging.appendingPathComponent("PSVUPDAT.PUP")
        let psp2PUP = staging.appendingPathComponent("PSP2UPDAT.PUP")
        try validPUPBytes.write(to: psvPUP)
        try validPUPBytes.write(to: psp2PUP)
        _ = try SystemFileRestorer.importItems([psvPUP, psp2PUP], for: .psv, home: fakeHome)
        let psvManaged = SystemFileRestorer.managedFolder(for: .psv, support: support)
        assert(SystemFileRestorer.status(for: .psv, support: support).ready, "PSV should be ready after PUP import")
        assert(fm.fileExists(atPath: psvManaged.appendingPathComponent("PSVUPDAT.PUP").path))
        assert(fm.fileExists(atPath: psvManaged.appendingPathComponent("PSP2UPDAT.PUP").path))

        print("system_firmware_import tests passed")
    }
}
