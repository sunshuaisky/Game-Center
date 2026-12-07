import CryptoKit
import Foundation

/// Seeds and manages BIOS and console firmware across Game Center's canonical
/// `Application Support/Game Center/SystemFiles` store, local desktop emulators,
/// and the iOS IPA builder (`CoreAssets/`).
///
/// Only missing files are written during automatic seeding; explicit user imports
/// update the managed Game Center store and synchronize each emulator's folder.
enum SystemFileRestorer {
    static let didUpdateSystemFilesNotification = Notification.Name("GameCenter.SystemFilesDidUpdate")
    static let switchProdKeysBookmarkDefaultsKey = "GameCenter.SwitchBuild.prodKeysBookmark"

    enum ConsoleTarget: String, CaseIterable, Identifiable, Sendable {
        case ps1
        case ps2
        case ps3
        case psv
        case switchKeys

        var id: String { rawValue }

        var title: String {
            switch self {
            case .ps1: "PlayStation (PS1)"
            case .ps2: "PlayStation 2 (PS2)"
            case .ps3: "PlayStation 3 (PS3)"
            case .psv: "PlayStation Vita (PSV)"
            case .switchKeys: "Nintendo Switch"
            }
        }

        var shortBadge: String {
            switch self {
            case .ps1: "PS1"
            case .ps2: "PS2"
            case .ps3: "PS3"
            case .psv: "PSV"
            case .switchKeys: "Switch"
            }
        }

        var buttonTitle: String {
            switch self {
            case .ps1, .ps2: "导入 BIOS…"
            case .ps3, .psv: "导入固件 (.PUP)…"
            case .switchKeys: "导入密钥…"
            }
        }

        var panelTitle: String {
            switch self {
            case .ps1, .ps2: "导入 \(title) BIOS"
            case .ps3, .psv: "导入 \(title) 系统固件"
            case .switchKeys: "导入 \(title) 主机密钥 (prod.keys)"
            }
        }

        var expectedHint: String {
            switch self {
            case .ps1: "支持选择单个或多个 .bin 文件（如 scph5500/5501/5502.bin）或整个 BIOS 文件夹"
            case .ps2: "支持选择 PS2 BIOS 文件（.bin / .rom0 / .nvm / .mec）或整个 BIOS 文件夹"
            case .ps3: "支持选择官方系统固件 PS3UPDAT.PUP，或已提取的 dev_flash 文件夹"
            case .psv: "支持选择系统固件 PSVUPDAT.PUP 与字体包 PSP2UPDAT.PUP（可多选），或固件目录"
            case .switchKeys: "支持选择主机密钥 prod.keys（可附带 title.keys）或包含密钥的文件夹"
            }
        }
    }

    struct StatusSnapshot: Sendable {
        let target: ConsoleTarget
        let ready: Bool
        let summary: String
        let detail: String
        let managedDirectory: URL
        let managedDirectoryExists: Bool

        init(target: ConsoleTarget, ready: Bool, summary: String, detail: String, managedDirectory: URL) {
            self.target = target
            self.ready = ready
            self.summary = summary
            self.detail = detail
            self.managedDirectory = managedDirectory
            self.managedDirectoryExists = FileManager.default.fileExists(atPath: managedDirectory.path)
        }

        static func placeholder(for target: ConsoleTarget, support: URL = applicationSupport()) -> StatusSnapshot {
            StatusSnapshot(
                target: target,
                ready: false,
                summary: "正在检测…",
                detail: target.expectedHint,
                managedDirectory: managedFolder(for: target, support: support)
            )
        }
    }

    struct ImportError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static let biosExtensions: Set<String> = ["bin", "rom", "rom0", "rom1", "rom2", "erom", "mec", "nvm"]
    private static let ps1CanonicalMD5: [String: String] = [
        "8dd7d5296a650fac7319bce665a6a53c": "scph5500.bin",
        "490f666e1afb15b7362b406ed1cea246": "scph5501.bin",
        "32736f17079d0b2b7024407c39bd3050": "scph5502.bin",
        "924e392ed05558ffdb115408c263dccf": "scph1001.bin",
        "c53ca5908936d412331790f4426c6c33": "psxonpsp660.bin"
    ]
    private static let vitaPartitions = ["vs0", "os0", "pd0", "sa0"]

    static func applicationSupport(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    static func managedRoot(support: URL = applicationSupport()) -> URL {
        support.appendingPathComponent("Game Center/SystemFiles", isDirectory: true)
    }

    static func managedFolder(for target: ConsoleTarget, support: URL = applicationSupport()) -> URL {
        let sub: String = switch target {
        case .ps1: "PS1BIOS"
        case .ps2: "PS2BIOS"
        case .ps3: "PS3Firmware"
        case .psv: "PSVFirmware"
        case .switchKeys: "SwitchKeys"
        }
        return managedRoot(support: support).appendingPathComponent(sub, isDirectory: true)
    }

    static func managedSwitchProdKeysURL(support: URL = applicationSupport()) -> URL {
        managedFolder(for: .switchKeys, support: support).appendingPathComponent("prod.keys")
    }

    static func resolvedSwitchProdKeysURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let url = managedSwitchProdKeysURL(support: applicationSupport(home: home))
        return countValidSwitchKeyEntries(in: url) > 0 ? url : nil
    }

