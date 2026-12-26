import SwiftUI
import UIKit

/// Reuse the Mac app's artwork. Never ask a server for an icon while reading a conversation.
struct AgentIcon: View {
    let provider: String
    var model = ""
    var size: CGFloat = 18

    private var name: String? {
        switch provider {
        case "claude": "Claude"
        case "codex": "Codex"
        case "deepseek": "DeepSeek"
        case "grok": "Grok"
        case "agy": model.localizedCaseInsensitiveContains("gemini") ? "Gemini" : "Antigravity"
        default: nil
        }
    }

    private var symbol: String {
        switch provider {
        case "claude": "sun.max.fill"
        case "codex": "chevron.left.forwardslash.chevron.right"
        case "agy": "sparkles"
        case "grok": "circle.lefthalf.filled"
        case "deepseek": "water.waves"
        default: "cpu"
        }
    }

    var body: some View {
        Group {
            if let name, let artwork = UIImage(named: "Quota" + name) {
                Image(uiImage: artwork)
                    .renderingMode(provider == "grok" ? .template : .original)
                    .resizable().interpolation(.high).scaledToFit()
                    .foregroundStyle(.primary)
            } else {
                Image(systemName: symbol).resizable().scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
