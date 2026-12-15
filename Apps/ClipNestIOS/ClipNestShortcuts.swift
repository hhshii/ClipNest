import AppIntents

struct ClipNestShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SaveClipboardIntent(),
            phrases: [
                "用\(.applicationName)推送剪贴板",
                "用\(.applicationName)保存剪贴板",
                "存到\(.applicationName)",
            ],
            shortTitle: "推送剪贴板到电脑",
            systemImageName: "arrow.up.doc.on.clipboard"
        )
        AppShortcut(
            intent: PullLatestClipIntent(),
            phrases: [
                "用\(.applicationName)拉取剪贴板",
                "从\(.applicationName)获取电脑剪贴板",
            ],
            shortTitle: "拉取电脑剪贴板",
            systemImageName: "arrow.down.doc.on.clipboard"
        )
    }
}