    static func restoreIfNeeded(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let support = applicationSupport(home: home)
        preparePS2BIOS(support: support)
        preparePS1BIOS(support: support)
        preparePS3Firmware(support: support)
        preparePSVFirmware(support: support)
    }

    // MARK: - Status Inspection

    static func allStatuses(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [StatusSnapshot] {
        let support = applicationSupport(home: home)
        return ConsoleTarget.allCases.map { status(for: $0, support: support) }
    }

    static func status(for target: ConsoleTarget, support: URL = applicationSupport()) -> StatusSnapshot {
        let managed = managedFolder(for: target, support: support)
        switch target {
        case .ps1:
            let dirs = [
                managed,
                support.appendingPathComponent("Game Center/CoreSystem/ps1", isDirectory: true),
                support.appendingPathComponent("DuckStation/bios", isDirectory: true)
            ]
            var names = Set<String>()
            for dir in dirs {
                for file in biosFiles(in: dir) {
                    names.insert(file.lastPathComponent.lowercased())
                }
            }
            let standard = ["scph5500.bin", "scph5501.bin", "scph5502.bin", "scph1001.bin"].filter { names.contains($0) }
            if !names.isEmpty {
                let highlight = standard.isEmpty ? "共 \(names.count) 个 BIOS 文件" : "含 \(standard.joined(separator: " / "))"
                return StatusSnapshot(
                    target: .ps1,
                    ready: true,
                    summary: "已就绪 · \(highlight)",
                    detail: "Mac 内嵌核心与 iOS 打包均会自动使用这些 PS1 BIOS。",
                    managedDirectory: managed
                )
            }
            return StatusSnapshot(
                target: .ps1,
                ready: false,
                summary: "未检测到 PS1 BIOS",
                detail: target.expectedHint,
                managedDirectory: managed
            )

        case .ps2:
            let dirs = [
                managed,
                support.appendingPathComponent("PCSX2/bios", isDirectory: true),
                support.appendingPathComponent("Game Center/CoreSystem/ps2/pcsx2/bios", isDirectory: true)
            ]
            var mainBins = 0
            var totalFiles = 0
            var seenNames = Set<String>()
            for dir in dirs {
                for file in biosFiles(in: dir) {
                    guard seenNames.insert(file.lastPathComponent.lowercased()).inserted else { continue }
                    totalFiles += 1
                    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if file.pathExtension.lowercased() == "bin" && size >= 2_000_000 {
                        mainBins += 1
                    }
                }
            }
            if mainBins > 0 || totalFiles > 0 {
                return StatusSnapshot(
                    target: .ps2,
                    ready: true,
                    summary: "已就绪 · 已识别 \(max(mainBins, 1)) 套主机 BIOS（共 \(totalFiles) 个文件）",
                    detail: "Mac 内嵌 PCEE2 核心与 iOS 打包均会自动使用这些 PS2 BIOS。",
                    managedDirectory: managed
                )
            }
            return StatusSnapshot(
                target: .ps2,
                ready: false,
                summary: "未检测到 PS2 BIOS",
                detail: target.expectedHint,
                managedDirectory: managed
            )

        case .ps3:
            let rpcs3Flash = support.appendingPathComponent("rpcs3/dev_flash", isDirectory: true)
            let managedFlash = managed.appendingPathComponent("dev_flash", isDirectory: true)
            let activeFlash = [rpcs3Flash, managedFlash]
                .first { hasValidPS3Flash($0) }
            let stagedPUP = findPUPFiles(in: managed).first

            if let flash = activeFlash {
                let ver = readPS3FirmwareVersion(in: flash)
                let verLabel = ver.map { "v\($0)" } ?? "dev_flash"
                let macInstalled = hasValidPS3Flash(rpcs3Flash)
                return StatusSnapshot(
                    target: .ps3,
                    ready: true,
                    summary: "已就绪 · 系统固件 \(verLabel)",
                    detail: macInstalled
                        ? "Mac 端 RPCS3 已安装，生成 iOS App 时也将直接内置该固件。"
                        : "固件已就绪，Mac 端首次启动 PS3 游戏或生成 iOS App 时自动置入。",
                    managedDirectory: managed
                )
            }
            if let pup = stagedPUP {
                return StatusSnapshot(
                    target: .ps3,
                    ready: true,
                    summary: "已导入固件包 · \(pup.lastPathComponent)",
                    detail: "生成 iOS App 时会自动内置并安装；Mac 端首次打开 PS3 游戏时自动完成安装。",
                    managedDirectory: managed
                )
            }
            return StatusSnapshot(
                target: .ps3,
                ready: false,
                summary: "未检测到 PS3 系统固件",
                detail: target.expectedHint,
                managedDirectory: managed
            )

        case .psv:
            let vitaFS = support.appendingPathComponent("Vita3K/Vita3K/fs", isDirectory: true)
            let hasMacVS0 = nonEmptyDirectory(vitaFS.appendingPathComponent("vs0"))
            let hasManagedVS0 = nonEmptyDirectory(managed.appendingPathComponent("vs0"))
            let hasFont = nonEmptyDirectory(vitaFS.appendingPathComponent("pd0"))
                || nonEmptyDirectory(managed.appendingPathComponent("pd0"))
            let pups = findPUPFiles(in: managed)

            if hasMacVS0 || hasManagedVS0 {
                let fontNote = hasFont ? "含系统与字体固件" : (pups.isEmpty ? "系统固件已就绪（可继续导入 PSP2UPDAT.PUP 补充字体）" : "含系统固件与待装字体包")
                return StatusSnapshot(
                    target: .psv,
                    ready: true,
                    summary: "已就绪 · \(fontNote)",
                    detail: "Mac 端 Vita3K 与 iOS 打包均会自动使用当前 PSV 固件。",
                    managedDirectory: managed
                )
            }
            if !pups.isEmpty {
                let names = pups.map(\.lastPathComponent).joined(separator: "、")
                return StatusSnapshot(
                    target: .psv,
                    ready: true,
                    summary: "已导入固件包 · \(names)",
                    detail: "生成 iOS App 时会自动内置并安装；Mac 端首次打开 PSV 游戏时自动完成安装。",
                    managedDirectory: managed
                )
            }
            return StatusSnapshot(
                target: .psv,
                ready: false,
                summary: "未检测到 PS Vita 固件",
                detail: target.expectedHint,
                managedDirectory: managed
            )

        case .switchKeys:
            let prodKeys = managed.appendingPathComponent("prod.keys")
            let keyCount = countValidSwitchKeyEntries(in: prodKeys)
            if keyCount > 0 {
                let hasTitleKeys = countValidSwitchKeyEntries(in: managed.appendingPathComponent("title.keys")) > 0
                let extra = hasTitleKeys ? " + title.keys" : ""
                return StatusSnapshot(
                    target: .switchKeys,
                    ready: true,
                    summary: "已就绪 · prod.keys\(extra)（共 \(keyCount) 项密钥）",
                    detail: "构建 Switch 游戏（macOS / iOS）时将默认自动选用该密钥，无需再次手动选择。",
                    managedDirectory: managed
                )
            }
            return StatusSnapshot(
                target: .switchKeys,
                ready: false,
                summary: "未导入 prod.keys",
                detail: target.expectedHint,
                managedDirectory: managed
            )
        }
    }

    // MARK: - Explicit Import Entry Points

    @discardableResult
    static func importItems(
        _ urls: [URL],
        for target: ConsoleTarget,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> String {
        guard !urls.isEmpty else {
            throw ImportError("未选择任何文件。")
        }
        let support = applicationSupport(home: home)
        let accessed = urls.map { ($0, $0.startAccessingSecurityScopedResource()) }
        defer {
            for (url, ok) in accessed where ok {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let message: String
        switch target {
        case .ps1:
            message = try importPS1BIOS(urls, support: support)
        case .ps2:
            message = try importPS2BIOS(urls, support: support)
        case .ps3:
            message = try importPS3Firmware(urls, support: support)
        case .psv:
            message = try importPSVFirmware(urls, support: support)
        case .switchKeys:
            message = try importSwitchKeys(urls, support: support, isDefaultHome: home.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: didUpdateSystemFilesNotification, object: target)
        }
        return message
    }

    private static func importPS1BIOS(_ urls: [URL], support: URL) throws -> String {
        let fm = FileManager.default
        let candidates = collectFiles(from: urls, maxDepth: 3).filter { isBIOSFile($0) }
        let valid = candidates.filter { url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return size >= 128 * 1024 && size <= 16 * 1024 * 1024
        }
        guard !valid.isEmpty else {
            throw ImportError("未找到有效的 PS1 BIOS 文件（需为 .bin / .rom 格式，例如 scph5501.bin）。")
        }

        let managed = managedFolder(for: .ps1, support: support)
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)

        var importedCount = 0
        var canonicalMatched: [String] = []
        for item in valid {
            let data = try Data(contentsOf: item)
            let digest = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if let canonicalName = ps1CanonicalMD5[digest] {
                try data.write(to: managed.appendingPathComponent(canonicalName), options: .atomic)
                if !canonicalMatched.contains(canonicalName) {
                    canonicalMatched.append(canonicalName)
                }
                importedCount += 1
            } else {
                let destName = item.lastPathComponent.lowercased()
                try data.write(to: managed.appendingPathComponent(destName), options: .atomic)
                importedCount += 1
            }
        }

        preparePS1BIOS(support: support)
        let detail = canonicalMatched.isEmpty ? "共 \(importedCount) 个文件" : "已自动匹配标准名 \(canonicalMatched.joined(separator: "、"))"
        return "PS1 BIOS 导入成功（\(detail)），Mac 与 iOS 构建均已就绪。"
    }

    private static func importPS2BIOS(_ urls: [URL], support: URL) throws -> String {
        let fm = FileManager.default
        let candidates = collectFiles(from: urls, maxDepth: 3).filter { isBIOSFile($0) }
        let hasMainBin = candidates.contains { url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return url.pathExtension.lowercased() == "bin" && size >= 2 * 1024 * 1024 && size <= 16 * 1024 * 1024
        }
        guard !candidates.isEmpty, hasMainBin else {
            throw ImportError("未找到有效的 PS2 主 BIOS 文件（至少需要一个约 4MB 的 .bin 文件，如 scph39001.bin / scph70012.bin）。")
        }

        let managed = managedFolder(for: .ps2, support: support)
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)

        var importedCount = 0
        for item in candidates {
            let dest = managed.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                try? fm.removeItem(at: dest)
            }
            try fm.copyItem(at: item, to: dest)
            importedCount += 1
        }

        preparePS2BIOS(support: support)
        return "PS2 BIOS 导入成功（共 \(importedCount) 个文件），Mac 与 iOS 构建均已就绪。"
    }

    private static func importPS3Firmware(_ urls: [URL], support: URL) throws -> String {
        let fm = FileManager.default
        let managed = managedFolder(for: .ps3, support: support)
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)

        // Case 1: User selected an extracted dev_flash directory (or parent containing dev_flash).
        for url in urls where isDirectory(url) {
            let flashCandidate: URL? = if hasValidPS3Flash(url) {
                url
            } else if hasValidPS3Flash(url.appendingPathComponent("dev_flash", isDirectory: true)) {
                url.appendingPathComponent("dev_flash", isDirectory: true)
            } else {
                nil
            }
            if let flashSrc = flashCandidate {
                let managedFlash = managed.appendingPathComponent("dev_flash", isDirectory: true)
                mergeTreeReplacing(from: flashSrc, into: managedFlash)
                let rpcs3Flash = support.appendingPathComponent("rpcs3/dev_flash", isDirectory: true)
                mergeTreeReplacing(from: flashSrc, into: rpcs3Flash)
                let ver = readPS3FirmwareVersion(in: managedFlash).map { " v\($0)" } ?? ""
                return "PS3 系统固件\(ver) 目录导入成功，Mac 与 iOS 构建均已就绪。"
            }
        }

        // Case 2: User selected PS3UPDAT.PUP (or folder containing .PUP).
        let pupFiles = collectFiles(from: urls, maxDepth: 2).filter { $0.pathExtension.lowercased() == "pup" }
        guard let pup = pupFiles.first else {
            throw ImportError("请选择官方 PS3 固件文件（PS3UPDAT.PUP）或包含 vsh/module/vsh.self 的 dev_flash 目录。")
        }
        guard hasValidPUPMagic(pup) else {
            throw ImportError("所选文件「\(pup.lastPathComponent)」不是有效的 PlayStation 固件包（缺少 SCEUF 文件头）。")
        }

        let stagedPUP = managed.appendingPathComponent("PS3UPDAT.PUP")
        if stagedPUP.standardizedFileURL != pup.standardizedFileURL {
            if fm.fileExists(atPath: stagedPUP.path) {
                try? fm.removeItem(at: stagedPUP)
            }
            try fm.copyItem(at: pup, to: stagedPUP)
        }

        let installedNow = installPS3PUPWithDesktopEmulatorIfAvailable(pup: stagedPUP, support: support)
        if installedNow {
            let rpcs3Flash = support.appendingPathComponent("rpcs3/dev_flash", isDirectory: true)
            let ver = readPS3FirmwareVersion(in: rpcs3Flash).map { " v\($0)" } ?? ""
            return "PS3 系统固件\(ver) 已自动安装到 RPCS3，生成 iOS App 时也将直接内置。"
        }
        return "已保存 PS3UPDAT.PUP，生成 iOS App 时会自动打包内置；Mac 端首次运行 PS3 游戏时自动完成安装。"
    }

