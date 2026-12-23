import Foundation

//Follows the file until the text is edited, then keeps the edit

struct ConfigDraft: Equatable
{
    var text = ""
    private var start = ""

    var edited: Bool { text != start }

    mutating func follow(_ file: String)
    {
        if !edited || text == file { take(file) }
    }

    mutating func take(_ file: String) { (text, start) = (file, file) }

    func isBehind(_ file: String) -> Bool { edited && start != file }
}
