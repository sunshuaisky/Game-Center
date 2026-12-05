import Foundation

enum MobileLibraryFormat {
    struct Platform: Codable, Identifiable {
        let id: String
        let folder: String
        let name: String
        let extensions: [String]
        let module: String
        let source: URL
        var runtimeNote: String? = nil
        var runtime: String? = nil
    }

    struct SwitchEntry: Codable, Identifiable {
        let id: String
        let title: String
        let titleID: String?
    }

    enum Engine: String, Codable, CaseIterable, Identifiable {
        case s2arm = "S2Arm"
        case nxnative = "NXNative"
        var id: String { rawValue }
    }

    struct SwitchBuild: Codable {
        var schema = 1
        let titleID: String
        let title: String
        let engine: Engine

        var executable: String {
            switch engine {
            case .s2arm: "S2AImages-\(titleID).dylib"
            case .nxnative: "DmGame\(titleID).framework"
            }
        }

        var image: String { engine == .s2arm ? "game.img" : "romfs.img" }
    }

    static let library = "GameLibrary"
    static let catalog = "catalog.json"

    static func sfoString(_ key: String, at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return sfoString(key, data: data)
    }

    static func sfoString(_ key: String, data: Data) -> String? {
        guard data.count >= 20, data.count <= 1_048_576,
              Array(data.prefix(4)) == [0, 80, 83, 70] else { return nil }
        func number(_ offset: Int, _ count: Int) -> Int {
            guard offset >= 0, offset + count <= data.count else { return -1 }
            return (0..<count).reduce(0) { $0 | Int(data[offset + $1]) << ($1 * 8) }
        }
        let keys = number(8, 4), values = number(12, 4), count = number(16, 4)
        guard count >= 0, count <= (data.count - 20) / 16 else { return nil }
        for entry in 0..<count {
            let index = 20 + entry * 16
            let start = keys + number(index, 2)
            guard start >= 0, start < data.count, let end = data[start...].firstIndex(of: 0),
                  String(data: data[start..<end], encoding: .utf8) == key else { continue }
            let offset = values + number(index + 12, 4), length = number(index + 4, 4)
            guard offset >= 0, length >= 0, offset <= data.count, length <= data.count - offset else { return nil }
            return String(data: data[offset..<(offset + length)].prefix { $0 != 0 }, encoding: .utf8)
        }
        return nil
    }

    /// Reads only the ISO-9660 primary volume descriptor, PS3_GAME directory, and PARAM.SFO
    /// so multi-gigabyte PS3 disc images are identified without mapping the image into RAM.
    static func ps3DiscTitleID(_ url: URL) -> String? {
        guard url.pathExtension.lowercased() == "iso",
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        let sector = 2048
        func read(_ block: UInt32, _ size: Int) -> [UInt8]? {
            guard size > 0, size <= 1_048_576,
                  (try? file.seek(toOffset: UInt64(block) * UInt64(sector))) != nil,
                  let data = try? file.read(upToCount: size), data.count == size else { return nil }
            return Array(data)
        }
        func extent(_ bytes: [UInt8], at offset: Int) -> (UInt32, Int) {
            func le32(_ start: Int) -> UInt32 {
                (0..<4).reduce(0) { $0 | UInt32(bytes[start + $1]) << (8 * $1) }
            }
            return (le32(offset + 2), Int(le32(offset + 10)))
        }
        var root: (UInt32, Int)?
        for block in 16..<32 {
            guard let descriptor = read(UInt32(block), sector),
                  descriptor[1..<6].elementsEqual("CD001".utf8) else { return nil }
            if descriptor[0] == 255 { break }
            if descriptor[0] == 1 {
                guard descriptor[128] == 0, descriptor[129] == 8, descriptor[156] >= 34 else { return nil }
                root = extent(descriptor, at: 156)
                break
            }
        }
        guard var record = root else { return nil }
        for component in ["PS3_GAME", "PARAM.SFO"] {
            guard let directory = read(record.0, record.1) else { return nil }
            var offset = 0
            var child: (UInt32, Int)?
            while offset < directory.count {
                let length = Int(directory[offset])
                if length == 0 {
                    offset += sector - (offset % sector)
                    continue
                }
                guard length >= 34, length <= directory.count - offset else { return nil }
                let n = Int(directory[offset + 32])
                guard n > 0, n <= length - 33 else { return nil }
                let name = String(decoding: directory[offset + 33..<offset + 33 + n], as: UTF8.self).uppercased()
                if name == component || name == component + ";1" {
                    child = extent(directory, at: offset)
                    break
                }
                offset += length
            }
            guard let child else { return nil }
            record = child
        }
        guard let bytes = read(record.0, record.1) else { return nil }
        return sfoString("TITLE_ID", data: Data(bytes))?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    /// Inspects the 96-byte PKG header to distinguish PS3 packages (pkg_platform == 1)
    /// from PS Vita packages (pkg_platform == 2) and extract the 9-character Title ID.
    static func ps3PackageTitleID(_ url: URL) -> String? {
        guard url.pathExtension.lowercased() == "pkg",
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 96), header.count >= 84 else { return nil }
        let bytes = Array(header)
        guard bytes[0..<4].elementsEqual([0x7F, 0x50, 0x4B, 0x47]) else { return nil }
        let pkgType = (UInt32(bytes[4]) << 24) | (UInt32(bytes[5]) << 16) | (UInt32(bytes[6]) << 8) | UInt32(bytes[7])
        // PS3 retail/debug packages carry pkg_type == 1 (Vita uses 2).
        guard pkgType == 1 else { return nil }
        let contentBytes = bytes[0x30..<0x54].prefix { $0 != 0 }
        let contentID = String(decoding: contentBytes, as: UTF8.self)
        // Standard ContentID format: XXYYYY-TTTTNNNNN_00-XXXXXXXXXXXXXXXX
        let parts = contentID.split(separator: "-")
        if parts.count >= 2, let titlePart = parts[1].split(separator: "_").first, titlePart.count == 9 {
            return String(titlePart).uppercased()
        }
        return contentID.isEmpty ? "PS3PKG" : contentID.uppercased()
    }

