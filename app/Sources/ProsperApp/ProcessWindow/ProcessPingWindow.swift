import AppKit
import StatsCore
import SwiftUI

/// #3180: the Ping windows.
@MainActor
final class ProcessPingWindows: ProcessAddressWindows<ProcessPingModel> {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processPingWindow")
    static let full = "\(most) Ping windows are open. Close one first."
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 530 * scale, height: 300 * scale) }
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 600 * scale, height: 380 * scale) }

    init() {
        super.init(Kind(identifier: Self.themedIdentifier, full: Self.full, frameName: "ProsperProcessPingWindow", minSize: { ProcessPingWindows.contentMinSize(scale: $0) }, usualSize: { ProcessPingWindows.usualSize(scale: $0) },
                        make: { ProcessPingModel($0, ping: $1.ping) }, view: { AnyView(ProcessPingView(model: $0)) }))
    }
}

// MARK: - The view

/// The heading, the graph, which takes all growth, the numbers and the buttons.
struct ProcessPingView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessPingModel

    static let how = "One ping every second, with \(NetPing.contentBytes) bytes."

    var body: some View {
        VStack(spacing: 0) {
            ProcessAddressHeader(found: model.found, how: Self.how, status: model.status)
            VStack(spacing: sz(3)) {
                GeometryReader { space in
                    ProcessFramedGroup(title: model.graph.title, trailing: model.graph.edge(width: space.size.width - 2 * sz(10))) {
                        ProcessGraph(data: model.graph).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                ProcessPingFigures(columns: model.numbers.columns)
            }
            .padding(sz(10))
            ProcessPingBar(model: model)
        }
        .background(SettingsBackground())
    }
}

struct ProcessPingFigures: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let columns: [[ProcessPingNumbers.Line]]

    var body: some View {
        ProcessFramedGroup(title: "Ping statistics") {
            HStack(alignment: .top, spacing: sz(12)) {
                ForEach(columns.indices, id: \.self) { place in
                    VStack(spacing: 0) { ForEach(columns[place], id: \.title) { row($0, isWide: place == 2) } }
                }
            }
        }
    }

    private func row(_ line: ProcessPingNumbers.Line, isWide: Bool) -> some View {
        HStack(spacing: sz(6)) {
            Text(verbatim: line.title + ":").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1)
                .frame(width: sz(isWide ? 88 : 62), alignment: .leading).accessibilityHidden(true)            // the value says it
            ProcessValue(title: line.title, text: line.text, isPlain: true, hint: line.hint)
        }
        .frame(height: sz(18))
    }
}

struct ProcessPingBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessPingModel
    @State private var place = ProcessMenuPlace()

    var body: some View {
        HStack(spacing: sz(8)) {
            switch model.state {
            case .running: ProcessButton(title: "Pause") { model.turn() }.help("Stop pinging. The numbers stay")
            case .paused: ProcessButton(title: "Go On") { model.turn() }.help("Ping again. The numbers go on")
            case .failed: ProcessButton(title: "Try Again") { model.turn() }.help("Ping again. The numbers go on")
            }
            ProcessButton(title: "Copy") { model.copy() }.help("Copy the numbers as text")
            Spacer(minLength: 0)
            ProcessButton(title: "Close") { place.view?.window?.performClose(nil) }.help("Close this window and stop pinging (Escape)")
                .background(ProcessMenuAnchor(place: place))
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}
