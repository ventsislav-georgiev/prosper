import Foundation

// #2712: XrayFold stayed in ProsperApp when XrayTasks.swift moved to ProsperDCH/Xray (it names XrayTab, an app type).

/// #2240: a list group that folds behind its header (#2232's Answered, generalised): its tab's list and its title.
struct XrayFold: Hashable {
    let tab: XrayTab
    let title: String
    init(_ tab: XrayTab, _ title: String) { (self.tab, self.title) = (tab, title) }

    /// The groups that fold, open by default or not (operator 2026-11-30: "make pending and done collapsed by default,
    /// only inprogress to be expanded by default": Dropped too; #2232: Answered collapsed). Kept for the drawer's run, never in defaults.
    static let groups: [XrayFold: Bool] = [XrayFold(.questions, "Answered"): false, XrayFold(.tasks, "In progress"): true,
                                           XrayFold(.tasks, "Pending"): false, XrayFold(.tasks, "Done"): false,
                                           XrayFold(.tasks, "Dropped"): false]
}
