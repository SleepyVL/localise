import Foundation

enum Screen: String, CaseIterable, Identifiable
{
    case chat = "Chat"
    case discover = "Find models"
    case models = "My models"
    case tools = "Tools"
    case skills = "Skills"
    case developer = "Engine and log"
    case settings = "Settings"

    var id: String { rawValue }

    var symbol: String
    {
        switch self
        {
        case .chat: return "bubble.left.and.text.bubble.right"
        case .discover: return "magnifyingglass"
        case .models: return "internaldrive"
        case .tools: return "powerplug"
        case .skills: return "book.closed"
        case .developer: return "terminal"
        case .settings: return "gearshape"
        }
    }

    static let listed: [Screen] = [.discover, .models, .tools, .skills]

    //Cmd 1 to 6 in the order above, and Cmd , for settings
    var shortcutKey: Character
    {
        if self == .settings { return "," }
        let index = Screen.allCases.firstIndex(of: self) ?? 0
        return Character(String(index + 1))
    }

    var tip: String { "\(rawValue) (Cmd \(shortcutKey))" }
}
