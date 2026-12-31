import AppKit
import StatsCore
import SwiftUI

/// #3181: the Traceroute windows.
@MainActor
final class ProcessTraceWindows: ProcessAddressWindows<ProcessTraceModel> {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processTraceWindow")
    static let full = "\(most) Traceroute windows are open. Close one first."
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 650 * scale, height: 280 * scale) }
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 820 * scale, height: 420 * scale) }
    /// For the row menu of a hop.
    var openNet: ProcessNetTool.Open = { _, _ in nil }

    init() {
        super.init(Kind(identifier: Self.themedIdentifier, full: Self.full, frameName: "ProsperProcessTraceWindow", minSize: { ProcessTraceWindows.contentMinSize(scale: $0) }, usualSize: { ProcessTraceWindows.usualSize(scale: $0) },
                        make: { ProcessTraceModel($0, tracer: $1.trace(), sets: $1.hopSets?()) }, view: { AnyView(ProcessTraceView(model: $0)) }))
    }

    override func prepare(_ window: ProcessDetailNSWindow, _ model: ProcessTraceModel) {
        window.isAsking = { [weak model] in model.map { $0.list.sets.panel != nil } ?? false }       // #3238
        window.onRefresh = { [weak model] in model?.refresh() }
        model.openNet = { [weak self] in self?.openNet($0, $1) }
    }
}

struct ProcessTraceView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessTraceModel

    static let how = "Four pings of \(NetPing.contentBytes) bytes for each hop, at most \(NetTrace.hopLimit) hops."

    var body: some View {
        VStack(spacing: 0) {
            ProcessAddressHeader(found: model.found, how: Self.how, status: model.status)
            PlainListView(list: model.list, instead: model.instead, status: "", isBare: true)
            ProcessTraceBar(model: model)
        }
        .overlay { ProcessSetLayers(lists: [model.list]) }
        .background(SettingsBackground())
    }
}

struct ProcessTraceBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessTraceModel
    @State private var place = ProcessMenuPlace()

    static let names = "The addresses of the routers are asked of this Mac's DNS server."

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            HStack(spacing: sz(8)) {
                tick("Names of the hops", isOn: model.showsNames, hint: Self.names) { model.setNames($0) }
                Text(Self.names).font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1).accessibilityHidden(true)      // the tick says it
                Spacer(minLength: 0)
            }
            HStack(spacing: sz(8)) {
                tick("Ping Continuously", isOn: model.isContinuous, hint: "Pings every hop again and again. The newest time takes the place of the oldest of the four.") { model.setContinuous($0) }
                Spacer(minLength: 0)
                ProcessButton(title: "Refresh", isOn: model.canRefresh) { model.refresh() }.help("Empty the table and look for the route again (\u{2318}R)")
                ProcessButton(title: "Close") { place.view?.window?.performClose(nil) }.help("Close this window and stop (Escape)")
                    .background(ProcessMenuAnchor(place: place))
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }

    private func tick(_ title: String, isOn: Bool, hint: String, _ set: @escaping @MainActor (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: { set($0) })) { Text(title).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize() }
            .toggleStyle(.checkbox).help(hint)
    }
}
