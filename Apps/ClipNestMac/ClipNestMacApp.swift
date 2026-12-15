import AppKit
import ClipNestCore
import SwiftUI

@MainActor
@Observable
final class MacAppViewModel {
    var items: [ClipItem] = []
    var isMonitoring = true
    var statusText = "局域网直连就绪"

    private let store = FileClipStore()
    private let coordinator: SyncCoordinator
    private let monitor: MacClipboardMonitor
    private var suppressNextLocalHash: String?

    init() {
        let deviceID = Self.loadOrCreateDeviceID()
        let deviceName = Host.current().localizedName ?? "Mac"
        let crypto = E2EECrypto(keyProvider: KeychainKeyProvider(synchronizable: true))
        let lan = LANTransport(deviceID: deviceID)

        let monitor = MacClipboardMonitor()
        self.monitor = monitor

        let created = SyncCoordinator(
            deviceID: deviceID,
            deviceName: deviceName,
            store: store,
            crypto: crypto,
            lanTransport: lan
        )
        self.coordinator = created

        monitor.onLocalCopy = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                let hash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
                if self.suppressNextLocalHash == hash {
                    self.suppressNextLocalHash = nil
                    return
                }
                _ = try? await self.coordinator.captureLocalText(text)
                await self.reload()
            }
        }

        Task {
            await created.setOnRemoteItemReceived { [weak self] item, channel in
                await self?.handleRemoteItem(item, via: channel)
            }
            await created.start()
            await reload()
            monitor.start()
        }
    }

    func toggleMonitoring() {
        isMonitoring.toggle()
        if isMonitoring {
            monitor.start()
            statusText = "正在自动监听剪贴板"
        } else {
            monitor.stop()
            statusText = "已暂停监听"
        }
    }

    func copyToPasteboard(_ item: ClipItem) {
        guard let text = item.text else { return }
        suppressNextLocalHash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func togglePin(_ item: ClipItem) {
        Task {
            _ = try? await store.togglePin(id: item.id)
            await reload()
        }
    }

    func reload() async {
        items = (try? await coordinator.recentItems(limit: 50)) ?? []
    }

    private func handleRemoteItem(_ item: ClipItem, via channel: SyncChannelKind) async {
        if let text = item.text {
            suppressNextLocalHash = ClipItem.computeHash(kind: .text, text: text, payloadData: nil)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        statusText = "刚通过 \(channel.rawValue.uppercased()) 收到来自 \(item.originDeviceName)"
        await reload()
    }

    private static func loadOrCreateDeviceID() -> String {
        let key = "clipnest.device.id"
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }
}

@main
struct ClipNestMacApp: App {
    @State private var viewModel = MacAppViewModel()

    var body: some Scene {
        MenuBarExtra("剪存", systemImage: "doc.on.clipboard") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("剪存 ClipNest")
                        .font(.headline)
                    Spacer()
                    Button(viewModel.isMonitoring ? "暂停" : "恢复") {
                        viewModel.toggleMonitoring()
                    }
                    .buttonStyle(.borderless)
                }

                Text(viewModel.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                if viewModel.items.isEmpty {
                    Text("暂无剪贴板记录，复制任意内容即可自动收录。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(viewModel.items) { item in
                                HStack(alignment: .top, spacing: 8) {
                                    Button {
                                        viewModel.copyToPasteboard(item)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.displayPreview)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Text("\(item.originDeviceName) · \(item.createdAt.formatted(date: .omitted, time: .shortened))")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        viewModel.togglePin(item)
                                    } label: {
                                        Image(systemName: item.isPinned ? "pin.fill" : "pin")
                                            .foregroundStyle(item.isPinned ? .orange : .secondary)
                                    }
                                    .buttonStyle(.borderless)
                                }
                                .padding(6)
                                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }
                    .frame(maxHeight: 320)
                }

                Divider()

                HStack {
                    Spacer()
                    Button("退出剪存") {
                        NSApplication.shared.terminate(nil)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(12)
            .frame(width: 320)
        }
        .menuBarExtraStyle(.window)
    }
}
