import AppKit

@MainActor
enum CodeActions
{
    //Finds the browser itself, because .html files can be set to open in an editor
    static func open(language: String, code: String) throws
    {
        let file = try CodeFile.keepForBrowser(language: language, code: code, in: AppInfo.pagesFolder)
        guard let address = URL(string: "https://example.com"), let browser = NSWorkspace.shared.urlForApplication(toOpen: address) else
        {
            NSWorkspace.shared.open(file)
            return
        }
        NSWorkspace.shared.open([file], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration())
    }

    //False when the panel was cancelled
    static func save(language: String, code: String) throws -> Bool
    {
        let panel = NSSavePanel()
        panel.title = "Save the code"
        panel.nameFieldStringValue = CodeFile.name(language: language, code: code)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let file = panel.url else { return false }
        try CodeFile.write(code, to: file)
        return true
    }
}