    private static func importPSVFirmware(_ urls: [URL], support: URL) throws -> String {
        let fm = FileManager.default
        let managed = managedFolder(for: .psv, support: support)
        try fm.createDirectory(at: managed, withIntermediateDirectories: true)

        // Case 1: User selected a Vita3K fs folder or folder containing vs0/os0/pd0/sa0.
        for url in urls where isDirectory(url) {
            let fsRoot: URL? = if nonEmptyDirectory(url.appendingPathComponent("vs0")) {
                url
            } else if nonEmptyDirectory(url.appendingPathComponent("fs/vs0")) {
                url.appendingPathComponent("fs", isDirectory: true)
            } else {
                nil
            }
            if let srcRoot = fsRoot {
                let vitaFS = support.appendingPathComponent("Vita3K/Vita3K/fs", isDirectory: true)
                for part in vitaPartitions {
                    let partSrc = srcRoot.appendingPathComponent(part, isDirectory: true)
                    if nonEmptyDirectory(partSrc) {
                        mergeTreeReplacing(from: partSrc, into: managed.appendingPathComponent(part, isDirectory: true))
                        mergeTreeReplacing(from: partSrc, into: vitaFS.appendingPathComponent(part, isDirectory: true))
                    }
                }
                return "PS Vita 固件分区导入成功，Mac 与 iOS 构建均已就绪。"
            }
        }

        // Case 2: User selected one or more .PUP files (e.g. PSVUPDAT.PUP + PSP2UPDAT.PUP).
        let pupFiles = collectFiles(from: urls, maxDepth: 2).filter { $0.pathExtension.lowercased() == "pup" }
        guard !pupFiles.isEmpty else {
            throw ImportError("请选择官方 PS Vita 固件文件（PSVUPDAT.PUP / PSP2UPDAT.PUP）或包含 vs0 的固件目录。")
        }

        let maxPUPSize = pupFiles.compactMap { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) }.max() ?? 0
        var stagedPUPs: [URL] = []
        for (index, pup) in pupFiles.enumerated() {
            guard hasValidPUPMagic(pup) else {
                throw ImportError("文件「\(pup.lastPathComponent)」不是有效的 PlayStation 固件包（缺少 SCEUF 文件头）。")
            }
            let upper = pup.lastPathComponent.uppercased()
            let size = (try? pup.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let canonicalName: String
            if upper.contains("PSP2") {
                canonicalName = "PSP2UPDAT.PUP"
            } else if upper.contains("PSV") {
                canonicalName = "PSVUPDAT.PUP"
            } else if pupFiles.count > 1 && size < maxPUPSize {
                canonicalName = "PSP2UPDAT.PUP"
            } else if index == 0 {
                canonicalName = "PSVUPDAT.PUP"
            } else {
                canonicalName = "PSP2UPDAT.PUP"
            }
            let dest = managed.appendingPathComponent(canonicalName)
            if dest.standardizedFileURL != pup.standardizedFileURL {
                if fm.fileExists(atPath: dest.path) {
                    try? fm.removeItem(at: dest)
                }
                try fm.copyItem(at: pup, to: dest)
            }
            stagedPUPs.append(dest)
        }

        let installedNow = installPSVPUPsWithDesktopEmulatorIfAvailable(pups: stagedPUPs, support: support)
        let names = stagedPUPs.map(\.lastPathComponent).joined(separator: "、")
        if installedNow {
            return "PS Vita 固件（\(names)）已自动安装到 Vita3K，生成 iOS App 时也将直接内置。"
        }
        return "已保存 \(names)，生成 iOS App 时会自动打包内置；Mac 端首次运行 PSV 游戏时自动完成安装。"
    }

