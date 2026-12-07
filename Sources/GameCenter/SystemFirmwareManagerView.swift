import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SystemFirmwareManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var statuses: [SystemFileRestorer.StatusSnapshot] = SystemFileRestorer.ConsoleTarget.allCases.map {
        SystemFileRestorer.StatusSnapshot.placeholder(for: $0)
    }
    @State private var busyTarget: SystemFileRestorer.ConsoleTarget?
    @State private var bannerMessage: String?
    @State private var bannerIsError = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("系统固件与 BIOS 管理")
                        .font(.system(size: 15, weight: .semibold))
                    Text("统一导入一次，Mac 模拟器、Switch 构建与「生成 iOS App」自动共享")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.08), in: Circle())
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)

            Divider().opacity(0.25)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let bannerMessage {
                        HStack(spacing: 10) {
                            Image(systemName: bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(bannerIsError ? Color.orange : Color(red: 0.30, green: 0.85, blue: 0.52))
                            Text(bannerMessage)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.92))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(
                            (bannerIsError ? Color.orange : Color.green).opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke((bannerIsError ? Color.orange : Color.green).opacity(0.28), lineWidth: 1)
                        )
                    }

                    ForEach(statuses, id: \.target) { item in
                        platformCard(item)
                    }

                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "iphone.and.arrow.forward")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.top, 1)
                        Text("在此处导入的 PS1 / PS2 BIOS 与 PS3 / PS Vita 固件会在「生成 iOS App」时自动随 IPA 置入；导入的 Switch prod.keys 会在构建 Switch 游戏时默认自动选用（密钥仅在本机读取，不会放进生成的应用）。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                    }
                    .padding(.top, 4)
                    .padding(.horizontal, 4)
                }
                .padding(20)
            }
        }
        .frame(width: 560, height: 620)
        .background(Color(white: 0.09))
        .preferredColorScheme(.dark)
        .onAppear {
            refreshStatuses()
        }
    }

    private func platformCard(_ snapshot: SystemFileRestorer.StatusSnapshot) -> some View {
        let isBusy = busyTarget == snapshot.target
        let statusColor = snapshot.ready
            ? Color(red: 0.28, green: 0.84, blue: 0.50)
            : Color.white.opacity(0.42)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Text(snapshot.target.shortBadge)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 48, minHeight: 32)
                    .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(.white.opacity(0.12), lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(snapshot.target.title)
                            .font(.system(size: 14, weight: .semibold))
                        HStack(spacing: 4) {
                            Circle()
                                .fill(statusColor)
                                .frame(width: 6, height: 6)
                            Text(snapshot.ready ? "已就绪" : "待导入")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(statusColor)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(statusColor.opacity(0.12), in: Capsule())
                    }

                    Text(snapshot.summary)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                }

                Spacer(minLength: 8)

                if isBusy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在安装…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    HStack(spacing: 8) {
                        if snapshot.managedDirectoryExists {
                            Button {
                                NSWorkspace.shared.open(snapshot.managedDirectory)
                            } label: {
                                Image(systemName: "folder")
                                    .font(.system(size: 12, weight: .medium))
                                    .frame(width: 30, height: 30)
                                    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help("在访达中查看已管理的系统文件目录")
                        }

                        Button {
                            chooseAndImport(for: snapshot.target)
                        } label: {
                            Text(snapshot.ready ? "更新…" : snapshot.target.buttonTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(white: 0.06))
                                .padding(.horizontal, 13)
                                .frame(height: 30)
                                .background(Color(white: 0.93), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(busyTarget != nil)
                    }
                }
            }

            Text(snapshot.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.white.opacity(0.09), lineWidth: 1)
        )
    }

    private func refreshStatuses() {
        Task.detached(priority: .userInitiated) {
            let loaded = SystemFileRestorer.allStatuses()
            await MainActor.run {
                statuses = loaded
            }
        }
    }

    private func chooseAndImport(for target: SystemFileRestorer.ConsoleTarget) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = "导入"
        panel.title = target.panelTitle
        panel.message = target.expectedHint

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let selectedURLs = panel.urls
        busyTarget = target
        bannerMessage = nil

        Task.detached(priority: .userInitiated) {
            let outcome: Result<String, Error> = Result {
                try SystemFileRestorer.importItems(selectedURLs, for: target)
            }
            let updatedStatuses = SystemFileRestorer.allStatuses()
            await MainActor.run {
                busyTarget = nil
                statuses = updatedStatuses
                switch outcome {
                case .success(let msg):
                    bannerIsError = false
                    bannerMessage = msg
                case .failure(let err):
                    bannerIsError = true
                    bannerMessage = err.localizedDescription
                }
            }
        }
    }
}
