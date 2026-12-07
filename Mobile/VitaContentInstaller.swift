import Darwin
import Foundation

/// Stream-inspects and extracts PS Vita `.zip` / `.vpk` archives and unpacked multi-folder dumps
/// (including MaiDump / NoNpDRM multi-content archives bundling `<ID>`, `<ID>_patch`, `<ID>_addc`,
/// Finder `__MACOSX` wrappers, and `.zip`-wrapped `.vpk`/`.pkg` packages).
enum VitaContentInstaller {
    struct ArchiveFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct ContentSpec: Sendable {
        let prefix: String
        let sfoData: Data
        let titleID: String
        let category: String
        let appVer: String?
        let contentID: String
        let addcontDir: String
    }

    struct ArchiveSummary: Sendable {
        var specs: [ContentSpec] = []
        var ebootPrefixes: Set<String> = []
        var workBinPrefixes: Set<String> = []
        var nestedPackages: [String] = []

        var preferredBaseApp: ContentSpec? {
            specs.first(where: { !$0.category.contains("gp") && $0.category != "ac" && ebootPrefixes.contains($0.prefix) })
                ?? specs.first(where: { $0.category != "ac" && ebootPrefixes.contains($0.prefix) })
                ?? specs.first(where: { !$0.category.contains("gp") && $0.category != "ac" })
        }
    }

