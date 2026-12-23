import Foundation

//The words shown for the ways a mixture-of-experts model can be run

extension LayoutTuning
{
    var speedLine: String
    {
        if untested { return "Not tried with this kind of model yet" }
        let text = measured.replacingOccurrences(of: " on this Mac", with: "").trimmingCharacters(in: .whitespaces)
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    var plainLine: String
    {
        switch strategy
        {
        case .processor: return "The processor does all the work."
        case .expertsInMemory: return "The graphics card and the processor take turns."
        case .tiered: return "The graphics card and the processor work at the same time."
        }
    }

    var standing: String { untested ? "Untested" : (experimental ? "Experimental" : "") }

    var sentence: String { untested ? "It may fail or give wrong answers. Automatic is the way back. " + summary : summary }
}

extension LoadEstimate
{
    var notesBesideChoice: [String]
    {
        guard let layering else { return notes }
        return notes.filter { $0 != layering.explanation }
    }

    //A layering splits the model on purpose, so it is not a half fit
    var fitsByDesign: Bool { verdict != .tooBig && (layering != nil || strategy == .processorPreferred || strategy == .fromDisk) }

    //An expert tier fills the card on purpose
    var fillsCard: Bool { strategy == .tiered && verdict != .tooBig }
}
