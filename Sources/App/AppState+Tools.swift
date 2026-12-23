import Foundation

struct ToolApproval: Identifiable, Equatable
{
    let id = UUID()
    var call: ToolCall
    var server: String
    var tool: String
    var prettyArguments: String
    var review: ArgumentReview //Anything hidden in the arguments is made visible
    var description: String //Written by the server, so not to be trusted
    var serverDetail: String
    var route: ToolRoute?
    var file: FileReview?

    init(call: ToolCall, server: String, tool: String, prettyArguments: String, review: ArgumentReview? = nil,
         description: String = "", serverDetail: String = "", route: ToolRoute? = nil)
    {
        self.call = call
        self.server = server
        self.tool = tool
        self.prettyArguments = prettyArguments
        self.description = description
        self.serverDetail = serverDetail
        self.route = route
        if let review { self.review = review }
        else if case .ok(let read) = ArgumentReview.read(call.arguments) { self.review = read }
        else { self.review = ArgumentReview() }
    }
}

enum ApprovalChoice
{
    case allowOnce
    case alwaysAllow
    case deny
}

@MainActor
extension AppState
{
    //Every MCP call asks first unless that exact tool on that server is always allowed and unchanged
    //Skills only read the user's own files, so they never ask
    func approve(_ call: ToolCall) async -> ToolDecision
    {
        if FileTools.handles(call.name, settings: toolSettings.files) { return await approveFile(call) }
        if SkillPrompt.handles(call.name, skills: enabledSkills) { return .allow }
        if Task.isCancelled { return .deny } //Stop was pressed

        //Fixed here and never looked up again, so what was approved is what runs
        let route = mcp.admit(call.name)
        switch ToolGate.verdict(name: call.name, arguments: call.arguments, route: route, settings: toolSettings)
        {
        case .refuse(let reason):
            //Nothing runs, the model is only told why
            mcp.refuse(call.name, because: reason)
            return .allow
        case .run:
            return .allow
        case .ask(let route, let review):
            let approval = ToolApproval(call: call, server: route.server.name, tool: route.tool.name,
                                        prettyArguments: review.value.text(pretty: true), review: review,
                                        description: route.tool.description, serverDetail: AppState.describe(route.server), route: route)
            let decision = await put(approval)
            if decision == .deny { mcp.withdraw(call.name) }
            return decision
        }
    }

    func put(_ approval: ToolApproval) async -> ToolDecision
    {
        await withTaskCancellationHandler
        {
            await withCheckedContinuation
            { (continuation: CheckedContinuation<ToolDecision, Never>) in
                resolveApproval(.deny) //An older question left open counts as a no
                if Task.isCancelled
                {
                    continuation.resume(returning: .deny)
                    return
                }
                approvalContinuation = continuation
                pendingApproval = approval
            }
        }
        onCancel:
        {
            //Stop answers no
            Task { @MainActor in self.resolveApproval(.deny, only: approval.id) }
        }
    }

    //The only place that may add to the always allowed list
    func resolveApproval(_ choice: ApprovalChoice, only id: UUID? = nil)
    {
        guard let approval = pendingApproval, let continuation = approvalContinuation else { return }
        if let id, approval.id != id { return }
        if choice == .alwaysAllow, let route = approval.route
        {
            toolSettings.allowAlways(route)
        }
        if choice == .alwaysAllow, approval.file?.canAlways == true { toolSettings.files.saveWithoutAsking = true }
        pendingApproval = nil
        approvalContinuation = nil
        continuation.resume(returning: choice == .deny ? .deny : .allow)
    }

    //Leaves out the arguments, which can hold keys
    static func describe(_ server: MCPConfig.Server) -> String
    {
        if server.isRemote
        {
            guard let url = URL(string: server.url ?? ""), let host = url.host else { return "Network server" }
            return "Network server at \(host)"
        }
        return "Local program: \(MCPSecrets.program(server.command ?? ""))"
    }

    //Returns an error message, or nil if it saved
    func saveMCP(text: String) -> String?
    {
        do
        {
            let config = try MCPConfig.parse(text)
            try config.save()
            mcpConfig = config
            Task { await mcp.apply(config) }
            return nil
        }
        catch
        {
            return error.localizedDescription
        }
    }

    func addServers(_ pasted: String, name: String) -> Result<String, MCPAddingProblem>
    {
        do
        {
            let theirs = try MCPAdding.read(pasted, name: name)
            var config = mcpConfig
            let said = try MCPAdding.outcome(added: config.merge(theirs), among: theirs.servers, isBlock: MCPAdding.isBlock(pasted))
            return saveMCP(text: config.text).map { .failure(MCPAddingProblem(text: $0)) } ?? .success(said)
        }
        catch let problem as MCPAddingProblem { return .failure(problem) }
        catch { return .failure(MCPAddingProblem(text: error.localizedDescription)) }
    }

    func setServer(_ name: String, enabled: Bool)
    {
        var config = mcpConfig
        config.setDisabled(!enabled, server: name)
        try? config.save()
        mcpConfig = config
        Task { await mcp.apply(config, retryFailed: false) }
    }

    func setTool(_ tool: String, server name: String, enabled: Bool)
    {
        var config = mcpConfig
        config.setTool(tool, enabled: enabled, server: name)
        try? config.save()
        mcpConfig = config
        Task { await mcp.apply(config, retryFailed: false) }
    }

    func restartServer(_ name: String)
    {
        Task { await mcp.restart(name) }
    }

    func removeAlwaysAllowed(_ entry: AllowedTool)
    {
        toolSettings.forget(server: entry.server, tool: entry.tool)
    }

    func setResultLimit(_ tokens: Int)
    {
        toolSettings.resultLimitTokens = max(0, tokens)
    }

    var toolTokenCost: Int
    {
        let active = mcpStates.filter { $0.status == .running }
        let definitions = active.reduce(0) { $0 + TokenEstimate.server($1) }
            + FileTools.tokenEstimate(toolSettings.files)
        return definitions == 0 ? 0 : definitions + TokenEstimate.TOOLS_PREAMBLE_TOKENS
    }

    //Drops an always allow when its tool or server has changed
    func toolStatesChanged()
    {
        var settings = toolSettings
        let dropped = settings.dropStale(mcpStates)
        guard !dropped.isEmpty else { return }
        toolSettings = settings
        let names = dropped.map { "\($0.tool) on \($0.server)" }.joined(separator: ", ")
        toolNotice = "Will ask again for \(names): the tool or its server is not what you allowed."
    }

    func toolSettingsChanged()
    {
        toolSettings.save()
        mcp.resultLimitTokens = toolSettings.resultLimitTokens
    }
}