    private static func importSwitchKeys(_ urls: [URL], support: URL, isDefaultHome: Bool) throws -> String {
        let fm = FileManager.default
        let files = collectFiles(from: urls, maxDepth: 2).filter { url in
            let lower = url.lastPathComponent.lowercased()
            let ext = url.pathExtension.lowercased()
            return ext == "keys" || lower == "prod.keys.txt" || lower == "title.keys.txt" || lower.hasSuffix(".keys.txt")
        }
        guard !files.isEmpty else {
            throw ImportError("请选择有效的 Switch 主机密钥文件（如 prod.keys）。")
        }

        let titleCandidates = files.filter { $0.lastPathComponent.lowercased().hasPrefix("title.keys") }
        let prodCandidates = files.filter { !$0.lastPathComponent.lowercased().hasPrefix("title.keys") }
        guard !prodCandidates.isEmpty else {
            throw ImportError("所选文件仅包含 title.keys，请选择主机密钥 prod.keys（可同时多选 prod.keys 与 title.keys）。")
        }

        let sortedProd = prodCandidates.sorted { lhs, rhs in
            let lExact = lhs.lastPathComponent.lowercased() == "prod.keys"
            let rExact = rhs.lastPathComponent.lowercased() == "prod.keys"
            if lExact != rExact { return lExact }
            return lhs.lastPathComponent < rhs.lastPathComponent
        }
        var chosenProd: URL?
        var keyCount = 0
        for candidate in sortedProd {
            let count = countValidSwitchKeyEntries(in: candidate)
            if count > 0 {
                chosenProd = candidate
                keyCount = count
                break
            }
        }
        guard let chosenProd else {
            throw ImportError("所选文件不是有效的 Switch prod.keys 密钥文本（未检测到有效的十六进制密钥条目）。")
        }

        let managed = managedFolder(for: .switchKeys, support: support)
        try fm.createDirectory(at: managed, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let destProd = managed.appendingPathComponent("prod.keys")
        let prodData = try Data(contentsOf: chosenProd)
        try prodData.write(to: destProd, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destProd.path)

        var importedTitleKeys = false
        if let chosenTitle = titleCandidates.first(where: { countValidSwitchKeyEntries(in: $0) > 0 }),
           let titleData = try? Data(contentsOf: chosenTitle) {
            let destTitle = managed.appendingPathComponent("title.keys")
            try? titleData.write(to: destTitle, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destTitle.path)
            importedTitleKeys = true
        }

        if isDefaultHome {
            // Clear any legacy per-view bookmark override so SwitchBuildView defaults directly to the managed prod.keys.
            UserDefaults.standard.removeObject(forKey: switchProdKeysBookmarkDefaultsKey)
        }

        let suffix = importedTitleKeys ? "（含 title.keys）" : ""
        return "Switch 主机密钥 prod.keys\(suffix) 导入成功（共 \(keyCount) 项密钥），构建 Switch 游戏时将默认自动使用。"
    }

    // MARK: - Emulator Preparation & Launch Hooks

    static func preparePS2BIOS(support: URL) {
        let managedStore = managedFolder(for: .ps2, support: support)
        let root = support.appendingPathComponent("PCSX2", isDirectory: true)
        let pcsx2Managed = root.appendingPathComponent("bios", isDirectory: true)
        let ini = root.appendingPathComponent("inis/PCSX2.ini")
        let configured = resolved(MacGameSaveStorage.iniValue(at: ini, section: "Folders", key: "Bios") ?? "bios", base: root)

        _ = seedBIOS(from: managedStore, into: pcsx2Managed)
        if !holdsFiles(configured) && holdsFiles(pcsx2Managed) {
            try? MacGameSaveStorage.setINI(at: ini, section: "Folders", key: "Bios", value: pcsx2Managed.path)
        }

        // Also keep embedded PCEE2 core system folder synchronized.
        let embeddedBIOS = support.appendingPathComponent("Game Center/CoreSystem/ps2/pcsx2/bios", isDirectory: true)
        syncEmbeddedPS2BIOS(pcsx2BIOS: pcsx2Managed, managedStore: managedStore, embeddedBIOS: embeddedBIOS)
    }

    static func preparePS1BIOS(support: URL) {
        let managedStore = managedFolder(for: .ps1, support: support)
        let root = support.appendingPathComponent("DuckStation", isDirectory: true)
        let duckManaged = root.appendingPathComponent("bios", isDirectory: true)
        let ini = root.appendingPathComponent("settings.ini")
        let configured = resolved(MacGameSaveStorage.iniValue(at: ini, section: "BIOS", key: "SearchDirectory") ?? "bios", base: root)

        _ = seedBIOS(from: managedStore, into: duckManaged)
        if !holdsFiles(configured) && holdsFiles(duckManaged) {
            try? MacGameSaveStorage.setINI(at: ini, section: "BIOS", key: "SearchDirectory", value: duckManaged.path)
        }

        // Also keep embedded SwanStation core system folder synchronized.
        let embeddedPS1 = support.appendingPathComponent("Game Center/CoreSystem/ps1", isDirectory: true)
        _ = seedBIOS(from: managedStore, into: embeddedPS1)
        _ = seedBIOS(from: duckManaged, into: embeddedPS1)
    }

    static func preparePS3Firmware(support: URL) {
        let devFlash = support.appendingPathComponent("rpcs3/dev_flash", isDirectory: true)
        guard !hasValidPS3Flash(devFlash) else { return }
        let managed = managedFolder(for: .ps3, support: support)
        let managedFlash = managed.appendingPathComponent("dev_flash", isDirectory: true)
        if hasValidPS3Flash(managedFlash) {
            mergeTreeMissingOnly(from: managedFlash, into: devFlash)
            return
        }
        if let pup = findPUPFiles(in: managed).first {
            _ = installPS3PUPWithDesktopEmulatorIfAvailable(pup: pup, support: support)
        }
    }

    static func preparePSVFirmware(support: URL) {
        let vitaFS = support.appendingPathComponent("Vita3K/Vita3K/fs", isDirectory: true)
        let managed = managedFolder(for: .psv, support: support)
        if !nonEmptyDirectory(vitaFS.appendingPathComponent("vs0")),
           nonEmptyDirectory(managed.appendingPathComponent("vs0")) {
            for partition in vitaPartitions {
                let src = managed.appendingPathComponent(partition, isDirectory: true)
                if nonEmptyDirectory(src) {
                    mergeTreeMissingOnly(from: src, into: vitaFS.appendingPathComponent(partition, isDirectory: true))
                }
            }
        }
        if !nonEmptyDirectory(vitaFS.appendingPathComponent("vs0")) {
            let pups = findPUPFiles(in: managed)
            if !pups.isEmpty {
                _ = installPSVPUPsWithDesktopEmulatorIfAvailable(pups: pups, support: support)
            }
        }
    }

    static func ensureInstalledBeforeExternalLaunch(platform: GamePlatform, emulatorApp: URL, support: URL) {
        switch platform {
        case .ps3:
            let devFlash = support.appendingPathComponent("rpcs3/dev_flash", isDirectory: true)
            guard !hasValidPS3Flash(devFlash) else { return }
            preparePS3Firmware(support: support)
            if !hasValidPS3Flash(devFlash),
               let pup = findPUPFiles(in: managedFolder(for: .ps3, support: support)).first {
                _ = runHeadlessRPCS3Install(app: emulatorApp, pup: pup)
            }
        case .psv:
            let vitaFS = support.appendingPathComponent("Vita3K/Vita3K/fs", isDirectory: true)
            guard !nonEmptyDirectory(vitaFS.appendingPathComponent("vs0")) else { return }
            preparePSVFirmware(support: support)
            if !nonEmptyDirectory(vitaFS.appendingPathComponent("vs0")) {
                let pups = findPUPFiles(in: managedFolder(for: .psv, support: support))
                for pup in pups {
                    _ = runHeadlessVita3KInstall(app: emulatorApp, pup: pup)
                }
            }
        default:
            break
        }
    }

    static func syncEmbeddedPS2BIOS(pcsx2BIOS: URL, managedStore: URL, embeddedBIOS: URL) {
        let fm = FileManager.default
        let isSymlink = (try? fm.destinationOfSymbolicLink(atPath: embeddedBIOS.path)) != nil
        if isSymlink && holdsFiles(embeddedBIOS) { return }
        if !holdsFiles(embeddedBIOS) {
            if isSymlink || fm.fileExists(atPath: embeddedBIOS.path) {
                try? fm.removeItem(at: embeddedBIOS)
            }
            try? fm.createDirectory(at: embeddedBIOS.deletingLastPathComponent(), withIntermediateDirectories: true)
            if holdsFiles(pcsx2BIOS) {
                try? fm.createSymbolicLink(at: embeddedBIOS, withDestinationURL: pcsx2BIOS)
                return
            }
        }
        _ = seedBIOS(from: managedStore, into: embeddedBIOS)
        _ = seedBIOS(from: pcsx2BIOS, into: embeddedBIOS)
    }

    // MARK: - Desktop Emulator CLI Helpers

    private static func locateDesktopEmulatorApp(named appName: String) -> URL? {
        let fm = FileManager.default
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        let home = fm.homeDirectoryForCurrentUser
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("Emulators/\(appName)", isDirectory: true),
            cwd.appendingPathComponent("build/emulators/Emulators/\(appName)", isDirectory: true),
            URL(fileURLWithPath: "/Applications/\(appName)", isDirectory: true),
            home.appendingPathComponent("Applications/\(appName)", isDirectory: true)
        ]
        return candidates.compactMap { $0 }.first { fm.fileExists(atPath: $0.path) }
    }

