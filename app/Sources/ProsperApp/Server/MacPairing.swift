import CoreGraphics
import CoreImage
import Foundation
import ProsperEngineKernel
import Security
import SwiftUI

/// #3272: what the iPhone scans or its owner types, both from the one hash given here. On screen only: in no log, and its
/// description does not hold it.
struct MacPairingCode: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// PROSPER-MAC:1:<hash>:<address>:<name>. Never a prosper:// link: a web page could open one. The name is the last part
    /// and may hold ":".
    let text: String
    /// ABCD-EFGH-JKMN-PQRS
    let characters: String

    static let longestName = 64

    init(hash: MacKeyHash, address: String, name: String) {
        var work = OutsideText.Work()
        let name = OutsideText.clean(name, newlines: false, work: &work).prefix(Self.longestName)
        text = "PROSPER-MAC:1:\(hash.text):\(address):\(name)"
        characters = hash.short
    }

    var description: String { "MacPairingCode" }
    var debugDescription: String { description }
}

enum MacPairingText {
    static let notSecret = "This code is not a secret. It lets your iPhone recognize this Mac."
    static let needsApp = "You need a version of Prosper Remote that can scan it."
    static let pairAgain = "New key: pair your iPhone again"
    static let making = "Prosper is making a new key; the new code appears here by itself."

    static let newKeyButton = "Make a New Key\u{2026}"
    static let newKeyTitle = "Make a new key?"
    static let newKeyMessage = "Every iPhone paired with this Mac has to be paired again. Until then it does not connect."
    static let newKeyConfirm = "Make a New Key"

    /// The row's second line in Settings.
    static func row(pairAgain: Bool) -> String {
        pairAgain ? self.pairAgain : "Shows the code that lets your iPhone recognize this Mac."
    }

    /// The sheet's sentence in place of a code; nil when there is one.
    static func missing(_ state: DchTLSState) -> String? {
        switch state {
        case .off: "Remote Terminal is off: turn on \u{201C}Serve sessions over Tailscale\u{201D} in this section to see the code."
        case .starting: "The secure connection is starting; the code appears here by itself."
        case .noAddress: "This Mac has no Tailscale address; the code appears here when Tailscale connects."
        case .portTaken:
            "Another program uses port \(DchSessionServer.tlsPort) on this Mac; the code appears here when the port is free."
        case .notListening(let code):
            "Prosper could not listen on port \(DchSessionServer.tlsPort) and keeps trying; the code appears here when it works\(number(code))."
        case .ready: nil
        case .unavailable: "This build of Prosper cannot make a key; the installed app from the Prosper releases can."
        case .replaced:
            "This Mac had a key and it is gone: the Mac was erased, it was set up from a backup or by Migration Assistant, or the key was lost."
        case .failed(MacKeyRealKeychain.noneInTheEnclave):
            "Prosper found keys of its own but cannot check them; a newer version of Prosper may be needed\(number(MacKeyRealKeychain.noneInTheEnclave))."
        case .failed(let status): "macOS did not give the key right now; Prosper tries again by itself\(number(status))."
        }
    }

    static func notMade(_ status: OSStatus) -> String {
        "Making a new key failed\(number(status)); this is what the Mac has now."
    }

    /// The section's line, the short form of `missing`: nil while all is well, off or only starting. `plain`: the line of
    /// the plain listener, which says the same about the address.
    static func status(_ state: DchTLSState, plain: String?) -> String? {
        switch state {
        case .off, .starting, .ready: nil
        case .noAddress: plain == nil ? "Pair iPhone: no Tailscale address." : nil
        case .portTaken: "Pair iPhone: port \(DchSessionServer.tlsPort) is taken by another program."
        case .notListening(let code): "Pair iPhone: could not listen on port \(DchSessionServer.tlsPort)\(number(code))."
        case .unavailable: "Pair iPhone: this build cannot make a key."
        case .replaced: "Pair iPhone: this Mac's key is gone, a new one is needed."
        case .failed(MacKeyRealKeychain.noneInTheEnclave):
            "Pair iPhone: the keys cannot be checked, a newer Prosper may be needed\(number(MacKeyRealKeychain.noneInTheEnclave))."
        case .failed(let status): "Pair iPhone: no key from macOS right now\(number(status))."
        }
    }

    private static func number(_ code: Int32?) -> String { code.map { " (\($0))" } ?? "" }
}

/// #3272: "Pair iPhone" in Settings, General, Remote Terminal. It follows the server by itself and asks for nothing.
struct MacPairingSheet: View {
    /// Remote Terminal's switch.
    let enabled: Bool
    @ObservedObject var server = DchSessionServer.shared
    var settings: UserDefaults = EngineHost.current.defaults
    /// May ask the network, so off main.
    var macName: @Sendable () -> String = { SupporterStore.deviceName() }
    @State private var name: String?
    /// A new key was asked for in this sheet: the row's line stays until the next opening.
    @State private var asked = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let state = Self.shown(server.tlsState, enabled: enabled, named: name != nil)
        MacPairingCard(state: state, name: name ?? "", making: server.makingKey, failure: server.newKeyFailure,
                       newKey: { asked = true; server.makeNewMacKey() }, done: { dismiss() })
            .onAppear {
                server.forgetNewKeyFailure()
                Self.seen(state, asked: asked, settings: settings)
            }
            .onChange(of: state) { _, now in Self.seen(now, asked: asked, settings: settings) }
            .task {
                let read = macName
                name = await Task.detached { read() }.value
            }
    }

    /// The switch counts before the server has followed it; a code waits for the Mac's name.
    static func shown(_ state: DchTLSState, enabled: Bool, named: Bool) -> DchTLSState {
        guard enabled else { return .off }
        if case .off = state { return .starting }
        if case .ready = state, !named { return .starting }
        return state
    }

    /// The person sees the code: the row's "New key" line has done its work.
    static func seen(_ state: DchTLSState, asked: Bool, settings: UserDefaults) {
        guard case .ready = state, !asked, settings.object(forKey: MacKey.pairAgainSetting) != nil else { return }
        settings.removeObject(forKey: MacKey.pairAgainSetting)
    }
}

