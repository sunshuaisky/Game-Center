import Foundation

public enum GameSaveLayout {
    public static func platform(_ id: String) -> String {
        ["threeDS": "3ds", "famicom": "nes", "superFamicom": "snes", "megaDrive": "md", "switchConsole": "switch", "macOS": "mac"][id] ?? id.lowercased()
    }
    public static func folder(root: URL, platform id: String, game: String? = nil) -> URL {
        let base = root.appendingPathComponent("save/" + platform(id), isDirectory: true)
        return game.map { base.appendingPathComponent($0, isDirectory: true) } ?? base
    }
    public static func root(besidePlatformDirectory directory: URL) -> URL {
        directory.lastPathComponent.lowercased() == "switch" ? directory.deletingLastPathComponent() : directory
    }

    /// Repair prior migrations too: moving a shader cache into a save backup
    /// still leaves non-save data in `save`. Preserve it in the system cache.
    public static func evacuateSwitchCaches(saveRoot: URL, cache: URL) throws {
        let fm = FileManager.default
        guard let items = fm.enumerator(at: saveRoot, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return }
        var found: [URL] = []
        for case let item as URL in items {
            if try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { items.skipDescendants(); continue }
            if ["pso_archive", "pso_user.tsv"].contains(item.lastPathComponent) {
                found.append(item); items.skipDescendants()
            }
        }
        for source in found {
            let target = cache.appendingPathComponent("Recovered/" + UUID().uuidString + "/" + source.lastPathComponent)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: source, to: target)
        }
    }

    /// Cleans up legacy embedded-core runtime wrappers (`3ds/{Azahar,Citra}`, `psp/PSP`, `wii/User`)
    /// that earlier builds placed directly inside `save/`, removing internal relative symlinks
    /// (`sdmc`, `nand`, `SAVEDATA`, `GC`, `Wii`) while preserving canonical save data and evacuating
    /// non-save caches (`shaders`, `sysdata`, `Cache`) out of `save/`. External symlinks are untouched
    /// so `CloudSaveDirectorySync` continues rejecting unsafe external links.
    @discardableResult
    public static func repairEmbeddedCoreSaveFolders(saveRoot: URL, cache: URL) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: saveRoot.path) else { return false }
        let resolvedRoot = saveRoot.resolvingSymlinksInPath().standardizedFileURL.path
        var modified = false

        func isSymbolicLink(_ url: URL) -> Bool {
            (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
                || (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
        }

        func isInternalSaveSymlink(_ url: URL) -> Bool {
            guard let rawDest = try? fm.destinationOfSymbolicLink(atPath: url.path) else { return false }
            let targetURL = rawDest.hasPrefix("/")
                ? URL(fileURLWithPath: rawDest)
                : url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(rawDest)
            let normalized = targetURL.standardizedFileURL.resolvingSymlinksInPath().path
            return normalized == resolvedRoot || normalized.hasPrefix(resolvedRoot + "/")
        }

        func evacuateToCache(_ item: URL, label: String) throws {
            if item.lastPathComponent == ".DS_Store" {
                try? fm.removeItem(at: item)
                modified = true
                return
            }
            let dst = cache.appendingPathComponent("Recovered/\(UUID().uuidString)/\(label)/\(item.lastPathComponent)")
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: item, to: dst)
            modified = true
        }

        func removeIfEmpty(_ dir: URL) {
            guard !isSymbolicLink(dir),
                  let remaining = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            let meaningful = remaining.filter { $0.lastPathComponent != ".DS_Store" }
            if meaningful.isEmpty {
                try? fm.removeItem(at: dir)
                modified = true
            }
        }

        // 1. 3DS: `save/3ds/{Azahar,Citra}/{sdmc,nand}` & `save/3ds/sysdata`
        let threeDSRoot = saveRoot.appendingPathComponent("3ds", isDirectory: true)
        if !isSymbolicLink(threeDSRoot), fm.fileExists(atPath: threeDSRoot.path) {
            let iosBIOS3DS = saveRoot.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("BIOS/3ds", isDirectory: true)
            let iosBIOSParent = iosBIOS3DS.deletingLastPathComponent()
            func preserve3DSKeysIfNeeded(from sysdataDir: URL) {
                let keyFile = sysdataDir.appendingPathComponent("aes_keys.txt")
                guard !isSymbolicLink(keyFile), fm.fileExists(atPath: keyFile.path),
                      fm.fileExists(atPath: iosBIOSParent.path) else { return }
                let dst = iosBIOS3DS.appendingPathComponent("aes_keys.txt")
                if !fm.fileExists(atPath: dst.path) {
                    try? fm.createDirectory(at: iosBIOS3DS, withIntermediateDirectories: true)
                    try? fm.copyItem(at: keyFile, to: dst)
                }
            }

            let rootSysdata = threeDSRoot.appendingPathComponent("sysdata", isDirectory: true)
            if !isSymbolicLink(rootSysdata), fm.fileExists(atPath: rootSysdata.path) {
                preserve3DSKeysIfNeeded(from: rootSysdata)
                try evacuateToCache(rootSysdata, label: "3ds")
            }

            for flavor in ["Azahar", "Citra"] {
                let wrapper = threeDSRoot.appendingPathComponent(flavor, isDirectory: true)
                guard !isSymbolicLink(wrapper), fm.fileExists(atPath: wrapper.path) else { continue }
                for sub in ["sdmc", "nand"] {
                    let canonicalSub = threeDSRoot.appendingPathComponent(sub, isDirectory: true)
                    try fm.createDirectory(at: canonicalSub, withIntermediateDirectories: true)
                    let item = wrapper.appendingPathComponent(sub, isDirectory: true)
                    if isInternalSaveSymlink(item) {
                        try fm.removeItem(at: item)
                        modified = true
                    } else if !isSymbolicLink(item), fm.fileExists(atPath: item.path) {
                        try merge(item, into: canonicalSub)
                        try fm.removeItem(at: item)
                        modified = true
                    }
                }
                let flavorSysdata = wrapper.appendingPathComponent("sysdata", isDirectory: true)
                if !isSymbolicLink(flavorSysdata), fm.fileExists(atPath: flavorSysdata.path) {
                    preserve3DSKeysIfNeeded(from: flavorSysdata)
                }
                for child in (try? fm.contentsOfDirectory(at: wrapper, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? [] {
                    guard !isSymbolicLink(child) else { continue }
                    try evacuateToCache(child, label: "3ds-\(flavor)")
                }
                removeIfEmpty(wrapper)
            }
        }

        // 2. PSP: `save/psp/PSP/SAVEDATA` internal alias created by earlier macOS embedded bridge
        let pspWrapper = saveRoot.appendingPathComponent("psp/PSP", isDirectory: true)
        if !isSymbolicLink(pspWrapper), fm.fileExists(atPath: pspWrapper.path) {
            let nestedSave = pspWrapper.appendingPathComponent("SAVEDATA", isDirectory: true)
            if isInternalSaveSymlink(nestedSave) {
                try fm.removeItem(at: nestedSave)
                modified = true
                removeIfEmpty(pspWrapper)
            }
        }

        // 3. Wii: `save/wii/User/{GC,Wii}` internal aliases & Dolphin runtime caches
        let wiiUser = saveRoot.appendingPathComponent("wii/User", isDirectory: true)
        if !isSymbolicLink(wiiUser), fm.fileExists(atPath: wiiUser.path) {
            for sub in ["GC", "Wii"] {
                let item = wiiUser.appendingPathComponent(sub, isDirectory: true)
                if isInternalSaveSymlink(item) {
                    try fm.removeItem(at: item)
                    modified = true
                }
            }
            let nonSaveNames: Set<String> = ["Cache", "Shaders", "Logs", "Config", "GameSettings", "Load", "ResourcePacks", "ScreenShots", "Dump", ".DS_Store"]
            for child in (try? fm.contentsOfDirectory(at: wiiUser, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? [] {
                if !isSymbolicLink(child) && nonSaveNames.contains(child.lastPathComponent) {
                    try evacuateToCache(child, label: "wii-User")
                }
            }
            removeIfEmpty(wiiUser)
        }

        return modified
    }

    /// Keep the engine interchange folder unambiguous. NXNative's default
    /// shader cache used to live beside DM_SAVE and made S2Arm import the wrapper
    /// itself as account data. Retain those artifacts outside the save tree.
    public static func prepareSwitchFolder(_ folder: URL, cache: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let artifacts = ["pso_archive", "pso_user.tsv", "save.work", "save.new", "save_device.work", "save_device.new", ".DS_Store"]
        for name in artifacts {
            let source = folder.appendingPathComponent(name)
            guard fm.fileExists(atPath: source.path) else { continue }
            let target = cache.appendingPathComponent("Recovered/" + UUID().uuidString + "/" + name)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: source, to: target)
        }
        // Repair the previously mis-imported wrapper without discarding either
        // version. A user marker plus nested account save identifies this bug;
        // a game directory merely named "save" is not sufficient evidence.
        let account = folder.appendingPathComponent("save")
        if fm.fileExists(atPath: account.appendingPathComponent("user").path),
           fm.fileExists(atPath: account.appendingPathComponent("save").path) {
            for name in artifacts {
                let source = account.appendingPathComponent(name)
                if fm.fileExists(atPath: source.path) {
                    let target = cache.appendingPathComponent("Recovered/" + UUID().uuidString + "/" + name)
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: source, to: target)
                }
            }
            let backup = folder.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("MigrationBackups/" + UUID().uuidString + "/nested-switch-save")
            try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: folder, to: backup)
            // The nested tree is the committed snapshot imported from the Mac.
            // The outer files were created by the failed launch and can have
            // newer timestamps despite representing an empty game. Restore the
            // complete snapshot, including its index, rather than mix versions.
            let stage = folder.appendingPathComponent(".save-repair-" + UUID().uuidString)
            try fm.copyItem(at: account.appendingPathComponent("save"), to: stage)
            for name in ["save_device", "user"] {
                let source = account.appendingPathComponent(name)
                if fm.fileExists(atPath: source.path) {
                    let target = folder.appendingPathComponent(name)
                    if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                    try fm.copyItem(at: source, to: target)
                }
            }
            try fm.removeItem(at: account)
            try fm.moveItem(at: stage, to: account)
        }
        for name in ["save", "save_device"] {
            try fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }

    // Keep the destination authoritative and retain every differing old version
    // in a visible migration backup. Legacy entry points become aliases only
    // after copying succeeds, so old builds continue using the canonical data.
    public static func migrate(_ old: URL, to destination: URL, saveRoot: URL) throws {
        let fm = FileManager.default
        let oldPath = old.standardizedFileURL.path
        let newPath = destination.standardizedFileURL.path
        guard oldPath != newPath else { return }
        let link = try? fm.destinationOfSymbolicLink(atPath: old.path)
        guard fm.fileExists(atPath: old.path) || link != nil else { return }
        if old.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path { return }
        if link != nil, old.resolvingSymlinksInPath().path.hasPrefix(saveRoot.resolvingSymlinksInPath().path + "/") {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            try fm.removeItem(at: old)
            try createAlias(at: old, to: destination)
            return
        }
        if let link, !fm.fileExists(atPath: old.path), fm.fileExists(atPath: destination.path) {
            // AltStore/iOS can relocate the entire data container on upgrade.
            // The real canonical data moved with it, but old absolute aliases
            // still name the previous UUID. Preserve that reference and rebind.
            let record = saveRoot.appendingPathComponent("MigrationBackups/" + UUID().uuidString + "/legacy-alias.txt")
            try fm.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(link.utf8).write(to: record)
            try fm.removeItem(at: old)
            try createAlias(at: old, to: destination)
            return
        }
        let source = old.resolvingSymlinksInPath()
        guard !destination.resolvingSymlinksInPath().path.hasPrefix(source.path + "/") else {
            throw Failure("新存档目录不能位于旧存档目录内部。")
        }
        let backup = saveRoot.appendingPathComponent("MigrationBackups/" + UUID().uuidString)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try fm.copyItem(at: source, to: backup.appendingPathComponent(old.lastPathComponent))
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try merge(source, into: destination)
        try fm.removeItem(at: old)
        try createAlias(at: old, to: destination)
    }

    // Relative aliases survive app-container UUID changes and moving a whole
    // library directory. Resolve both parents consistently (/var vs /private/var).
    public static func createAlias(at alias: URL, to destination: URL) throws {
        let from = alias.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents
        let to = destination.resolvingSymlinksInPath().pathComponents
        var common = 0
        while common < min(from.count, to.count), from[common] == to[common] { common += 1 }
        let relative = (Array(repeating: "..", count: from.count - common) + to.dropFirst(common)).joined(separator: "/")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: relative.isEmpty ? "." : relative)
    }

    private static func merge(_ source: URL, into target: URL) throws {
        let fm = FileManager.default
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw Failure("旧存档内部包含目录别名，已保留原数据，请检查迁移备份。") }
        if values.isDirectory == true {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for file in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) where file.lastPathComponent != ".DS_Store" {
                try merge(file, into: target.appendingPathComponent(file.lastPathComponent))
            }
        } else if !fm.fileExists(atPath: target.path) {
            try fm.copyItem(at: source, to: target)
        }
    }
    public struct Failure: LocalizedError {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }
}
