import Foundation
import Metal

//Metal is only used to list the cards, the engine may run on Vulkan

struct GraphicsCard: Equatable
{
    var name: String
    var memoryBytes: UInt64 //On a separate card this is its own memory
    var unified: Bool //Also true for Intel's built-in graphics
    var lowPower: Bool

    static let all: [GraphicsCard] =
    {
        MTLCopyAllDevices().map
        {
            GraphicsCard(name: $0.name, memoryBytes: $0.recommendedMaxWorkingSetSize, unified: $0.hasUnifiedMemory, lowPower: $0.isLowPower)
        }
    }()

    static func separate(among cards: [GraphicsCard]) -> GraphicsCard?
    {
        cards.filter { !$0.unified && !$0.lowPower && $0.memoryBytes > 0 }.max { $0.memoryBytes < $1.memoryBytes }
    }

    static func shared(among cards: [GraphicsCard]) -> GraphicsCard?
    {
        cards.filter { $0.unified && $0.memoryBytes > 0 }.max { $0.memoryBytes < $1.memoryBytes }
    }
}