/// The sheet's inside, from values alone.
struct MacPairingCard: View {
    let state: DchTLSState
    let name: String
    var making = false
    var failure: OSStatus?
    var newKey: () -> Void = {}
    var done: () -> Void = {}
    @State private var asking = false

    var body: some View {
        VStack(alignment: .leading, spacing: sz(12)) {
            Text("Pair iPhone").font(Neon.font(.headline)).foregroundStyle(Neon.textPrimary)
            if making {
                note("key", MacPairingText.making)
            } else if case .ready(let hash, let address) = state {
                code(MacPairingCode(hash: hash, address: address, name: name))
            } else if let missing = MacPairingText.missing(state) {
                note(state == .starting ? "hourglass" : "exclamationmark.triangle.fill", missing)
            }
            if let failure, !making { note("exclamationmark.triangle.fill", MacPairingText.notMade(failure)) }
            HStack {
                newKeyButton
                Spacer()
                Button("Done", action: done).buttonStyle(.neon).keyboardShortcut(.defaultAction)
            }
        }
        .padding(sz(20))
        .frame(width: sz(420))
        .background(SettingsBackground())
        .alert(MacPairingText.newKeyTitle, isPresented: $asking) {
            Button(MacPairingText.newKeyConfirm, role: .destructive, action: newKey)
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(MacPairingText.newKeyMessage)
        }
    }

    private func code(_ code: MacPairingCode) -> some View {
        VStack(spacing: sz(10)) {
            MacPairingQR(text: code.text)
            Text(verbatim: code.characters)
                .font(Neon.font(17, weight: .semibold, design: .monospaced))
                .foregroundStyle(Neon.textPrimary)
                .textSelection(.enabled)
            VStack(spacing: sz(4)) {
                Text(MacPairingText.notSecret)
                Text(MacPairingText.needsApp)
            }
            .font(Neon.font(12))
            .foregroundStyle(Neon.textSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private func note(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
            Image(systemName: symbol)
                .font(Neon.font(12))
                .foregroundStyle(symbol.hasPrefix("exclamationmark") ? Neon.magenta : Neon.textSecondary)
                .accessibilityHidden(true)
            Text(text)
                .font(Neon.font(12))
                .foregroundStyle(Neon.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    /// Small beside a code; the way on where the key is gone.
    @ViewBuilder private var newKeyButton: some View {
        if state.mayMakeNewKey {
            if state == .replaced {
                Button(MacPairingText.newKeyButton) { asking = true }.buttonStyle(.neon).disabled(making)
            } else {
                Button(MacPairingText.newKeyButton) { asking = true }
                    .buttonStyle(.plain)
                    .font(Neon.font(11))
                    .foregroundStyle(Neon.textSecondary)
                    .disabled(making)
            }
        }
    }
}

/// Dark on light in every theme, each module a whole number of points and drawn as a shape: a small picture made larger
/// gets soft edges.
struct MacPairingQR: View {
    let text: String

    var body: some View {
        if let image = Self.image(text), let modules = MacPairingModules(image) {
            let module = Self.module(modules.side, in: sz(220))
            modules.fill(Color.black, style: FillStyle(antialiased: false))
                .frame(width: CGFloat(modules.side) * module, height: CGFloat(modules.side) * module)
                .padding(Self.quietZone * module)
                .background(Color.white, in: RoundedRectangle(cornerRadius: sz(8), style: .continuous))
                .accessibilityElement()
                .accessibilityLabel("Pairing code for this Mac")
                .accessibilityAddTraits(.isImage)
        }
    }

    /// Modules of light around the code, as the standard asks.
    static let quietZone: CGFloat = 4

    static func module(_ count: Int, in side: CGFloat) -> CGFloat { max(2, (side / CGFloat(max(count, 1))).rounded(.down)) }

    /// One pixel for each module. In memory only.
    static func image(_ text: String) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(output, from: output.extent)
    }
}

/// The dark modules of a square picture with one pixel for each.
struct MacPairingModules: Shape {
    let side: Int
    /// Row by row from the top, side * side of them.
    private let dark: [Bool]

    init?(_ image: CGImage) {
        let side = image.width
        guard side > 0, side == image.height else { return nil }
        var grey = [UInt8](repeating: 255, count: side * side)
        let drawn = grey.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        self.side = side
        dark = grey.map { $0 < 128 }
    }

    nonisolated func path(in rect: CGRect) -> Path {
        let module = rect.width / CGFloat(side)
        return Path { path in
            for row in 0..<side {
                for column in 0..<side where dark[row * side + column] {
                    path.addRect(CGRect(x: rect.minX + CGFloat(column) * module, y: rect.minY + CGFloat(row) * module,
                                        width: module, height: module))
                }
            }
        }
    }
}