    private static func installPS3PUPWithDesktopEmulatorIfAvailable(pup: URL, support: URL) -> Bool {
        guard let app = locateDesktopEmulatorApp(named: "RPCS3.app") else { return false }
        let ok = runHeadlessRPCS3Install(app: app, pup: pup)
        return ok && hasValidPS3Flash(support.appendingPathComponent("rpcs3/dev_flash", isDirectory: true))
    }

    private static func installPSVPUPsWithDesktopEmulatorIfAvailable(pups: [URL], support: URL) -> Bool {
        guard let app = locateDesktopEmulatorApp(named: "Vita3K.app") else { return false }
        var allOK = true
        for pup in pups {
            if !runHeadlessVita3KInstall(app: app, pup: pup) {
                allOK = false
            }
        }
        return allOK && nonEmptyDirectory(support.appendingPathComponent("Vita3K/Vita3K/fs/vs0", isDirectory: true))
    }

    private static func runHeadlessRPCS3Install(app: URL, pup: URL) -> Bool {
        guard let exec = Bundle(url: app)?.executableURL,
              FileManager.default.isExecutableFile(atPath: exec.path) else { return false }
        return runBoundedProcess(executable: exec, arguments: ["--headless", "--installfw", pup.path], timeoutSeconds: 180)
    }

