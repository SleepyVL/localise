import SwiftUI

//A graphics card and normal memory are shown apart, because passing the card's limit ruins the speed

struct MemoryBreakdown: View
{
    var estimate: LoadEstimate
    var budget: MemoryBudget

    var body: some View
    {
        let context = "The chat (\(Figures.count(estimate.contextLength)) tokens)"
        VStack(alignment: .leading, spacing: 0)
        {
            //With nothing on the card it is all one pool, even on a Mac that has a card
            if budget.unified || budget.processorOnly || estimate.strategy.nothingOnCard
            {
                KeyValueRow(label: estimate.strategy == .fromDisk ? "Model, the part in memory" : "Model", value: ByteText.string(estimate.weightsBytes))
                KeyValueRow(label: context, value: ByteText.string(estimate.contextBytes))
                KeyValueRow(label: "Working memory", value: ByteText.string(estimate.overheadBytes))
                pictures(shown: true)
                Hairline().padding(.vertical, Theme.SPACE.xs)
                let limit = budget.unified ? budget.gpuBytes : budget.ramLimitBytes
                total("Needed", budget.unified ? estimate.gpuBytes : estimate.ramBytes, of: limit,
                      colour: estimate.fitsByDesign ? Theme.good : Theme.colour(for: estimate.verdict))
            }
            else
            {
                SectionTitle(text: "Graphics card").frame(height: Theme.VALUE_ROW)
                KeyValueRow(label: "Model", value: ByteText.string(estimate.gpuWeightsBytes))
                KeyValueRow(label: context, value: ByteText.string(estimate.gpuContextBytes))
                KeyValueRow(label: "Working memory", value: ByteText.string(estimate.gpuWorkingBytes))
                pictures(shown: estimate.pictures?.onCard == true)
                Hairline().padding(.vertical, Theme.SPACE.xs)
                total("Needed", estimate.gpuBytes, of: budget.gpuBytes, colour: estimate.gpuBytes > budget.gpuBytes ? Theme.bad : Theme.good)
                    .help(reserveHelp)
                SectionTitle(text: "Normal memory").frame(height: Theme.VALUE_ROW).padding(.top, Theme.SPACE.m)
                pictures(shown: estimate.pictures?.onCard == false)
                total("Needed", estimate.ramBytes, of: budget.ramLimitBytes, colour: estimate.ramBytes > budget.ramLimitBytes ? Theme.bad : Theme.good)
            }
            Text("Out of the room a model may use here, which is less than all there is.").font(Theme.caption).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.top, Theme.SPACE.s)
        }
        .help(sourceHelp)
    }

    @ViewBuilder
    private func pictures(shown: Bool) -> some View
    {
        if shown, let plan = estimate.pictures
        {
            KeyValueRow(label: "Reading pictures", value: ByteText.string(plan.totalBytes))
                .help("The picture file, \(ByteText.string(plan.fileBytes)), and \(ByteText.string(plan.workingBytes)) to work in. \(plan.reason)")
        }
    }

    private var sourceHelp: String
    {
        estimate.figureSource.isEmpty ? "" : "The context and working memory figures were measured with this engine. Measured on: \(estimate.figureSource)."
    }

    private var reserveHelp: String
    {
        guard budget.cardBytes > budget.gpuBytes else { return "" }
        return "The rest of the card's \(PlainWords.mac(budget.cardBytes)) is kept free for the screen."
    }

    @ViewBuilder
    private func total(_ label: String, _ bytes: UInt64, of limit: UInt64, colour: Color) -> some View
    {
        VStack(spacing: Theme.SPACE.xs)
        {
            KeyValueRow(label: label, value: Figures.bytes(bytes, of: limit), strong: true, valueColour: colour)
            ProgressLine(fraction: limit > 0 ? Double(bytes) / Double(limit) : 1, colour: colour, height: 4)
        }
    }
}
