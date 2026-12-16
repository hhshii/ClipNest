import ClipNestCore
import SwiftUI
import UIKit

private enum KeyboardFilterTab: String, CaseIterable, Identifiable {
    case all = "全部"
    case pinned = "收藏"

    var id: String { rawValue }
}

@MainActor
@Observable
private final class KeyboardViewModel {
    var items: [ClipItem] = []
    var selectedTab: KeyboardFilterTab = .all
    var toastMessage: String?

    private let store = FileClipStore()
    private var toastTask: Task<Void, Never>?

    var nextExpiration: Date? { items.lazy.compactMap(\.expiresAt).min() }

    func reload() async {
        let tab = selectedTab
        let recent = (try? await store.list(
            limit: 30,
            query: nil,
            pinnedOnly: tab == .pinned
        )) ?? []
        guard !Task.isCancelled, selectedTab == tab else { return }
        let now = Date()
        items = recent.filter { $0.canUseContent(at: now) }
    }

    func discardExpiredItems() {
        let now = Date()
        guard let expiration = nextExpiration, expiration <= now else { return }
        items.removeAll { !$0.canUseContent(at: now) }
    }

    func selectTab(_ tab: KeyboardFilterTab) {
        guard selectedTab != tab else { return }
        selectedTab = tab
        Task {
            await reload()
        }
    }

    func captureClipboard(hasFullAccess: Bool) {
        guard hasFullAccess else {
            showToast("请先在系统设置中开启「允许完全访问」")
            return
        }

        guard let text = UIPasteboard.general.string else {
            showToast("剪贴板暂无可收录文本")
            return
        }
        guard !ClipItem.isExcludedSecretText(text) else {
            showToast("同步密钥不会收录到历史")
            return
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast("剪贴板暂无可收录文本")
            return
        }

        let classified = ContentClassifier.classify(text: text)
        let deviceID = Self.loadOrCreateDeviceID()
        let deviceName = UIDevice.current.name
        let clip = ClipItem(
            kind: classified.kind,
            text: text,
            originDeviceID: deviceID,
            originDeviceName: deviceName,
            tags: classified.tags + ["keyboard"]
        )

        Task {
            do {
                let outcome = try await store.upsert(clip)
                await reload()
                switch outcome {
                case .inserted, .updated:
                    showToast("已收录剪贴板")
                case .ignoredDuplicate:
                    showToast("内容已在剪贴板历史中")
                }
            } catch {
                showToast("收录失败，请稍后重试")
            }
        }
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }

    private static func loadOrCreateDeviceID() -> String {
        let key = "clipnest.device.id"
        let defaults = UserDefaults(suiteName: AppGroupConfig.appGroupID) ?? .standard
        if let existing = defaults.string(forKey: key) {
            return existing
        }
        let fresh = UUID().uuidString
        defaults.set(fresh, forKey: key)
        return fresh
    }
}

/// Custom Keyboard Extension backed by the shared App Group `FileClipStore`.
final class KeyboardViewController: UIInputViewController {
    private let viewModel = KeyboardViewModel()
    private var hostingController: UIHostingController<KeyboardRootView>?
    private var appearanceReloadTask: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()

        let rootView = KeyboardRootView(
            viewModel: viewModel,
            hasFullAccessProvider: { [weak self] in
                self?.hasFullAccess ?? false
            },
            onInsertText: { [weak self] text in
                self?.textDocumentProxy.insertText(text)
            },
            onNextKeyboard: { [weak self] in
                self?.advanceToNextInputMode()
            },
            onDeleteBackward: { [weak self] in
                self?.textDocumentProxy.deleteBackward()
            }
        )

        let host = UIHostingController(rootView: rootView)
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.heightAnchor.constraint(equalToConstant: 260),
        ])
        host.didMove(toParent: self)
        hostingController = host
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        viewModel.discardExpiredItems()
        appearanceReloadTask?.cancel()
        appearanceReloadTask = Task { [viewModel] in
            await viewModel.reload()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        appearanceReloadTask?.cancel()
    }
}

private struct KeyboardRootView: View {
    let viewModel: KeyboardViewModel
    let hasFullAccessProvider: () -> Bool
    let onInsertText: (String) -> Void
    let onNextKeyboard: () -> Void
    let onDeleteBackward: () -> Void

    var body: some View {
        let expiration = viewModel.nextExpiration
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button(action: onNextKeyboard) {
                    Image(systemName: "globe")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 30, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换键盘")

                HStack(spacing: 4) {
                    ForEach(KeyboardFilterTab.allCases) { tab in
                        let isSelected = viewModel.selectedTab == tab
                        Button {
                            viewModel.selectTab(tab)
                        } label: {
                            Text(tab.rawValue)
                                .font(.caption.weight(isSelected ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.18) : Color.clear,
                                    in: Capsule()
                                )
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Color(.tertiarySystemFill), in: Capsule())

                Spacer(minLength: 4)

                Button {
                    viewModel.captureClipboard(hasFullAccess: hasFullAccessProvider())
                } label: {
                    Label("收录剪贴板", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.accentColor, in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button(action: onDeleteBackward) {
                    Image(systemName: "delete.left")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 30, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除")
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            if viewModel.items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: viewModel.selectedTab == .pinned ? "pin.slash" : "doc.on.clipboard")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text(viewModel.selectedTab == .pinned ? "暂无收藏内容" : "暂无剪贴板记录")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(
                        viewModel.selectedTab == .pinned
                            ? "在剪存 App 中置顶常用片段，即可在此快速输入"
                            : "点击右上角「收录剪贴板」或从其他设备同步内容"
                    )
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(viewModel.items) { item in
                            Button {
                                guard item.canUseContent() else {
                                    viewModel.discardExpiredItems()
                                    return
                                }
                                if let text = item.text {
                                    onInsertText(text)
                                    viewModel.showToast("已插入")
                                } else {
                                    viewModel.showToast("当前内容暂不支持键盘直接输入")
                                }
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    if item.kind == .image {
                                        Image(systemName: "photo")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .padding(.top, 2)
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.displayPreview)
                                            .font(.callout)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        HStack(spacing: 4) {
                                            if item.isPinned {
                                                Image(systemName: "pin.fill")
                                                    .foregroundStyle(.orange)
                                            }
                                            Text(item.originDeviceName)
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    Color(.secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 8)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let message = viewModel.toastMessage {
                Text(message)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.toastMessage)
        .task(id: expiration) {
            guard let expiration else { return }
            while expiration > .now, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(expiration.timeIntervalSinceNow), tolerance: .zero)
            }
            guard !Task.isCancelled else { return }
            viewModel.discardExpiredItems()
        }
    }
}
