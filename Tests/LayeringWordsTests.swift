import Foundation

func runLayeringWordsTests()
{
    let folder = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines/macos-x86_64-vulkan")

    //The shipped engine running its own expert tier, with no second engine installed
    func budget() throws -> MemoryBudget
    {
        var manifest = try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: folder.appendingPathComponent("engine.json")))
        var layouts = manifest.architectures?.value?["qwen4exp"]?.value?.layouts?.value ?? []
        for index in layouts.indices { layouts[index].value?.engine = nil }
        manifest.architectures?.value?["qwen4exp"]?.value?.layouts = Lenient(layouts)
        return Engine(manifest: manifest, folder: folder).budget(ramBytes: 64 * MemoryBudget.GIGABYTE, cards: [])
    }

    test("How it runs: every shipped way has a name, a sentence and a speed short enough to show")
    {
        let layouts = try budget().tuning["qwen4exp"]?.layouts ?? []
        expect(layouts.count >= 3)
        for layout in layouts
        {
            expect(!layout.name.isEmpty && !layout.summary.isEmpty, layout.id)
            expect(layout.plainLine.hasPrefix("The ") && !layout.plainLine.contains("expert") && !layout.plainLine.contains("layer"), layout.plainLine)
            expect(layout.speedLine.contains("tokens a second") && layout.speedLine.count < 80, layout.speedLine)
            expect(!layout.speedLine.contains("this Mac"), layout.speedLine)
            expect(layout.speedLine.first?.isLowercase == false, layout.speedLine)
        }
        expectEqual(LayoutTuning(id: "a", name: "A", strategy: .tiered, args: []).speedLine, "", "nothing measured, nothing said")
    }

    test("How it runs: a load laid out on purpose is not marked down, and its sentence is not said twice")
    {
        let info = expertModel()
        for id in [nil, "processor-draft", "card-shared", "tiered"] as [String?]
        {
            let plan = FitCalculator.plan(info: info, budget: try budget(), choices: LoadChoices(contextLength: 8192, layering: id))
            expect(plan.verdict != .tooBig, "\(id ?? "automatic") fits")
            expect(plan.fitsByDesign, "\(id ?? "automatic")")
            expect(!plan.notes.isEmpty && plan.notesBesideChoice.isEmpty, "\(id ?? "automatic"): \(plan.notesBesideChoice)")
            expectEqual(plan.fillsCard, id == "tiered")
        }
        var reduced = FitCalculator.plan(info: info, budget: try budget(), choices: LoadChoices(contextLength: 8192, layering: "tiered"))
        reduced.notes.append("Context reduced")
        expectEqual(reduced.notesBesideChoice, ["Context reduced"])
        let split = FitCalculator.plan(info: info, budget: try budget(), choices: LoadChoices(contextLength: 8192, gpuLayers: 4))
        expect(!split.fitsByDesign)
        reduced.verdict = .tooBig
        expect(!reduced.fitsByDesign && !reduced.fillsCard)
    }
}
