import AppKit

//The last call the user allowed, and exactly what it may do
struct AllowedFile
{
    var call: ToolCall
    var outcome: Result<FilePlan, FileProblem>
}

@MainActor
extension AppState
{
    func setFileTool(_ on: Bool)
    {
        toolSettings.files.on = on
        if on && toolSettings.files.folders.isEmpty && !chooseFileFolder() { toolSettings.files.on = false }
    }

    @discardableResult
    func chooseFileFolder() -> Bool
    {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder"
        panel.message = "Models will be able to look in this folder, and to save in it when you say yes."
        panel.prompt = "Allow"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return false }
        for folder in panel.urls { toolSettings.files.add(folder) }
        return true
    }

    func removeFileFolder(_ folder: String)
    {
        toolSettings.files.folders.removeAll { $0 == folder }
        if toolSettings.files.folders.isEmpty { toolSettings.files = FileSettings() } //The next folder starts by asking again
    }

    //A call that cannot be done goes on to runFile, which tells the model why
    //Off the main thread, macOS may stop there to ask about a folder
    func approveFile(_ call: ToolCall) async -> ToolDecision
    {
        allowedFile = nil
        if Task.isCancelled { return .deny }
        let settings = toolSettings.files
        let arguments = ToolArguments.parse(call.arguments) ?? .object([:])
        let planned = await Task.detached
        { () -> Result<FilePlan, FileProblem> in
            do { return .success(try FileTools.plan(call.name, arguments: arguments, settings: settings)) }
            catch { return .failure(error as? FileProblem ?? FileProblem(text: error.localizedDescription)) }
        }.value
        if Task.isCancelled { return .deny }
        if case .success(let plan) = planned, plan.mustAsk(toolSettings.files)
        {
            var approval = ToolApproval(call: call, server: AppInfo.name, tool: call.name, prettyArguments: "", review: ArgumentReview())
            approval.file = FileReview(plan)
            guard await put(approval) == .allow else { return .deny }
        }
        allowedFile = AllowedFile(call: call, outcome: planned)
        return .allow
    }

    //Runs what was allowed once and nothing else
    func runFile(_ call: ToolCall) async -> ToolOutcome
    {
        guard let allowed = allowedFile, allowed.call == call else { return ToolOutcome(text: "This was not run.", isError: true) }
        allowedFile = nil
        let (settings, limit) = (toolSettings.files, toolSettings.resultLimitTokens)
        switch allowed.outcome
        {
        case .failure(let problem): return ToolOutcome(text: problem.text, isError: true)
        case .success(let plan): return await Task.detached { FileTools.run(plan, settings: settings, limitTokens: limit) }.value
        }
    }
}