    private static func runHeadlessVita3KInstall(app: URL, pup: URL) -> Bool {
        guard let exec = Bundle(url: app)?.executableURL,
              FileManager.default.isExecutableFile(atPath: exec.path) else { return false }
        return runBoundedProcess(executable: exec, arguments: ["--firmware", pup.path], timeoutSeconds: 180)
    }

    private static func runBoundedProcess(executable: URL, arguments: [String], timeoutSeconds: TimeInterval) -> Bool {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if process.isRunning {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }

    // MARK: - Low-Level File & Validation Utilities

    private static func resolved(_ value: String, base: URL) -> URL {
        value.hasPrefix("/") ? URL(fileURLWithPath: value) : base.appendingPathComponent(value)
    }

    static func hasValidPUPMagic(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.count >= 5 else { return false }
        // Both PS3 and PS Vita official PUP update packages begin with "SCEUF".
        return Array(header.prefix(5)) == [0x53, 0x43, 0x45, 0x55, 0x46]
    }

    static func hasValidPS3Flash(_ flashDir: URL) -> Bool {
        FileManager.default.fileExists(atPath: flashDir.appendingPathComponent("vsh/module/vsh.self").path)
    }

    static func countValidSwitchKeyEntries(in url: URL) -> Int {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int,
              size >= 16, size <= 4 * 1024 * 1024,
              let data = try? Data(contentsOf: url),
              !data.contains(0),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return 0
        }
        var validEntries = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") || line.hasPrefix("[") {
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty,
                  value.count >= 16,
                  value.count.isMultiple(of: 2),
                  key.utf8.allSatisfy({
                      ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 95 || $0 == 46 || $0 == 45
                  }),
                  value.utf8.allSatisfy({
                      ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102)
                  }) else {
                continue
            }
            validEntries += 1
        }
        return validEntries
    }

    private static func readPS3FirmwareVersion(in flashDir: URL) -> String? {
        let versionTxt = flashDir.appendingPathComponent("vsh/etc/version.txt")
        guard let content = try? String(contentsOf: versionTxt, encoding: .utf8) else { return nil }
        for line in content.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("release:") {
                let raw = line.dropFirst("release:".count).trimmingCharacters(in: CharacterSet(charactersIn: ": \t"))
                let parts = raw.split(separator: ".").map { String($0) }
                if parts.count >= 2, let major = Int(parts[0]) {
                    let minor = parts[1].prefix(2)
                    return "\(major).\(minor)"
                }
                if !raw.isEmpty { return String(raw) }
            }
        }
        return nil
    }

    private static func findPUPFiles(in directory: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles) else {
            return []
        }
        return items
            .filter { !isDirectory($0) && $0.pathExtension.lowercased() == "pup" && hasValidPUPMagic($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func collectFiles(from roots: [URL], maxDepth: Int) -> [URL] {
        var collected: [URL] = []
        func walk(_ current: URL, depth: Int) {
            if !isDirectory(current) {
                collected.append(current)
                return
            }
            guard depth <= maxDepth,
                  let items = try? FileManager.default.contentsOfDirectory(at: current, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) else {
                return
            }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                walk(item, depth: depth + 1)
            }
        }
        for root in roots {
            walk(root, depth: 0)
        }
        return collected
    }

    private static func biosFiles(in directory: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: .skipsHiddenFiles) else {
            return []
        }
        return items.filter { !isDirectory($0) && isBIOSFile($0) }
    }

    @discardableResult
    private static func seedBIOS(from source: URL?, into destination: URL) -> Bool {
        let fm = FileManager.default
        if let source, let items = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) {
            for item in items where isBIOSFile(item) && !isDirectory(item) {
                let target = destination.appendingPathComponent(item.lastPathComponent)
                guard !fm.fileExists(atPath: target.path),
                      (try? fm.createDirectory(at: destination, withIntermediateDirectories: true)) != nil else { continue }
                try? fm.copyItem(at: item, to: target)
            }
        }
        return holdsFiles(destination)
    }

    private static func isBIOSFile(_ url: URL) -> Bool {
        biosExtensions.contains(url.pathExtension.lowercased())
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    private static func nonEmptyDirectory(_ url: URL) -> Bool {
        guard isDirectory(url),
              let items = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return false }
        return items.contains { $0 != ".DS_Store" }
    }

    private static func holdsFiles(_ directory: URL) -> Bool {
        !biosFiles(in: directory).isEmpty
    }

    private static func mergeTreeMissingOnly(from source: URL, into destination: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) else { return }
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for item in items {
            let dst = destination.appendingPathComponent(item.lastPathComponent)
            if isDirectory(item) {
                mergeTreeMissingOnly(from: item, into: dst)
            } else if !fm.fileExists(atPath: dst.path) {
                try? fm.copyItem(at: item, to: dst)
            }
        }
    }

    private static func mergeTreeReplacing(from source: URL, into destination: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) else { return }
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for item in items {
            let dst = destination.appendingPathComponent(item.lastPathComponent)
            if isDirectory(item) {
                mergeTreeReplacing(from: item, into: dst)
            } else {
                if fm.fileExists(atPath: dst.path) {
                    try? fm.removeItem(at: dst)
                }
                try? fm.copyItem(at: item, to: dst)
            }
        }
    }
}
