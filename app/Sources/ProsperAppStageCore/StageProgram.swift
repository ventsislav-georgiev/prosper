import Darwin
import Foundation

/// #3061: what the program ProsperAppStage was asked to do. Prosper starts it without a word; the rest is for tests and
/// for one try by hand, and only a debug build knows it.
package enum StageProgram: Equatable, Sendable {
    case serve
    #if DEBUG
    /// The made-up display. `anyParent`: without the parent's signature, which a test cannot give.
    case fake(anyParent: Bool)
    /// A REAL display for some seconds, without Prosper.
    case tryDisplay(seconds: Int)
    #endif

    /// nil: refused.
    package static func from(_ arguments: [String]) -> StageProgram? {
        if arguments.isEmpty { return .serve }
        #if DEBUG
        if arguments == ["--fake-display"] { return .fake(anyParent: false) }
        if arguments == ["--fake-display", "--any-parent"] { return .fake(anyParent: true) }
        // scripts/nested-entitlements.sh finds a debug build by this long word. Never shorten or drop it: the compiler puts
        // a short one into the code, where no search finds it as text.
        if arguments.count == 3, arguments[0] == "--try-display", arguments[2] == "--make-a-real-display",
           let seconds = Int(arguments[1]), (1...8).contains(seconds) { return .tryDisplay(seconds: seconds) }
        #endif
        return nil
    }
}

#if DEBUG
/// The try by hand: the server as Prosper would use it, spoken to from this same process. Prints the display list before
/// and after. For the main queue; ends the process.
package enum StageTry {
    package static func run(seconds: Int, maker: any StageDisplayMaking) -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        // Ten seconds in all: then the kernel ends us, and with us the display, even if a call into macOS never returns.
        signal(SIGALRM, SIG_DFL)
        alarm(10)
        let before = list(maker, "before")
        guard let ends = StagePipe.pair() else { print("no socket pair"); exit(1) }
        var me = StagePeer(identifier: "") { getpid() }   // both ends are this process, which is no child of itself
        me.skipsSignature = true
        let server = StageServer(pipe: ends.helper, queue: .main, maker: maker, peer: me, onEnd: { end in
            let after = list(maker, "after")
            print("end: \(end), the displays are \(after == before ? "as before" : "NOT as before")")
            exit(end.rawValue)
        })
        let source = DispatchSource.makeReadSource(fileDescriptor: ends.prosper, queue: .main)
        let box = Box()
        source.setEventHandler {
            guard case .bytes(let bytes) = StagePipe.receive(ends.prosper) else { return }
            box.decoder.push(bytes)
            while let message = try? box.decoder.next() {
                print("helper: \(message)")
                if message == .ask { _ = StagePipe.send(.hello(serial: 0x3061), to: ends.prosper) }
                guard case .ready = message else { continue }
                _ = list(maker, "while it is there")
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { _ = StagePipe.send(.stop, to: ends.prosper) }
            }
        }
        source.resume()
        server.start()
        kept = (server, source)
        StageLoop.run()
    }

    nonisolated(unsafe) private static var kept: Any?   // main queue only
    private final class Box: @unchecked Sendable { var decoder = StageDecoder() }   // main queue only

    private static func list(_ maker: any StageDisplayMaking, _ when: String) -> [StageDisplay] {
        let all = maker.displays().sorted { $0.id < $1.id }
        for d in all {
            print("\(when): id=\(d.id) at \(d.x),\(d.y) size \(d.width)x\(d.height) main=\(d.isMain) mirrored=\(d.isMirrored) vendor=\(d.vendor) product=\(d.product)")
        }
        return all
    }
}
#endif

package enum StageLoop {
    /// The main run loop, for good: macOS tells about displays there, and a program that never turns it keeps an old list.
    package static func run() -> Never {
        RunLoop.main.add(Timer(timeInterval: 86_400, repeats: true) { _ in }, forMode: .default)
        while true { CFRunLoopRun() }
    }
}