    static func ps3FolderMetadata(_ url: URL) -> URL? {
        let fm = FileManager.default
        let discRoot = url.appendingPathComponent("PS3_GAME", isDirectory: true)
        let discSFO = discRoot.appendingPathComponent("PARAM.SFO")
        if fm.fileExists(atPath: discSFO.path),
           fm.fileExists(atPath: discRoot.appendingPathComponent("USRDIR/EBOOT.BIN").path) {
            return discSFO
        }
        let digitalSFO = url.appendingPathComponent("PARAM.SFO")
        if fm.fileExists(atPath: digitalSFO.path),
           fm.fileExists(atPath: url.appendingPathComponent("USRDIR/EBOOT.BIN").path)
            || fm.fileExists(atPath: url.appendingPathComponent("EBOOT.BIN").path)
            || fm.fileExists(atPath: url.appendingPathComponent("USRDIR/ISO.BIN.EDAT").path) {
            return digitalSFO
        }
        return nil
    }

    static func ps3TitleID(_ url: URL) -> String? {
        if let sfo = ps3FolderMetadata(url),
           let id = sfoString("TITLE_ID", at: sfo)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty {
            return id.uppercased()
        }
        if let id = ps3DiscTitleID(url), !id.isEmpty {
            return id
        }
        if let id = ps3PackageTitleID(url), id != "PS3PKG" {
            return id
        }
        return nil
    }

    static func isVitaGameFolder(_ url: URL) -> Bool {
        let sfo = url.appendingPathComponent("sce_sys/param.sfo")
        guard FileManager.default.fileExists(atPath: sfo.path) else { return false }
        return !["gp", "ac"].contains(sfoString("CATEGORY", at: sfo) ?? "")
    }

    private static let cueFileRegex = try! NSRegularExpression(pattern: #"(?im)^\s*FILE\s+(?:"([^"]+)"|(\S+))\s+\S+"#)

    /// Disc descriptors and playlists own their referenced files in the library.
    static func playableEntries(_ urls: [URL]) -> [URL] {
        let paths = Set(urls.map { $0.standardizedFileURL.path })
        var referenced = Set<String>()
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == "ccd" {
                let image = url.deletingPathExtension().appendingPathExtension("img")
                if paths.contains(image.standardizedFileURL.path) { referenced.insert(image.standardizedFileURL.path) }
                continue
            }
            guard ["cue", "m3u"].contains(ext),
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let names: [String]
            if ext == "cue" {
                let ns = text as NSString
                names = cueFileRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
                    let range = match.range(at: match.range(at: 1).location == NSNotFound ? 2 : 1)
                    return ns.substring(with: range)
                }
            } else {
                names = text.components(separatedBy: .newlines).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\u{FEFF}", with: "")
                }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
            }
            for name in names {
                let path = url.deletingLastPathComponent().appendingPathComponent(name).standardizedFileURL.path
                if path != url.standardizedFileURL.path, paths.contains(path) { referenced.insert(path) }
            }
        }
        return urls.filter { !referenced.contains($0.standardizedFileURL.path) }
    }

    static func isGameFolder(_ url: URL, runtime: String?) -> Bool {
        let fm = FileManager.default
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
        switch runtime {
        case "rpcs3":
            return ps3FolderMetadata(url) != nil
        case "cemu":
            if let tmd = try? Data(contentsOf: url.appendingPathComponent("title.tmd")), tmd.count >= 4 {
                let signature = tmd.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                let offsets: [UInt32: Int] = [0x10000: 0x240, 0x10001: 0x140, 0x10002: 0x80,
                                             0x10003: 0x240, 0x10004: 0x140, 0x10005: 0x80]
                if let offset = offsets[signature].map({ $0 + 0x4c }), offset + 8 <= tmd.count {
                    let type = tmd[offset..<(offset + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                    return type != 0x0005000e && type != 0x0005000c
                }
                return true
            }
            let code = url.appendingPathComponent("code", isDirectory: true)
            return ((try? fm.contentsOfDirectory(at: code, includingPropertiesForKeys: nil)) ?? [])
                .contains { $0.pathExtension.lowercased() == "rpx" }
        case "vita3k":
            return isVitaGameFolder(url)
        default: return false
        }
    }

    static func isTitleID(_ value: String) -> Bool {
        value.utf8.count == 16 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
    }

    static func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
}
