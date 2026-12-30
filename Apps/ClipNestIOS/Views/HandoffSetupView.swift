import ClipNestCore
import SwiftUI
import WidgetKit

struct HandoffSetupView: View {
    let roomFingerprint: String
    let preferences: AppleSyncPreferences
    let status: SyncRuntimeStatus
    let pairingURI: String
    let onScan: (String) -> Bool
    let onOpenSettings: () -> Void
    let onEnableLAN: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var scanning = false
    @State private var paired = false
    @State private var controlAdded = false

    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    private var hasChannel: Bool {
        preferences.lanEnabled || preferences.cloudKitEnabled || (preferences.relayEnabled && preferences.normalizedRelayURL != nil)
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 14) {
                    HStack(spacing: 12) {
                        Image(systemName: isPhone ? "iphone" : "ipad")
                        Image(systemName: "arrow.left.arrow.right").font(.title3)
                        Image(systemName: "macbook")
                    }
                    .font(.largeTitle.weight(.medium))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)

                    VStack(spacing: 6) {
                        Text("留在当前 App 里接力").font(.headline)
                        Text("在任一端复制，轻点这台设备控制中心的「智能接力」，再到另一端粘贴。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    if !hasChannel {
                        Button(action: onEnableLAN) {
                            Label("开启局域网同步", systemImage: "wifi")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .listRowSeparator(.hidden)
                DisclosureGroup {
                    if hasChannel && !preferences.lanEnabled {
                        Button(action: onEnableLAN) { Label("开启局域网同步", systemImage: "wifi") }
                    }
                    Text("在 Mac 菜单栏打开剪存，开启「复制自动同步」和「自动写入本机剪贴板」。两端连接同一 Wi-Fi，允许本地网络访问和 Mac 上的传入连接。")
                    Text("房间指纹不同？在 Mac 的剪存设置中点「显示配对码」，用这台设备扫码。也可以在两端应用相同的同步口令。")
                    Button { scanning = true } label: {
                        Label("扫描 Mac 配对码", systemImage: "qrcode.viewfinder")
                    }
                    LabeledContent("本机房间指纹") {
                        Text(roomFingerprint).font(.body.monospaced()).textSelection(.enabled)
                    }
                } label: {
                    Label(status.lanConnected ? "已连接局域网设备" : "连接 Mac", systemImage: status.lanConnected ? "checkmark.circle.fill" : "wifi")
                        .foregroundStyle(.primary)
                }
                .font(.subheadline)
                if paired {
                    Label("已配对，房间指纹为 \(roomFingerprint)", systemImage: "checkmark.circle.fill")
                        .font(.subheadline).foregroundStyle(.green)
                }
            }

            Section {
                if controlAdded {
                    Label("已添加「智能接力」", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("下拉控制中心，轻点左上角加号和「添加控制」，搜索「剪存」，选择「智能接力」。", systemImage: "switch.2")
                }
                Button(action: onOpenSettings) {
                    Label("设置粘贴权限", systemImage: "hand.raised")
                }
                DisclosureGroup("找不到「从其他 App 粘贴」？") {
                    Text("在其他 App 复制一段普通文字，先点一次「智能接力」。然后前往「设置 → App → 剪存」，选择「从其他 App 粘贴 → 允许」。")
                }
                .font(.subheadline)
                DisclosureGroup {
                    Text("两边都有新复制时，智能接力会保留两边的内容。可在控制中心添加「发到 Mac」和「从 Mac 取回」，点选需要的方向。")
                } label: {
                    Label("两边都复制了怎么办？", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                }
                .font(.subheadline)
                if isPhone {
                    DisclosureGroup {
                        Text("在系统「设置」中打开「操作按钮」，选「控制」，再选择剪存的「智能接力」。长按操作按钮即可运行。")
                    } label: {
                        Label("操作按钮", systemImage: "button.programmable")
                    }
                }
            } header: {
                Text("一键接力")
            } footer: {
                Text("将「从其他 App 粘贴」设为「允许」，控制才能读取本机内容。前台自动读取可在剪存设置中单独关闭。")
            }
            Section {
                NavigationLink {
                    HandoffAutomationView()
                } label: {
                    Label("打开或切出 App 时自动接力", systemImage: "bolt.horizontal")
                }
            } footer: {
                Text("可以只给常用 App 设置触发条件。")
            }
            Section {
                ShortcutInstallButton(.smart)
                    .buttonStyle(.borderedProminent).controlSize(.large)
                DisclosureGroup {
                    Text("在控制中心轻点「添加控制」，搜索「快捷指令」，添加「运行快捷指令」，再点「选取」指定「剪存接力」。")
                } label: {
                    Label("控制中心", systemImage: "switch.2")
                }
                if isPhone {
                    DisclosureGroup {
                        Text("打开系统「设置」→「辅助功能」→「触控」→「轻点背面」，把轻点两下或三下设为「剪存接力」。")
                    } label: {
                        Label("轻点背面", systemImage: "hand.tap")
                    }
                }
            } header: {
                Text("通过快捷指令接力")
            } footer: {
                Text("也可以由「快捷指令」提供剪贴板内容，首次运行按提示授权。超过 9 MB 的图片会在本机临时归档并解包。")
            }
            Section {
                ShortcutInstallButton(.send)
                ShortcutInstallButton(.pull)
            } header: {
                Text("固定方向")
            } footer: {
                Text("「发到 Mac」发送本机剪贴板。「从 Mac 取回」直接请求对方当前内容，适合重复粘贴。")
            }
        }
        .navigationTitle("快捷接力")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) {
            guard scenePhase == .active, let controls = try? await ControlCenter.shared.currentControls() else { return }
            controlAdded = controls.contains { $0.kind == SmartHandoffIntent.controlKind }
        }
        .sheet(isPresented: $scanning) {
            QRPairingSheet(pairingURI: pairingURI, roomFingerprint: roomFingerprint, initialMode: .scan) { code in
                guard onScan(code) else { return false }
                paired = true
                scanning = false
                return true
            }
        }
    }
}

private struct HandoffAutomationView: View {
    var body: some View {
        Form {
            Section {
                ShortcutInstallButton(.sendChanges)
                if #available(iOS 27.0, *) { HandoffTemplate.sendChanges.editorLink }
            } header: {
                Text("离开时发送")
            } footer: {
                Text("切出指定 App 时，发送有变化的剪贴板内容。")
            }
            Section {
                ShortcutInstallButton(.pullUpdates)
                if #available(iOS 27.0, *) { HandoffTemplate.pullUpdates.editorLink }
            } header: {
                Text("进入时取回")
            } footer: {
                Text("打开指定 App 时，取回对方最近两分钟的新内容。本机有新复制时优先保留。")
            }
            Section("设置触发条件") {
                Label("添加需要的指令，先在「快捷指令」里运行一次，完成授权并记住当前状态。", systemImage: "play.circle")
                if #available(iOS 27.0, *) {
                    Label("编辑已添加的指令，轻点底部「搜索」，再选「自动化」→「App」。", systemImage: "magnifyingglass")
                    Label("选择常用 App。自动发送选关闭时触发，自动取回选打开时触发，按提示允许自动运行。", systemImage: "app.badge.checkmark")
                } else {
                    Label("在「快捷指令」的「自动化」中轻点加号，选择「App」。", systemImage: "plus.circle")
                    Label("选择常用 App，发送选「已关闭」，取回选「已打开」。选「立即运行」并确认对应指令。", systemImage: "app.badge.checkmark")
                }
            }
            if #available(iOS 27.0, *) {
                Section {
                    ShortcutInstallButton(.send)
                    HandoffTemplate.send.editorLink
                } header: {
                    Text("截屏后发送")
                } footer: {
                    Text("给「发到 Mac」添加「截屏」自动化，存储位置选「剪贴板」。截屏存入剪贴板时就会触发。")
                }
            }
            Section {
                Text("自动化读取的是触发时的系统剪贴板，内容可能来自别的 App。请按需选取触发范围。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("自动接力")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private enum HandoffTemplate: String {
    case smart = "剪存接力"
    case send = "发到 Mac"
    case pull = "从 Mac 取回"
    case sendChanges = "剪存自动发送"
    case pullUpdates = "剪存自动取回"

    @MainActor @ViewBuilder var editorLink: some View {
        if let url = URL(string: "shortcuts://open-shortcut?name=\(rawValue)") {
            Link(destination: url) {
                Label("编辑已添加的指令", systemImage: "slider.horizontal.3")
            }
            .accessibilityLabel("编辑已添加的\(rawValue)")
        }
    }

    var symbol: String {
        switch self {
        case .smart: "plus.circle.fill"
        case .send, .sendChanges: "arrow.up.circle"
        case .pull, .pullUpdates: "arrow.down.circle"
        }
    }
}

private struct ShortcutInstallButton: View {
    let template: HandoffTemplate
    @State private var opening = false
    @State private var showFallback = false

    init(_ template: HandoffTemplate) { self.template = template }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                install()
            } label: {
                Label("添加「\(template.rawValue)」", systemImage: template.symbol)
                    .frame(maxWidth: .infinity, alignment: template == .smart ? .center : .leading)
                    .contentShape(Rectangle())
            }
            .disabled(opening)
            if showFallback {
                if let file = bundledFile {
                    ShareLink(item: file) { Label("存储到「文件」后轻点添加", systemImage: "square.and.arrow.up") }
                } else {
                    Text("无法读取快捷指令文件。请在「快捷指令」中搜索「剪存接力」。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var bundledFile: URL? { Bundle.main.url(forResource: template.rawValue, withExtension: "shortcut") }

    private func install() {
        guard let file = bundledFile else { showFallback = true; return }
        opening = true
        // Hand out a disposable copy. Shortcuts may move an imported document.
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(file.lastPathComponent)
        do {
            try Data(contentsOf: file).write(to: target, options: .atomic)
            UIApplication.shared.open(target) { opened in
                opening = false
                showFallback = !opened
            }
        } catch {
            opening = false
            showFallback = true
        }
    }
}
