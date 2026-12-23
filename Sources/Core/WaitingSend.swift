import Foundation

//A message sent before a model is ready, which stays in the box until it goes off by itself
//It is handed over once at most, and never lost if something gets in the way

struct WaitingMessage: Equatable
{
    var text: String
    var pictures: [PreparedPicture] = []
    var chat: UUID //Looking at another chat does not move it
    var documents: [PreparedDocument] = []
}

struct WaitingSend: Equatable
{
    enum Event: Equatable
    {
        case loaded(seesPictures: Bool)
        case asking
        case failed
        case stopped
        case edited
        case deleted(UUID)
    }

    enum Step: Equatable
    {
        case nothing
        case send(WaitingMessage)
        case leave
        case leaveForPictures //The model that loaded cannot see its pictures
    }

    private(set) var message: WaitingMessage?

    var isWaiting: Bool { message != nil }

    mutating func hold(_ new: WaitingMessage) -> Bool
    {
        if message != nil { return false }
        message = new
        return true
    }

    mutating func take(_ event: Event) -> Step
    {
        guard let held = message else { return .nothing }
        switch event
        {
        case .asking:
            return .nothing
        case .deleted(let chat) where chat != held.chat:
            return .nothing
        case .loaded(let seesPictures):
            message = nil
            return held.pictures.isEmpty || seesPictures ? .send(held) : .leaveForPictures
        case .failed, .stopped, .edited, .deleted:
            message = nil
            return .leave
        }
    }
}
