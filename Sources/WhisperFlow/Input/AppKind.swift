import Foundation

/// What sort of app a dictation went into, from its bundle id. Recorded in the
/// usage log only, so the numbers can later say whether chat, email or code
/// wants different treatment. Nothing in the app behaves differently by kind
/// yet: that is a decision for when there is data.
enum AppKind: String, Sendable {
    case email, chat, code, terminal, browser, document, other

    private static let table: [String: AppKind] = [
        "com.apple.mail": .email,
        "com.microsoft.Outlook": .email,

        "com.tinyspeck.slackmacgap": .chat,
        "com.microsoft.teams": .chat,
        "com.microsoft.teams2": .chat,
        "com.apple.MobileSMS": .chat,
        "net.whatsapp.WhatsApp": .chat,
        "desktop.WhatsApp": .chat,
        "com.anthropic.claudefordesktop": .chat,
        "com.openai.chat": .chat,

        "com.apple.dt.Xcode": .code,
        "com.microsoft.VSCode": .code,
        "com.microsoft.VSCodeInsiders": .code,
        "com.todesktop.230313mzl4w4u92": .code, // Cursor

        "com.apple.Terminal": .terminal,
        "com.googlecode.iterm2": .terminal,
        "dev.warp.Warp-Stable": .terminal,
        "com.mitchellh.ghostty": .terminal,

        "com.apple.Safari": .browser,
        "com.google.Chrome": .browser,
        "company.thebrowser.Browser": .browser, // Arc
        "com.microsoft.edgemac": .browser,
        "org.mozilla.firefox": .browser,

        "com.microsoft.Word": .document,
        "com.apple.iWork.Pages": .document,
        "com.apple.Notes": .document,
        "notion.id": .document,
    ]

    static func from(bundleID: String?) -> AppKind {
        guard let bundleID, !bundleID.isEmpty else { return .other }
        if let kind = table[bundleID] { return kind }
        // Every JetBrains IDE shares the prefix (IntelliJ, PyCharm, WebStorm...).
        if bundleID.hasPrefix("com.jetbrains.") { return .code }
        return .other
    }
}
