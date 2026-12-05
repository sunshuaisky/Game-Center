import Foundation

private func makeSFO(entries: [(String, String)]) -> Data {
    let sorted = entries.sorted { $0.0 < $1.0 }
    var keyTable = Data()
    var dataTable = Data()
    var indexEntries = Data()

    for (key, value) in sorted {
        let keyOffset = UInt16(keyTable.count)
        keyTable.append(Data(key.utf8))
        keyTable.append(0)

        var valueBytes = Data(value.utf8)
        valueBytes.append(0)
        let dataLen = UInt32(valueBytes.count)
        while valueBytes.count % 4 != 0 { valueBytes.append(0) }
        let dataMaxLen = UInt32(valueBytes.count)
        let dataOffset = UInt32(dataTable.count)
        dataTable.append(valueBytes)

        func appendLE16(_ v: UInt16) {
            indexEntries.append(UInt8(v & 0xff))
            indexEntries.append(UInt8((v >> 8) & 0xff))
        }
        func appendLE32(_ v: UInt32) {
            for s in [0, 8, 16, 24] { indexEntries.append(UInt8((v >> s) & 0xff)) }
        }
        appendLE16(keyOffset)
        indexEntries.append(contentsOf: [0x04, 0x02]) // UTF-8 null-terminated
        appendLE32(dataLen)
        appendLE32(dataMaxLen)
        appendLE32(dataOffset)
    }

    while keyTable.count % 4 != 0 { keyTable.append(0) }
    let headerSize = 20 + indexEntries.count
    let keyTableStart = UInt32(headerSize)
    let dataTableStart = UInt32(headerSize + keyTable.count)

    var out = Data([0x00, 0x50, 0x53, 0x46, 0x01, 0x01, 0x00, 0x00])
    for v in [keyTableStart, dataTableStart, UInt32(sorted.count)] {
        for s in [0, 8, 16, 24] { out.append(UInt8((v >> s) & 0xff)) }
    }
    out.append(indexEntries)
    out.append(keyTable)
    out.append(dataTable)
    return out
}

private func makeISO(withPS3SFO sfo: Data?) -> Data {
    let sector = 2048
    var image = Data(repeating: 0, count: sector * 22)
    func writeLE32(_ v: UInt32, at offset: Int) {
        for i in 0..<4 { image[offset + i] = UInt8((v >> (8 * i)) & 0xff) }
    }
    func writeDirRecord(at pos: Int, block: UInt32, size: UInt32, isDir: Bool, name: String) -> Int {
        let nameBytes = Array(name.utf8)
        var len = 33 + nameBytes.count
        if len % 2 != 0 { len += 1 }
        image[pos] = UInt8(len)
        writeLE32(block, at: pos + 2)
        writeLE32(size, at: pos + 10)
        image[pos + 25] = isDir ? 0x02 : 0x00
        image[pos + 32] = UInt8(nameBytes.count)
        for (idx, b) in nameBytes.enumerated() { image[pos + 33 + idx] = b }
        return len
    }

    // Block 16: Primary Volume Descriptor
    let pvd = 16 * sector
    image[pvd] = 1
    for (idx, b) in "CD001".utf8.enumerated() { image[pvd + 1 + idx] = b }
    image[pvd + 6] = 1
    image[pvd + 128] = 0x00
    image[pvd + 129] = 0x08 // 2048-byte logical blocks
    _ = writeDirRecord(at: pvd + 156, block: 18, size: UInt32(sector), isDir: true, name: "\0")

    // Block 17: Volume Descriptor Set Terminator
    let term = 17 * sector
    image[term] = 255
    for (idx, b) in "CD001".utf8.enumerated() { image[term + 1 + idx] = b }

    if let sfo {
        // Block 18: Root directory containing PS3_GAME
        _ = writeDirRecord(at: 18 * sector, block: 19, size: UInt32(sector), isDir: true, name: "PS3_GAME")
        // Block 19: PS3_GAME directory containing PARAM.SFO;1
        _ = writeDirRecord(at: 19 * sector, block: 20, size: UInt32(sfo.count), isDir: false, name: "PARAM.SFO;1")
        // Block 20: PARAM.SFO payload
        image.replaceSubrange((20 * sector)..<(20 * sector + sfo.count), with: sfo)
    } else {
        _ = writeDirRecord(at: 18 * sector, block: 19, size: 64, isDir: false, name: "SYSTEM.CNF;1")
    }
    return image
}

