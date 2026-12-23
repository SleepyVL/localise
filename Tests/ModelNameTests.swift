import Foundation

func runModelNameTests()
{
    test("Model names: the file name without its joints and its quantisation")
    {
        let names = ["Qwen4-35B-A3B-abliterated-UD-Q4_K_M": "Qwen4 35B A3B abliterated",
                     "Compass-3B-Q4_K_M.gguf": "Compass 3B",
                     "mistral-7b-instruct-v0.2.Q4_K_M.gguf": "mistral 7b instruct v0.2",
                     "Llama_3.3_70B_Instruct_Q5_K_S": "Llama 3.3 70B Instruct",
                     "gpt-oss-20b-mxfp4": "gpt oss 20b",
                     "Heron-4B.i1-IQ4_XS": "Heron 4B",
                     "Lantern-7B-BF16": "Lantern 7B",
                     "Atlas-12B-Q8_0": "Atlas 12B",
                     "Atlas-12B-q4_0_4_8": "Atlas 12B",
                     "Stub-MoE-Q4_K_M-mtp": "Stub MoE mtp",
                     "Atlas-35B-Q4_K_M-00001-of-00003.gguf": "Atlas 35B"]
        for (file, name) in names { expectEqual(ModelNames.readable(file), name) }
    }

    test("Model names: words that tell models apart stay, and nothing is ever empty")
    {
        expectEqual(ModelNames.readable("Qwen4-35B-A3B-Instruct"), "Qwen4 35B A3B Instruct", "Qwen is no quantisation")
        expectEqual(ModelNames.readable("UD-model"), "UD model")
        expectEqual(ModelNames.readable("Q4_K_M.gguf"), "Q4_K_M")
        expectEqual(ModelNames.readable(""), "")
        expectEqual(ModelNames.readable("---"), "---")
    }

    test("Model names: two that would read the same say how they differ")
    {
        expectEqual(ModelNames.readable(["a": "Atlas-12B-Q4_K_M", "b": "Atlas-12B-UD-Q8_0", "c": "Heron-4B-Q4_K_M"]),
                    ["a": "Atlas 12B Q4_K_M", "b": "Atlas 12B UD-Q8_0", "c": "Heron 4B"])
        expectEqual(ModelNames.readable(["a": "Atlas-12B", "b": "Atlas-12B-Q8_0"]), ["a": "Atlas 12B", "b": "Atlas 12B Q8_0"])
        expectEqual(ModelNames.readable(["a": "Atlas-12B-Q8_0", "b": "Atlas_12B-Q8_0"]), ["a": "Atlas-12B-Q8_0", "b": "Atlas_12B-Q8_0"])
        expectEqual(ModelNames.readable([:]), [:])
    }

    test("Model names: two files of one name say who published them, and nothing is ever called the same")
    {
        expectEqual(ModelNames.readable(["a": "Atlas-12B-Q8_0", "b": "Atlas-12B-Q8_0", "c": "Atlas-12B-Q4_K_M"], publishers: ["a": "lab", "b": "harbour", "c": "lab"]),
                    ["a": "Atlas 12B Q8_0, lab", "b": "Atlas 12B Q8_0, harbour", "c": "Atlas 12B Q4_K_M"])
        func model(_ publisher: String, _ repository: String) -> LocalModel
        {
            LocalModel(url: URL(fileURLWithPath: "/m/\(publisher)/\(repository)/Atlas-12B-Q8_0.gguf"), publisher: publisher, repository: repository, fileName: "Atlas-12B-Q8_0.gguf", sizeBytes: 1)
        }
        for models in [[model("lab", "a"), model("harbour", "a")], [model("lab", "a"), model("lab", "b")], [model("lab", "a"), model("lab", "b"), model("harbour", "a")]]
        {
            expectEqual(Set(ModelNames.readable(models).values).count, models.count, "\(ModelNames.readable(models))")
        }
        expectEqual(ModelNames.size(of: "Atlas-12B-UD-Q8_K_XL-00001-of-00003.gguf"), "UD-Q8_K_XL")
        expect(ModelNames.size(of: "Atlas-12B.gguf") == nil)
    }

    test("A model is found by its file, whatever links lead there")
    {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        try files.createDirectory(at: folder.appendingPathComponent("real"), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: folder.appendingPathComponent("real"))
        for name in ["a.gguf", "b.gguf"] { try Data(name.utf8).write(to: folder.appendingPathComponent("real/" + name)) }
        let model = LocalModel(url: folder.appendingPathComponent("link/a.gguf"), publisher: "lab", repository: "a", fileName: "a.gguf", sizeBytes: 1)
        expect(model.isAt(folder.appendingPathComponent("real/a.gguf")))
        expect(model.isAt(folder.appendingPathComponent("link/a.gguf")))
        expect(!model.isAt(folder.appendingPathComponent("real/b.gguf")))
    }

    test("Model names: the search finds a model by either name")
    {
        let model = LocalModel(url: URL(fileURLWithPath: "/m/lab/Atlas-GGUF/Atlas-12B-Instruct-Q4_K_M.gguf"), publisher: "lab", repository: "Atlas-GGUF", fileName: "Atlas-12B-Instruct-Q4_K_M.gguf", sizeBytes: 1)
        for typed in ["Atlas 12B Instruct", "Atlas-12B-Instruct", "atlas-12b-instruct-q4_k_m", "12b q4"] { expectEqual(ModelPicking.filtered([model], by: typed).count, 1, typed) }
    }
}
