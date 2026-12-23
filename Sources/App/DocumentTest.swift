import SwiftUI
import AppKit

//Run with: LOCALISE_HOME=<folder from Tests/stub_engine.py> Localise --self-test window documents

private final class Drag: NSObject, NSDraggingInfo
{
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("localise-self-test-drag"))
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(_ urls: [URL])
    {
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects(urls as [NSURL])
    }

    func slideDraggedImage(to point: NSPoint) { }
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) { }
    func resetSpringLoading() { }
}

@MainActor
enum DocumentTest
{
    private static func check(_ passed: Bool, _ what: String) { WindowTest.check(passed, what) }
    private static let folder = AppInfo.dataFolder.appendingPathComponent("samples", isDirectory: true)

    //lines: 0 makes a page that is only a picture, like a scan
    static func pdf(_ name: String, pages: Int, lines: Int, last: String = "the end", password: String? = nil) -> URL
    {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let options: [CFString: Any] = password.map { [kCGPDFContextUserPassword: $0, kCGPDFContextOwnerPassword: $0 + "!"] } ?? [:]
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, options as CFDictionary)!
        for page in 1...pages
        {
            context.beginPDFPage(nil)
            if lines == 0, let scan = CGContext(data: nil, width: 60, height: 84, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            {
                scan.setFillColor(gray: 0.6, alpha: 1)
                scan.fill(CGRect(x: 0, y: 0, width: 60, height: 84))
                if let image = scan.makeImage() { context.draw(image, in: box) }
            }
            for line in 0..<lines
            {
                let words = page == pages && line == lines - 1 ? last : "Page \(page), line \(line + 1), of a report on the tides"
                let text = NSAttributedString(string: words, attributes: [.font: NSFont(name: "Times New Roman", size: 12) ?? .systemFont(ofSize: 12)])
                context.textPosition = CGPoint(x: 60, y: 780 - CGFloat(line) * 15)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return write(name, data as Data)
    }

    static func write(_ name: String, _ data: Data) -> URL
    {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try? data.write(to: url)
        return url
    }

    //Uses its own clipboard, never the real one
    private static func paste(_ urls: [URL], _ state: AppState)
    {
        let board = NSPasteboard(name: NSPasteboard.Name("localise-self-test"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.writeObjects(urls as [NSURL])
        state.add(PicturePasteboard.pictures(board))
    }

    private static func read(_ state: AppState) async -> Bool { await SelfTest.wait(30) { state.documentsReading.isEmpty } }
    private static func counted(_ state: AppState) async -> Bool
    {
        await SelfTest.wait(15) { state.documentAdvice != nil && state.attachedDocuments.allSatisfy { state.tokens(of: $0) != nil } }
    }

    private static func light(_ window: NSWindow, _ state: AppState, _ name: String) async
    {
        let before = (NSApp.appearance, state.settings.forceDark)
        state.settings.forceDark = false
        await WindowTest.pause(0.2)
        NSApp.appearance = NSAppearance(named: .aqua)
        await WindowTest.pause(0.5)
        check(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua, "the window is light for \(name)")
        WindowTest.shot(window, name)
        (NSApp.appearance, state.settings.forceDark) = before
        await WindowTest.pause(0.3)
    }

    private static func requests() -> [[String]]
    {
        let files = FileManager.default.enumerator(at: AppInfo.dataFolder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        let record = files.filter { $0.pathExtension == "log" || $0.pathExtension == "txt" }.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.first { $0.contains("documents [") } ?? ""
        return record.split(separator: "\n").compactMap
        { line in
            guard let start = line.range(of: "documents [") else { return nil }
            return JSONValue.parse(String(line[line.index(before: start.upperBound)...]))?.arrayValue?.compactMap(\.stringValue)
        }
    }

    private static func load(_ model: LocalModel, context: Int, _ state: AppState) async -> Bool
    {
        state.updateModelSettings(model.id) { $0.contextLength = context }
        state.begin(model)
        _ = await SelfTest.wait(5) { state.isLoading }
        return await SelfTest.wait(20) { state.loadedModel?.contextLength == context }
    }

    private static func scans(_ window: NSWindow, _ state: AppState) async
    {
        paste([pdf("Scan.pdf", pages: 12, lines: 0)], state)
        _ = await read(state)
        guard let question = state.documentQuestions.first else { return check(false, "a scan is known for one: \(state.documentNotice ?? "nothing said")") }
        await WindowTest.pause(0.4)
        WindowTest.shot(window, "documents-20-scan-seen")
        state.addPages(of: question, 1...12)
        check(await SelfTest.wait(20) { state.attached.count == AppState.MAX_ATTACHED && state.preparingPictures == 0 } && state.pictureNotice?.contains("Only pages 1 to 8") == true, "more pages than fit: \(state.pictureNotice ?? "nothing said")")
        state.attached = []
        state.pictureNotice = nil
        state.addPages(of: question, 11...12)
        check(await SelfTest.wait(20) { state.attached.count == 2 && state.preparingPictures == 0 }, "two of its pages are made pictures")
        check(state.attached.map(\.name) == ["Scan, page 11.jpg", "Scan, page 12.jpg"] && state.documentQuestions.isEmpty, "the ones chosen: \(state.attached.map(\.name))")
        paste([write("notes.md", Data("# Notes\n".utf8))], state)
        _ = await read(state)
        _ = await counted(state)
        await WindowTest.pause(0.4)
        WindowTest.shot(window, "documents-21-scan-added")
        state.draft.text = "What do they show?"
        state.submit()
        check(await SelfTest.wait(20) { WindowTest.lastReply(state).hasPrefix("2 pictures") && !state.isGenerating }, "and the model gets them beside a document: \(WindowTest.lastReply(state))")
        check(state.current?.messages.first?.pictures?.count == 2 && state.current?.messages.first?.documents?.count == 1, "both are kept with the message")
    }

    static func run(_ window: NSWindow, _ state: AppState) async
    {
        guard let model = state.models.first(where: { $0.fileName.hasPrefix("Stub-MoE") }) else { return check(false, "the pretend model is there: make the folder with Tests/stub_engine.py first") }
        _ = await SelfTest.wait(20) { state.engineCapabilities != .unknown }
        guard let screen = window.screen?.visibleFrame else { return }
        window.setFrame(NSRect(x: screen.minX + 20, y: screen.minY + 20, width: min(screen.width - 40, 1280), height: min(screen.height - 40, 820)), display: true)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        state.settings.showInspector = false
        state.screen = .chat
        check(await load(model, context: 4096, state), "the pretend model is loaded with 4,096 tokens")
        state.newConversation()
        if state.loadedModel?.seesPictures == true { return await scans(window, state) }

        let report = pdf("Tides report.pdf", pages: 12, lines: 12, last: "the word is heron")
        let notes = write("notes.md", Data("# Notes\n\nHigh water at noon.\nLow water at six.\n".utf8))
        paste([report, notes], state)
        check(await read(state) && state.attachedDocuments.map(\.name) == ["Tides report.pdf", "notes.md"], "both files are read: \(state.attachedDocuments.map(\.name)) \(state.documentNotice ?? "")")
        try? FileManager.default.removeItem(at: report) //The chat keeps its own copy of the text
        check(await counted(state) && state.documentAdvice?.fit.fits == true, "and counted by the engine: \(String(describing: state.documentAdvice))")
        state.draft.text = "What is the word?"
        await WindowTest.pause(0.4)
        WindowTest.shot(window, "documents-1-attached")
        await light(window, state, "documents-1-attached-light")
        state.submit()
        check(await SelfTest.wait(15) { WindowTest.lastReply(state).contains("ending in heron") && !state.isGenerating }, "the model got all of it: \(WindowTest.lastReply(state))")
        check(state.attachedDocuments.isEmpty && state.draft.text.isEmpty, "the box is empty")
        check(state.current?.messages.first?.documents?.count == 2 && state.current?.messages.first?.content == "What is the word?", "the message keeps its documents and its own words apart")
        await WindowTest.pause(0.4)
        WindowTest.shot(window, "documents-2-sent")
        await light(window, state, "documents-2-sent-light")
        state.draft.text = "And the first page?"
        state.submit()
        _ = await SelfTest.wait(15) { state.current?.messages.count == 4 && !state.isGenerating }
        let sent = requests()
        check(sent.count == 2 && sent[1].count == 2 && sent[1].first == sent[0].first, "turn 2 begins with exactly turn 1 (\(sent.map(\.count)))")
        check(sent.first?.first?.hasPrefix("<document ") == true && sent.first?.first?.hasSuffix("\n\nWhat is the word?") == true, "the documents stand before the question")

        let dropped = write("A very long name for a table of figures that somebody exported on a Tuesday afternoon.csv", Data("town,sales\nBath,12\n".utf8))
        if let box = WindowTest.firstTextView(in: window.contentView) as? ComposerTextView
        {
            let drag = Drag([dropped])
            check(box.draggingEntered(drag) == .copy && box.prepareForDragOperation(drag) && box.performDragOperation(drag), "the message box takes a dropped file")
            _ = await read(state)
            check(state.attachedDocuments.count == 1 && state.draft.text.isEmpty, "as a document, not as the words of its path")
            check(!PicturePasteboard.hasPictures(Drag([folder]).draggingPasteboard), "a folder is left alone")
        }
        else { check(false, "the message box is there") }
        paste([notes, notes], state)
        _ = await read(state)
        check(state.attachedDocuments.count == 2 && state.documentNotice == "notes.md is in this message already.", "the same file twice is taken once: \(state.documentNotice ?? "nothing said")")
        let full = window.frame
        window.setFrame(NSRect(origin: full.origin, size: NSSize(width: LocaliseApp.MIN_WIDTH, height: LocaliseApp.MIN_HEIGHT)), display: true)
        await WindowTest.pause(0.6)
        WindowTest.shot(window, "documents-12-smallest")
        window.setFrame(full, display: true)
        state.attachedDocuments = []
        state.documentNotice = nil

        state.newConversation()
        let long = pdf("Long report.pdf", pages: 60, lines: 14, last: "the word is otter")
        paste([long], state)
        _ = await read(state)
        state.draft.text = "Sum it up"
        state.submit()
        check(await SelfTest.wait(15) { state.documentAdvice?.asked == true } && !state.isGenerating && state.current?.messages.isEmpty == true, "what does not fit is not sent")
        check(!state.waiting.isWaiting && state.draft.text == "Sum it up" && state.attachedDocuments.count == 1, "and stays in the box")
        guard let advice = state.documentAdvice, let document = state.attachedDocuments.first else { return check(false, "there is advice") }
        check(!advice.fit.fits && advice.fit.context == 4096 && advice.fit.needed > 8000 && advice.longer == 16_384, "both numbers are known, and a context that fits: \(advice)")
        check(advice.reading != nil, "how long it takes to read is known from the replies before: \(advice.reading ?? "nothing")")
        await WindowTest.pause(0.4)
        WindowTest.shot(window, "documents-3-too-long")
        await light(window, state, "documents-3-too-long-light")
        let fitting = state.fittingRange(of: document)
        check((fitting?.last ?? 0) > 10 && (fitting?.last ?? 99) < 30, "the pages that would fit are worked out: \(String(describing: fitting))")
        state.choosingPages = document.id
        await WindowTest.pause(0.8)
        for (index, other) in NSApp.windows.filter({ $0 !== window && $0.isVisible && String(describing: Swift.type(of: $0)).contains("Popover") }).enumerated() { WindowTest.shot(other, "documents-4-pages-\(index)") }
        state.choosingPages = nil
        state.setRange(fitting, of: document.id)
        check(await SelfTest.wait(15) { state.documentAdvice?.fit.fits == true }, "those pages fit by the engine's own count: \(String(describing: state.documentAdvice?.fit))")
        await WindowTest.pause(0.3)
        WindowTest.shot(window, "documents-5-some-pages")
        state.setRange(nil, of: document.id)
        _ = await SelfTest.wait(15) { state.documentAdvice?.fit.fits == false }
        state.submit()
        _ = await SelfTest.wait(15) { state.documentAdvice?.asked == true }
        state.loadLonger(16_384, thenSend: true)
        check(state.waiting.isWaiting, "the message waits while the model loads again")
        check(await SelfTest.wait(30) { WindowTest.lastReply(state).contains("ending in otter") && !state.isGenerating } && state.loadedModel?.contextLength == 16_384,
              "and is sent whole with the longer context: \(WindowTest.lastReply(state))")

        _ = await load(model, context: 4096, state)
        state.regenerate()
        _ = await SelfTest.wait(15) { !state.isGenerating }
        check(state.current?.messages.last?.overflow != nil && state.longerContext(for: state.current?.messages.last?.overflow?.promptTokens ?? 0) == 16_384, "a chat that no longer fits says so")
        await WindowTest.pause(0.4)
        WindowTest.shot(window, "documents-6-overflow")

        if let message = state.current?.messages.first(where: { $0.role == .user }), var one = message.documents?.first
        {
            state.editingMessageID = message.id
            await WindowTest.pause(0.4)
            WindowTest.shot(window, "documents-7-editing")
            state.editingMessageID = nil
            one.range = DocumentRange(first: 60, last: 60)
            state.edit(messageID: message.id, newText: message.content, documents: [one])
            check(await SelfTest.wait(15) { WindowTest.lastReply(state).contains("page 60 of 60, ending in otter") && !state.isGenerating }, "an edit sends the pages it chose: \(WindowTest.lastReply(state))")
            state.view(one)
            await WindowTest.pause(1)
            if let sheet = window.attachedSheet { WindowTest.shot(sheet, "documents-8-viewer") } else { check(false, "a click opens the document") }
            state.viewedDocument = nil
            await WindowTest.pause(0.6)
            state.edit(messageID: message.id, newText: "Hello", documents: [])
            _ = await SelfTest.wait(15) { !state.isGenerating }
            check(state.current?.messages.first?.documents == nil, "an edit can take it off")
            state.showVersion(0, of: message.id)
            check(state.current?.messages.first?.documents?.first?.range == nil && state.current?.messages.first?.documents?.count == 1, "and the first version still has all of it")
        }

        state.newConversation()
        paste([write("photo.txt", Data((0..<4000).map { UInt8(truncatingIfNeeded: $0 &* 73 &+ 5) }))], state)
        _ = await read(state)
        check(state.attachedDocuments.isEmpty && state.documentNotice?.contains("is not a text file") == true, "a file that is not text: \(state.documentNotice ?? "nothing said")")
        paste([pdf("Locked.pdf", pages: 2, lines: 3, last: "the word is stoat", password: "open")], state)
        _ = await read(state)
        check(state.documentQuestions.first?.kind == .password(wrong: false), "a password is asked for")
        await WindowTest.pause(0.4)
        WindowTest.shot(window, "documents-9-password")
        if let question = state.documentQuestions.first { state.open(question, password: "nonsense") }
        _ = await SelfTest.wait(10) { state.documentQuestions.first?.kind == .password(wrong: true) }
        check(state.documentQuestions.count == 1, "a wrong one is said")
        if let question = state.documentQuestions.first { state.open(question, password: "open") }
        check(await SelfTest.wait(10) { state.attachedDocuments.first?.text.parts.last?.hasSuffix("stoat") == true } && state.documentQuestions.isEmpty, "and the right one opens it")
        paste([pdf("Scan.pdf", pages: 12, lines: 0)], state)
        _ = await read(state)
        check(state.documentQuestions.first?.kind == .scanned(pages: 12), "a scan is known for one")
        await WindowTest.pause(0.4)
        WindowTest.shot(window, "documents-10-scan")
        await light(window, state, "documents-10-scan-light")
        if let question = state.documentQuestions.first { state.dismiss(question) }
        state.attachedDocuments = []

        let huge = pdf("Huge.pdf", pages: 3000, lines: 45)
        paste([huge], state)
        let going = await SelfTest.wait(15) { (state.documentsReading.first?.done ?? 0) > 20 }
        check(going && !state.canSubmit, "a long file shows how far it is: page \(state.documentsReading.first?.done ?? 0), and Send waits for it")
        WindowTest.shot(window, "documents-11-reading")
        if let reading = state.documentsReading.first { state.stopReading(reading.id) }
        await WindowTest.pause(1)
        check(state.documentsReading.isEmpty && state.attachedDocuments.isEmpty && state.documentTasks.isEmpty && state.documentNotice == nil, "it stops, and leaves nothing behind")

        state.unload()
        paste([notes], state)
        _ = await read(state)
        state.submit()
        check(state.waiting.isWaiting, "a message with only a document waits for its model")
        check(await SelfTest.wait(30) { WindowTest.lastReply(state).contains("notes.md") && !state.isGenerating }, "and goes when it is there: \(WindowTest.lastReply(state))")
        check(state.current?.title == "notes", "the chat is named after the file: \(state.current?.title ?? "")")

        paste([notes], state)
        _ = await read(state)
        state.submit()
        state.attachedDocuments = []
        await WindowTest.pause(1)
        check(state.current?.messages.count == 2 && !state.waiting.isWaiting, "a change to the box while it is counted sends nothing")
        if let id = state.currentID
        {
            let kept = state.conversationStore.documents.folder(of: id)
            check(FileManager.default.fileExists(atPath: kept.path), "the text is kept beside the chat")
            state.deleteConversation(id)
            check(!FileManager.default.fileExists(atPath: kept.path), "and goes with it")
        }
    }
}