private func makePKGHeader(pkgType: UInt32, contentID: String) -> Data {
    var data = Data(repeating: 0, count: 128)
    data[0..<4] = Data([0x7F, 0x50, 0x4B, 0x47])
    data[4] = UInt8((pkgType >> 24) & 0xff)
    data[5] = UInt8((pkgType >> 16) & 0xff)
    data[6] = UInt8((pkgType >> 8) & 0xff)
    data[7] = UInt8(pkgType & 0xff)
    let bytes = Array(contentID.utf8.prefix(36))
    for (idx, b) in bytes.enumerated() { data[0x30 + idx] = b }
    return data
}

@main
enum MobilePS3FormatTests {
    static func main() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("gc-ps3-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let sfo = makeSFO(entries: [("TITLE_ID", "BLUS30443"), ("TITLE", "Demon's Souls")])

        // 1. PS3 ISO vs non-PS3 ISO
        let ps3ISO = tmp.appendingPathComponent("DemonsSouls.iso")
        try makeISO(withPS3SFO: sfo).write(to: ps3ISO)
        assert(MobileLibraryFormat.ps3DiscTitleID(ps3ISO) == "BLUS30443", "Expected BLUS30443 from PS3 ISO")

        let ps2ISO = tmp.appendingPathComponent("PS2Disc.iso")
        try makeISO(withPS3SFO: nil).write(to: ps2ISO)
        assert(MobileLibraryFormat.ps3DiscTitleID(ps2ISO) == nil, "Non-PS3 ISO must return nil")

        // 2. PS3 PKG vs PS Vita PKG
        let ps3PKG = tmp.appendingPathComponent("Game.pkg")
        try makePKGHeader(pkgType: 1, contentID: "UP0001-NPUB30910_00-0000111122223333").write(to: ps3PKG)
        assert(MobileLibraryFormat.ps3PackageTitleID(ps3PKG) == "NPUB30910", "Expected NPUB30910 from PS3 PKG")

        let psvPKG = tmp.appendingPathComponent("VitaGame.pkg")
        try makePKGHeader(pkgType: 2, contentID: "UP0001-PCSE00120_00-0000111122223333").write(to: psvPKG)
        assert(MobileLibraryFormat.ps3PackageTitleID(psvPKG) == nil, "Vita PKG must not match PS3")

        // 3. PS3 Disc Folder & Digital Folder
        let discFolder = tmp.appendingPathComponent("DiscGame", isDirectory: true)
        try fm.createDirectory(at: discFolder.appendingPathComponent("PS3_GAME/USRDIR"), withIntermediateDirectories: true)
        try sfo.write(to: discFolder.appendingPathComponent("PS3_GAME/PARAM.SFO"))
        try Data([0x53, 0x43, 0x45, 0x00]).write(to: discFolder.appendingPathComponent("PS3_GAME/USRDIR/EBOOT.BIN"))
        assert(MobileLibraryFormat.isGameFolder(discFolder, runtime: "rpcs3"), "Disc folder must be recognized")
        assert(MobileLibraryFormat.ps3TitleID(discFolder) == "BLUS30443")

        let digitalFolder = tmp.appendingPathComponent("NPUB30910", isDirectory: true)
        try fm.createDirectory(at: digitalFolder.appendingPathComponent("USRDIR"), withIntermediateDirectories: true)
        let digitalSFO = makeSFO(entries: [("TITLE_ID", "NPUB30910"), ("TITLE", "Digital Title")])
        try digitalSFO.write(to: digitalFolder.appendingPathComponent("PARAM.SFO"))
        try Data([0x53, 0x43, 0x45, 0x00]).write(to: digitalFolder.appendingPathComponent("USRDIR/EBOOT.BIN"))
        assert(MobileLibraryFormat.isGameFolder(digitalFolder, runtime: "rpcs3"), "Digital folder must be recognized")
        assert(MobileLibraryFormat.ps3TitleID(digitalFolder) == "NPUB30910")

        print("mobile_ps3_format tests passed")
    }
}
