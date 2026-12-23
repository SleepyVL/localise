import SwiftUI

enum Fit: Equatable
{
    case fits
    case partly
    case tooBig
    case loaded
    case unreadable

    init(_ verdict: FitVerdict)
    {
        switch verdict
        {
        case .fitsOnGPU: self = .fits
        case .partlyOnCPU: self = .partly
        case .tooBig: self = .tooBig
        }
    }

    var word: String
    {
        switch self
        {
        case .fits: return "Fits"
        case .partly: return "Partly"
        case .tooBig: return "Too big"
        case .loaded: return "In use"
        case .unreadable: return "Unreadable"
        }
    }

    var colour: Color
    {
        switch self
        {
        case .fits, .loaded: return Theme.good
        case .partly, .unreadable: return Theme.warn
        case .tooBig: return Theme.bad
        }
    }

    //A Mac with shared memory has no separate graphics card to fit on
    func detail(unified: Bool) -> String
    {
        switch self
        {
        case .fits: return unified ? "Fits in this Mac's memory." : "Fits on the graphics card."
        case .partly: return "Some of it runs on the processor, so it will be slower."
        case .tooBig: return "Needs more memory than this Mac can give it."
        case .loaded: return "This model is open."
        case .unreadable: return "This file's header could not be read."
        }
    }
}

extension FitVerdict
{
    var shortLabel: String { Fit(self).word }

    func detail(unified: Bool) -> String
    {
        Fit(self).detail(unified: unified)
    }
}

extension FitBadge
{
    //Nil for a file that cannot be read
    init(runs: RunOutlook?, chip: Bool = false)
    {
        guard let runs else { self.init(fit: .unreadable, chip: chip); return }
        let fit: Fit
        switch runs.verdict
        {
        case .well, .fits: fit = .fits
        case .slowly: fit = .partly
        case .tooBig, .tooBigAsSet: fit = .tooBig
        }
        self.init(fit: fit, chip: chip, detail: runs.reason, word: runs.verdict.words)
    }
}

struct FitBadge: View
{
    var fit: Fit
    var unified = true
    var chip = false
    var detail: String? = nil
    var word: String? = nil //Shown instead of the usual word, the colour stays

    var sentence: String { detail ?? fit.detail(unified: unified) }

    var body: some View
    {
        let shown = word ?? fit.word
        Group
        {
            if chip { Badge(text: shown, colour: fit.colour) }
            else { StatusWord(text: shown, colour: fit.colour, dot: true) }
        }
        .help(sentence)
        .accessibilityLabel("\(shown). \(sentence)")
    }
}
