import Foundation
import CoreGraphics

//A wide window shows both side panels, a narrow one shows one at a time

enum SidePanel: String, Equatable
{
    case sidebar
    case inspector
}

struct PanelLayout: Equatable
{
    static let WIDE_FROM: CGFloat = 1120

    var wantsSidebar = true
    var wantsInspector = true
    var besideChat = true
    var narrow = false
    var narrowOpen: SidePanel?

    func shows(_ panel: SidePanel) -> Bool
    {
        if panel == .inspector { return besideChat && (narrow ? narrowOpen == .inspector : wantsInspector) }
        guard narrow else { return wantsSidebar }
        //Other screens have no chat settings, so they do not take the sidebar's place
        return narrowOpen == .sidebar || (!besideChat && narrowOpen == .inspector && wantsSidebar)
    }

    mutating func setNarrow(_ value: Bool)
    {
        guard value != narrow else { return }
        narrow = value
        if value { narrowOpen = wantsSidebar ? .sidebar : (wantsInspector ? .inspector : nil) }
        else { narrowOpen = nil }
    }

    mutating func toggle(_ panel: SidePanel)
    {
        if narrow
        {
            narrowOpen = shows(panel) ? nil : panel
        }
        else if panel == .sidebar
        {
            wantsSidebar.toggle()
        }
        else
        {
            wantsInspector.toggle()
        }
    }
}