    static func archiveEntryPath(_ entry: OpaquePointer) -> String? {
        let rawPtr = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry)
        guard let rawPtr else { return nil }
        var normalized = String(decoding: Data(bytes: rawPtr, count: strlen(rawPtr)), as: UTF8.self)
            .replacingOccurrences(of: "\\", with: "/")
        while normalized.hasPrefix("./") { normalized.removeFirst(2) }
        while normalized.hasPrefix("/") { normalized.removeFirst() }
        guard !normalized.isEmpty else { return nil }
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: false)
        if parts.contains("__MACOSX") || parts.contains("..") || parts.contains(".") {
            return nil
        }
        if let last = parts.last, last.hasPrefix("._") {
            return nil
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "/")
    }

    static func readEntryData(_ archive: OpaquePointer, maxBytes: Int = 1_048_576) throws -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = chunk.withUnsafeMutableBytes { archive_read_data(archive, $0.baseAddress, $0.count) }
            guard count >= 0, data.count + count <= maxBytes else {
                throw ArchiveFailure("PS Vita 归档元数据无效或超出限制。")
            }
            if count == 0 { break }
            data.append(contentsOf: chunk.prefix(count))
        }
        return data
    }

    static func scanArchive(at url: URL) -> ArchiveSummary? {
        let ext = url.pathExtension.lowercased()
        guard ext == "zip" || ext == "vpk",
              let archive = archive_read_new() else { return nil }
        defer { archive_read_free(archive) }
        guard archive_read_support_format_zip_seekable(archive) == 0,
              archive_read_open_filename(archive, url.path, 65536) == 0 else { return nil }

        var summary = ArchiveSummary()
        var entry: OpaquePointer?
        while true {
            let rc = archive_read_next_header(archive, &entry)
            if rc == 1 { break }
            guard rc >= -20, let entry else { return nil }
            guard archive_entry_filetype(entry) == S_IFREG,
                  let path = archiveEntryPath(entry), !path.isEmpty else { continue }

            let lower = path.lowercased()
            if lower == "eboot.bin" {
                summary.ebootPrefixes.insert("")
            } else if lower.hasSuffix("/eboot.bin") {
                summary.ebootPrefixes.insert(String(path.dropLast("eboot.bin".count)))
            }

            if lower == "sce_sys/package/work.bin" {
                summary.workBinPrefixes.insert("")
            } else if lower.hasSuffix("/sce_sys/package/work.bin") {
                summary.workBinPrefixes.insert(String(path.dropLast("sce_sys/package/work.bin".count)))
            }

            if lower == "sce_sys/param.sfo" || lower.hasSuffix("/sce_sys/param.sfo") {
                let prefix = lower == "sce_sys/param.sfo"
                    ? ""
                    : String(path.dropLast("sce_sys/param.sfo".count))
                guard let sfoData = try? readEntryData(archive),
                      let rawID = MobileLibraryFormat.sfoString("TITLE_ID", data: sfoData)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawID.isEmpty else { continue }
                let category = (MobileLibraryFormat.sfoString("CATEGORY", data: sfoData) ?? "gd")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let appVer = MobileLibraryFormat.sfoString("APP_VER", data: sfoData)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let contentID = (MobileLibraryFormat.sfoString("CONTENT_ID", data: sfoData) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let addcont = (MobileLibraryFormat.sfoString("INSTALL_DIR_ADDCONT", data: sfoData) ?? rawID)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                summary.specs.append(ContentSpec(
                    prefix: prefix,
                    sfoData: sfoData,
                    titleID: rawID,
                    category: category,
                    appVer: appVer,
                    contentID: contentID,
                    addcontDir: addcont.isEmpty ? rawID : addcont
                ))
            } else if lower.hasSuffix(".vpk") || lower.hasSuffix(".pkg") {
                summary.nestedPackages.append(path)
            }
        }
        return summary
    }

    static func extractRoutes(
        from archiveURL: URL,
        routes: [(prefix: String, destination: URL)],
        singleFiles: [(entryPath: String, destinationFile: URL)] = []
    ) throws {
        guard !routes.isEmpty || !singleFiles.isEmpty else { return }
        guard let reader = archive_read_new() else {
            throw ArchiveFailure("无法初始化 PS Vita 归档读取器。")
        }
        defer { archive_read_free(reader) }
        guard archive_read_support_format_zip_seekable(reader) == 0,
              archive_read_open_filename(reader, archiveURL.path, 65536) == 0 else {
            throw ArchiveFailure("无法打开 PS Vita 游戏压缩包。")
        }

        let fm = FileManager.default
        let orderedRoutes: [(prefix: String, destination: URL, rootPrefix: String)] = try routes
            .sorted { $0.prefix.count > $1.prefix.count }
            .map { route in
                try fm.createDirectory(at: route.destination, withIntermediateDirectories: true)
                let resolved = route.destination.resolvingSymlinksInPath().path
                return (route.prefix, route.destination, resolved.hasSuffix("/") ? resolved : resolved + "/")
            }
        let singleMap = Dictionary(uniqueKeysWithValues: singleFiles.map { ($0.entryPath, $0.destinationFile) })

        var entry: OpaquePointer?
        while true {
            let rc = archive_read_next_header(reader, &entry)
            if rc == 1 { break }
            guard rc >= -20, let entry else {
                throw ArchiveFailure("读取 PS Vita 压缩包内容失败。")
            }
            guard archive_entry_filetype(entry) == S_IFREG,
                  let path = archiveEntryPath(entry), !path.isEmpty else { continue }

            if let exactDest = singleMap[path] {
                try fm.createDirectory(at: exactDest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: exactDest.path) { try fm.removeItem(at: exactDest) }
                let fd = Darwin.open(exactDest.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                guard fd >= 0 else { throw POSIXError(.EIO) }
                let extracted = archive_read_data_into_fd(reader, fd)
                let closed = Darwin.close(fd)
                guard extracted == 0, closed == 0 else {
                    throw ArchiveFailure("提取内嵌 PS Vita 安装包失败。")
                }
                continue
            }

            guard let matched = orderedRoutes.first(where: { $0.prefix.isEmpty || path.hasPrefix($0.prefix) }) else {
                continue
            }
            let relPath = String(path.dropFirst(matched.prefix.count))
            guard !relPath.isEmpty else { continue }
            let outFile = matched.destination.appendingPathComponent(relPath)
            let outParent = outFile.deletingLastPathComponent()
            try fm.createDirectory(at: outParent, withIntermediateDirectories: true)
            let resolvedOutPath = outParent.resolvingSymlinksInPath().appendingPathComponent(outFile.lastPathComponent).path
            guard resolvedOutPath.hasPrefix(matched.rootPrefix) else {
                throw ArchiveFailure("PS Vita 压缩包路径越界无效。")
            }
            if fm.fileExists(atPath: outFile.path) { try fm.removeItem(at: outFile) }
            let fd = Darwin.open(outFile.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            let extracted = archive_read_data_into_fd(reader, fd)
            let closed = Darwin.close(fd)
            guard extracted == 0, closed == 0 else {
                throw ArchiveFailure("解压 PS Vita 游戏数据失败，请检查存储空间。")
            }
        }
    }

    static func dlcSubdirectoryName(contentID: String, fallbackPrefix: String) -> String {
        if contentID.count > 20 {
            let sub = String(contentID.dropFirst(20))
            if !sub.isEmpty, !sub.contains("/"), !sub.contains("..") {
                return sub
            }
        }
        let trimmed = fallbackPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let last = trimmed.split(separator: "/").last, !last.isEmpty {
            return String(last)
        }
        return contentID.isEmpty ? "DLC" : contentID
    }

    static func findBaseAppSFO(in url: URL) -> URL? {
        let fm = FileManager.default
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }

        func isBaseAppDirectory(_ dir: URL) -> Bool {
            let sfo = dir.appendingPathComponent("sce_sys/param.sfo")
            guard fm.fileExists(atPath: sfo.path) else { return false }
            let cat = (MobileLibraryFormat.sfoString("CATEGORY", at: sfo) ?? "gd").lowercased()
            return !cat.contains("gp") && cat != "ac"
        }

        if isBaseAppDirectory(url) {
            return url.appendingPathComponent("sce_sys/param.sfo")
        }

        var queue: [(URL, Int)] = [(url, 0)]
        var fallbackSFO: URL?
        while !queue.isEmpty {
            let (current, depth) = queue.removeFirst()
            guard depth < 3,
                  let items = try? fm.contentsOfDirectory(
                      at: current,
                      includingPropertiesForKeys: [.isDirectoryKey],
                      options: [.skipsHiddenFiles]
                  ) else { continue }
            let subdirs = items
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for sub in subdirs {
                let sfo = sub.appendingPathComponent("sce_sys/param.sfo")
                if fm.fileExists(atPath: sfo.path) {
                    if isBaseAppDirectory(sub) && fm.fileExists(atPath: sub.appendingPathComponent("eboot.bin").path) {
                        return sfo
                    }
                    if isBaseAppDirectory(sub) && fallbackSFO == nil {
                        fallbackSFO = sfo
                    }
                } else {
                    queue.append((sub, depth + 1))
                }
            }
        }
        return fallbackSFO
    }

    static func copyOverlayTree(from source: URL, into destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for item in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let dst = destination.appendingPathComponent(item.lastPathComponent, isDirectory: isDir)
            if isDir {
                try copyOverlayTree(from: item, into: dst)
            } else {
                if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                try fm.copyItem(at: item, to: dst)
            }
        }
    }

    static func applyUpdateDirectory(
        patchDir: URL,
        patchSFOData: Data,
        hasWorkBin: Bool,
        titleID: String,
        vitaFS: URL,
        stagingDir: URL? = nil,
        reinstallEncrypted: ((String) -> (Int32, String))? = nil
    ) throws {
        let fm = FileManager.default
        let appRoot = vitaFS.appendingPathComponent("ux0/app", isDirectory: true)
        let installed = appRoot.appendingPathComponent(titleID, isDirectory: true)
        let currentSFO = installed.appendingPathComponent("sce_sys/param.sfo")
        guard fm.fileExists(atPath: currentSFO.path) else { return }

        if let patchVer = MobileLibraryFormat.sfoString("APP_VER", data: patchSFOData),
           let curVer = MobileLibraryFormat.sfoString("APP_VER", at: currentSFO),
           patchVer.compare(curVer, options: .numeric) != .orderedDescending {
            return
        }

        let patchHasPFS = fm.fileExists(atPath: patchDir.appendingPathComponent("sce_pfs/files.db").path)
        let patchWorkBin = patchDir.appendingPathComponent("sce_sys/package/work.bin")
        let needsNoNpDRMDecrypt = (hasWorkBin || patchHasPFS)
            && fm.fileExists(atPath: patchDir.appendingPathComponent("eboot.bin").path)

        if needsNoNpDRMDecrypt, let reinstallEncrypted {
            if !fm.fileExists(atPath: patchWorkBin.path) {
                let contentID = MobileLibraryFormat.sfoString("CONTENT_ID", data: patchSFOData)
                    ?? MobileLibraryFormat.sfoString("CONTENT_ID", at: currentSFO) ?? ""
                let candidates = [
                    vitaFS.appendingPathComponent("ux0/license/\(titleID)/\(contentID).rif"),
                    installed.appendingPathComponent("sce_sys/package/work.bin"),
                ]
                if let existingLic = candidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                    try fm.createDirectory(at: patchWorkBin.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: existingLic, to: patchWorkBin)
                }
            }
            if fm.fileExists(atPath: patchWorkBin.path) {
                let work = appRoot.deletingLastPathComponent().appendingPathComponent("gc-update-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: work, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: work) }

                let merged = work.appendingPathComponent(titleID, isDirectory: true)
                if clonefile(installed.path, merged.path, 0) != 0 {
                    try fm.copyItem(at: installed, to: merged)
                }
                let (rc, report) = reinstallEncrypted(patchDir.path)
                guard rc == 0 else {
                    throw ArchiveFailure("安装 PS Vita 加密游戏更新失败（错误码 \(rc)）：\(report)")
                }
                do {
                    try copyOverlayTree(from: installed, into: merged)
                    guard renameatx_np(AT_FDCWD, installed.path, AT_FDCWD, merged.path, UInt32(RENAME_SWAP)) == 0 else {
                        throw ArchiveFailure("无法完成 PS Vita 游戏更新替换。")
                    }
                } catch {
                    _ = renameatx_np(AT_FDCWD, installed.path, AT_FDCWD, merged.path, UInt32(RENAME_SWAP))
                    throw error
                }
                return
            }
        }
        _ = stagingDir

        let work = appRoot.deletingLastPathComponent().appendingPathComponent("gc-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let updated = work.appendingPathComponent(titleID, isDirectory: true)
        if clonefile(installed.path, updated.path, 0) != 0 {
            try fm.copyItem(at: installed, to: updated)
        }
        try copyOverlayTree(from: patchDir, into: updated)
        guard renameatx_np(AT_FDCWD, installed.path, AT_FDCWD, updated.path, UInt32(RENAME_SWAP)) == 0 else {
            throw ArchiveFailure("无法完成 PS Vita 游戏更新替换。")
        }
    }

    static func installBundledExtras(
        rom: URL,
        titleID: String,
        vitaFS: URL,
        stagingDir: URL? = nil,
        reinstallEncrypted: ((String) -> (Int32, String))? = nil
    ) throws {
        let fm = FileManager.default
        let installedSFO = vitaFS.appendingPathComponent("ux0/app/\(titleID)/sce_sys/param.sfo")
        guard fm.fileExists(atPath: installedSFO.path) else { return }
        let currentVer = MobileLibraryFormat.sfoString("APP_VER", at: installedSFO)
        let addcontBase = vitaFS.appendingPathComponent("ux0/addcont", isDirectory: true)

        if let summary = scanArchive(at: rom) {
            let patches = summary.specs.filter { spec in
                guard spec.titleID == titleID, spec.category.contains("gp") else { return false }
                if let newVer = spec.appVer, let curVer = currentVer {
                    return newVer.compare(curVer, options: .numeric) == .orderedDescending
                }
                return currentVer == nil
            }
            let pendingDLCs: [(spec: ContentSpec, dest: URL)] = summary.specs.compactMap { spec in
                guard spec.category == "ac" else { return nil }
                let subID = dlcSubdirectoryName(contentID: spec.contentID, fallbackPrefix: spec.prefix)
                let dest = addcontBase
                    .appendingPathComponent(spec.addcontDir, isDirectory: true)
                    .appendingPathComponent(subID, isDirectory: true)
                guard !fm.fileExists(atPath: dest.appendingPathComponent("sce_sys/param.sfo").path) else { return nil }
                return (spec, dest)
            }
            guard !patches.isEmpty || !pendingDLCs.isEmpty else { return }

            let work = vitaFS.appendingPathComponent("ux0/.gc-extras-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: work) }

            var routes: [(prefix: String, destination: URL)] = []
            var patchStages: [(spec: ContentSpec, dir: URL)] = []
            for (idx, patch) in patches.enumerated() {
                let dir = work.appendingPathComponent("patch-\(idx)", isDirectory: true)
                routes.append((patch.prefix, dir))
                patchStages.append((patch, dir))
            }
            var dlcStages: [(stage: URL, finalDest: URL)] = []
            for (idx, dlc) in pendingDLCs.enumerated() {
                let dir = work.appendingPathComponent("dlc-\(idx)", isDirectory: true)
                routes.append((dlc.spec.prefix, dir))
                dlcStages.append((dir, dlc.dest))
            }

            try extractRoutes(from: rom, routes: routes)

            for (patch, stageDir) in patchStages {
                try applyUpdateDirectory(
                    patchDir: stageDir,
                    patchSFOData: patch.sfoData,
                    hasWorkBin: summary.workBinPrefixes.contains(patch.prefix),
                    titleID: titleID,
                    vitaFS: vitaFS,
                    stagingDir: stagingDir,
                    reinstallEncrypted: reinstallEncrypted
                )
            }
            for (stageDir, finalDest) in dlcStages where fm.fileExists(atPath: stageDir.appendingPathComponent("sce_sys/param.sfo").path) {
                try fm.createDirectory(at: finalDest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: finalDest.path) { try fm.removeItem(at: finalDest) }
                try fm.moveItem(at: stageDir, to: finalDest)
            }
            return
        }

        // Unpacked directory support: inspect sibling `<TITLE_ID>_patch` and `<TITLE_ID>_addc` folders if present.
        guard let baseSFO = findBaseAppSFO(in: rom) else { return }
        let baseAppDir = baseSFO.deletingLastPathComponent().deletingLastPathComponent()
        let parentDir = baseAppDir.deletingLastPathComponent()
        guard let siblings = try? fm.contentsOfDirectory(at: parentDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return
        }
        for sibling in siblings where sibling.standardizedFileURL != baseAppDir.standardizedFileURL {
            guard (try? sibling.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let sfo = sibling.appendingPathComponent("sce_sys/param.sfo")
            if let sfoData = try? Data(contentsOf: sfo),
               let sfoID = MobileLibraryFormat.sfoString("TITLE_ID", data: sfoData)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                let cat = (MobileLibraryFormat.sfoString("CATEGORY", data: sfoData) ?? "").lowercased()
                if cat.contains("gp"), sfoID == titleID {
                    let hasWork = fm.fileExists(atPath: sibling.appendingPathComponent("sce_sys/package/work.bin").path)
                    try applyUpdateDirectory(
                        patchDir: sibling,
                        patchSFOData: sfoData,
                        hasWorkBin: hasWork,
                        titleID: titleID,
                        vitaFS: vitaFS,
                        stagingDir: stagingDir,
                        reinstallEncrypted: reinstallEncrypted
                    )
                } else if cat == "ac" {
                    let addcontDir = MobileLibraryFormat.sfoString("INSTALL_DIR_ADDCONT", data: sfoData) ?? sfoID
                    let contentID = MobileLibraryFormat.sfoString("CONTENT_ID", data: sfoData) ?? ""
                    let subID = dlcSubdirectoryName(contentID: contentID, fallbackPrefix: sibling.lastPathComponent)
                    let dest = addcontBase.appendingPathComponent(addcontDir, isDirectory: true).appendingPathComponent(subID, isDirectory: true)
                    if !fm.fileExists(atPath: dest.appendingPathComponent("sce_sys/param.sfo").path) {
                        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.copyItem(at: sibling, to: dest)
                    }
                }
            } else if sibling.lastPathComponent.lowercased().hasSuffix("_addc"),
                      let dlcFolders = try? fm.contentsOfDirectory(at: sibling, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for dlcFolder in dlcFolders {
                    let dlcSFO = dlcFolder.appendingPathComponent("sce_sys/param.sfo")
                    guard let sfoData = try? Data(contentsOf: dlcSFO),
                          (MobileLibraryFormat.sfoString("CATEGORY", data: sfoData) ?? "").lowercased() == "ac",
                          let sfoID = MobileLibraryFormat.sfoString("TITLE_ID", data: sfoData) else { continue }
                    let addcontDir = MobileLibraryFormat.sfoString("INSTALL_DIR_ADDCONT", data: sfoData) ?? sfoID
                    let contentID = MobileLibraryFormat.sfoString("CONTENT_ID", data: sfoData) ?? ""
                    let subID = dlcSubdirectoryName(contentID: contentID, fallbackPrefix: dlcFolder.lastPathComponent)
                    let dest = addcontBase.appendingPathComponent(addcontDir, isDirectory: true).appendingPathComponent(subID, isDirectory: true)
                    if !fm.fileExists(atPath: dest.appendingPathComponent("sce_sys/param.sfo").path) {
                        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.copyItem(at: dlcFolder, to: dest)
                    }
                }
            }
        }
    }

    static func installBaseAppFromArchive(
        archiveURL: URL,
        summary: ArchiveSummary,
        stagingDir: URL,
        installStaged: (String) -> (Int32, String),
        depth: Int = 0
    ) -> (rc: Int32, report: String, detectedTitleID: String?) {
        if let baseSpec = summary.preferredBaseApp {
            let stageAppDir = stagingDir.appendingPathComponent("gc-app-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: stageAppDir) }
            do {
                try extractRoutes(from: archiveURL, routes: [(baseSpec.prefix, stageAppDir)])
            } catch {
                return (-3, error.localizedDescription, nil)
            }
            let (rc, report) = installStaged(stageAppDir.path)
            return (rc, report, baseSpec.titleID)
        }

        if depth == 0, let nested = summary.nestedPackages.first {
            let ext = URL(fileURLWithPath: nested).pathExtension.lowercased()
            let nestedStage = stagingDir.appendingPathComponent("gc-nested-\(UUID().uuidString).\(ext)")
            defer { try? FileManager.default.removeItem(at: nestedStage) }
            do {
                try extractRoutes(from: archiveURL, routes: [], singleFiles: [(nested, nestedStage)])
            } catch {
                return (-3, error.localizedDescription, nil)
            }
            if ext == "zip" || ext == "vpk", let innerSummary = scanArchive(at: nestedStage) {
                return installBaseAppFromArchive(
                    archiveURL: nestedStage,
                    summary: innerSummary,
                    stagingDir: stagingDir,
                    installStaged: installStaged,
                    depth: 1
                )
            }
            let (rc, report) = installStaged(nestedStage.path)
            return (rc, report, nil)
        }

        let staged = stagingDir.appendingPathComponent("gc-\(UUID().uuidString)-\(archiveURL.lastPathComponent)")
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: archiveURL, to: staged)
        } catch {
            return (-3, error.localizedDescription, nil)
        }
        let (rc, report) = installStaged(staged.path)
        return (rc, report, nil)
    }
}
