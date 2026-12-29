import Foundation
import Security

/// #3072: collects ProgramFacts, read-only, on a queue of its own and within `limit`. What cannot be read stays
/// `.unreadable`, also a signature that takes longer; a longer look at the parts is `tookTooLong`. ProgramVerdict lets
/// neither through.
package struct ProgramReader: Sendable {
    /// What the reader is about to open: the program's own signature, or one more file of its bundle.
    enum Step { case signature, part }
    package var ourTeam: String?
    package var person: uid_t
    package var limit: TimeInterval
    /// Where programs with this bundle id are installed (the app asks NSWorkspace). Called on the reader's queue, for each
    /// of the program's names.
    package var installed: @Sendable (_ bundleID: String) -> [URL]
    /// Whether a program without a maker is asked for its parts and for installed copies. Without: `parts` stays nil, which
    /// ProgramVerdict calls unreadable, unless a list, the session or the user says no before. #3299: off in the root helper.
    package var looksFurther: Bool
    /// For tests: called before each step, on the reader's queue.
    var before: @Sendable (Step) -> Void = { _ in }

    package init(ourTeam: String?, person: uid_t, limit: TimeInterval = 15, looksFurther: Bool = true,
                 installed: @escaping @Sendable (String) -> [URL]) {
        (self.ourTeam, self.person, self.limit, self.looksFurther, self.installed) = (ourTeam, person, limit, looksFurther, installed)
    }

    /// The running program an audit token names. The token names one start of it, so a reused process number is not found.
    package func facts(running token: Data, session: ProgramFacts.Session) async -> ProgramFacts {
        var empty = ProgramFacts(ourTeam: ourTeam, person: person, session: session)
        empty.user = Self.user(of: token, person: person)
        return await answer(empty) { [empty] end, note in read(running: token, empty, until: end, note) }
    }

    /// A program on disk that `person` would start.
    package func facts(file: URL, session: ProgramFacts.Session) async -> ProgramFacts {
        let empty = ProgramFacts(ourTeam: ourTeam, person: person, session: session)
        return await answer(empty) { end, note in
            let (known, main) = Self.read(file: file, empty)
            var facts = known
            facts.user = Self.user(ofFile: main, person: person)
            return further(facts, main: main, until: end, note)
        }
    }

    // MARK: the time limit

    private static let work = DispatchQueue(label: "eu.illegible.prosper.program-reader", attributes: .concurrent)
    private static let clock = DispatchQueue(label: "eu.illegible.prosper.program-reader-clock")

    /// `read` notes what the clock shall answer with from then on, whatever hangs afterwards.
    private func answer(_ late: ProgramFacts,
                        _ read: @escaping @Sendable (DispatchTime, (ProgramFacts) -> Void) -> ProgramFacts) async -> ProgramFacts {
        let end = DispatchTime.now() + limit
        return await withCheckedContinuation { waiting in
            let once = Once(waiting, late: late)
            Self.work.async {
                before(.signature)
                once.give(read(end, once.note))
            }
            Self.clock.asyncAfter(deadline: end) { once.give(nil) }
        }
    }

    /// The first answer counts; a later one is dropped.
    private final class Once: @unchecked Sendable {   // `waiting` and `late` only under the lock
        private let lock = NSLock()
        private var waiting: CheckedContinuation<ProgramFacts, Never>?
        private var late: ProgramFacts
        init(_ waiting: CheckedContinuation<ProgramFacts, Never>, late: ProgramFacts) { (self.waiting, self.late) = (waiting, late) }
        func note(_ facts: ProgramFacts) { lock.withLock { late = facts } }
        /// nil: the time is up.
        func give(_ facts: ProgramFacts?) {
            let (first, answer) = lock.withLock { defer { waiting = nil }; return (waiting, facts ?? late) }
            first?.resume(returning: answer)
        }
    }

    // MARK: reading

    private func read(running token: Data, _ empty: ProgramFacts, until end: DispatchTime, _ note: (ProgramFacts) -> Void) -> ProgramFacts {
        var facts = empty
        var found: SecCode?
        guard token.count == MemoryLayout<audit_token_t>.size,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: token as NSData] as CFDictionary, [], &found) == errSecSuccess,
              let code = found else { return facts }
        // SecCodeCopySigningInformation takes running code too; only then it gives the kernel's status.
        let view = unsafeBitCast(code, to: SecStaticCode.self)
        guard let info = Self.information(view, more: kSecCSDynamicInformation),
              let status = (info[kSecCodeInfoStatus as String] as? NSNumber)?.uint32Value else { return facts }
        facts.isPlatform = status & 0x0400_0000 != 0   // kSecCodeStatusPlatform
        let check = SecCodeCheckValidity(code, [], nil)
        guard check == errSecCSStaticCodeChanged else {
            Self.take(info, view, into: &facts)
            facts.signature = Self.signature(check, team: facts.team) { SecCodeCheckValidity(code, [], $0) }
            return further(facts, main: Self.mainProgram(info), until: end, note)
        }
        // `info` tells of the new file, and Security does not say who signed the running one. The kernel does know (#3085):
        // csops_audittoken, op 14 its team and op 17 the kind of its signature, not in the public SDK. We do not ask it:
        // unreadable until it is started again. Should this have to become a question, that call is the way.
        facts.isReplaced = true
        facts.path = Self.path(view)
        facts.identifier = Self.kernelIdentifier(token)
        return facts
    }

    private static func read(file: URL, _ empty: ProgramFacts) -> (ProgramFacts, main: String?) {
        var facts = empty
        var found: SecStaticCode?
        guard SecStaticCodeCreateWithPath(file.resolvingSymlinksInPath() as CFURL, [], &found) == errSecSuccess, let code = found,
              let info = information(code) else { return (facts, nil) }
        take(info, code, into: &facts)
        facts.isPlatform = (info[kSecCodeInfoPlatformIdentifier as String] as? NSNumber)?.intValue ?? 0 != 0
        // Without the resources, as macOS checks a running program: a mod in a game's folder does not take its maker away.
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSCheckAllArchitectures)
        facts.signature = signature(SecStaticCodeCheckValidity(code, flags, nil), team: facts.team) {
            SecStaticCodeCheckValidity(code, flags, $0)
        }
        return (facts, mainProgram(info))
    }

    /// What only a program without a maker is asked for: its parts, and whether the maker's own copy is installed. From `end`
    /// on the clock answers with what is noted here, and so does this.
    func further(_ known: ProgramFacts, main: String?, until end: DispatchTime, _ note: (ProgramFacts) -> Void) -> ProgramFacts {
        guard looksFurther, known.maker == nil, !known.isPlatform, known.signature != .unreadable, let path = known.path else { return known }
        var facts = known, late = known
        late.tookTooLong = true
        note(late)
        facts.parts = parts(in: path, except: main, until: end)
        if DispatchTime.now() >= end { return late }
        if !known.names.isEmpty {
            let copies = known.names.flatMap(installed).map { Self.read(file: $0, ProgramFacts(ourTeam: nil, person: person, session: .none)).0 }
            facts.makersCopyInstalled = copies.contains { $0.maker != nil || $0.isPlatform } ? true
                : copies.contains { $0.signature == .unreadable } ? nil : false
        }
        return facts
    }

    private static func take(_ info: [String: Any], _ code: SecStaticCode, into facts: inout ProgramFacts) {
        facts.path = path(code)
        facts.identifier = info[kSecCodeInfoIdentifier as String] as? String
        facts.team = info[kSecCodeInfoTeamIdentifier as String] as? String
        facts.codeHash = info[kSecCodeInfoUnique as String] as? Data
        facts.entitlements = entitlements(info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:])
        let plist = info[kSecCodeInfoPList as String] as? [String: Any] ?? [:]
        facts.links = links(plist)
        facts.bundleID = plist["CFBundleIdentifier"] as? String ?? facts.path.flatMap(bundleID(at:))
    }

    // MARK: the pieces

    static func signature(_ check: OSStatus, team: String?, fits: (SecRequirement) -> OSStatus) -> ProgramFacts.Signature {
        switch check {
        case errSecSuccess:
            guard let team, !team.isEmpty else { return .valid }
            guard let maker = makersRequirement(team), let account = accountsRequirement(team) else { return .invalid }
            switch fits(maker) {
            case errSecSuccess: return .valid
            case errSecCSReqFailed: break
            default: return .unreadable
            }
            return switch fits(account) {
            case errSecSuccess: .development
            case errSecCSReqFailed: .invalid   // it names a team that did not sign it
            default: .unreadable
            }
        case errSecCSUnsigned: return .unsigned
        case errSecCSGuestInvalid, errSecCSSignatureFailed, errSecCSSignatureInvalid, errSecCSBadResource,
             errSecCSResourcesNotSealed, errSecCSInfoPlistFailed, errSecCSBadNestedCode: return .invalid
        default: return .unreadable
        }
    }

    /// Signed by `team` with its Developer ID (6.1.13), or by the App Store, for the Mac (6.1.9) or for iPhone and iPad
    /// (6.1.3): Apple signs those again, its certificate names no team, and the team in the signature is then Apple's word.
    /// Apple's other certificates do not count: any Apple account gets one for development.
    static func makersRequirement(_ team: String) -> SecRequirement? {
        requirement(team) { "(\($0) and certificate leaf[field.1.2.840.113635.100.6.1.13] exists)"
            + " or certificate leaf[field.1.2.840.113635.100.6.1.9] exists or certificate leaf[field.1.2.840.113635.100.6.1.3] exists" }
    }

    /// Signed by `team` with any certificate from Apple.
    static func accountsRequirement(_ team: String) -> SecRequirement? { requirement(team) { $0 } }

    private static func requirement(_ team: String, _ rule: (_ byTeam: String) -> String) -> SecRequirement? {
        guard !team.isEmpty, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        var requirement: SecRequirement?
        let text = "anchor apple generic and (\(rule("certificate leaf[subject.OU] = \"\(team)\"")))"
        return SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess ? requirement : nil
    }

    static func entitlements(_ all: [String: Any]) -> Set<ProgramFacts.Entitlement> {
        var found: Set<ProgramFacts.Entitlement> = []
        if all["com.apple.developer.endpoint-security.client"] as? Bool == true { found.insert(.endpointSecurity) }
        let network = all["com.apple.developer.networking.networkextension"] as? [String] ?? []
        if network.contains(where: { $0.hasPrefix("content-filter-provider") }) { found.insert(.networkFilter) }
        return found
    }

    /// #3152: by the links an Info.plist declares. What is no link there is passed over, and hides none beside it.
    static func links(_ plist: [String: Any]) -> Set<ProgramFacts.Link> {
        var links: Set<ProgramFacts.Link> = []
        for case let type as [String: Any] in plist["CFBundleURLTypes"] as? [Any] ?? [] {
            for case let scheme as String in type["CFBundleURLSchemes"] as? [Any] ?? [] {
                switch scheme.lowercased() {
                case "http", "https": links.insert(.web)
                case "mailto": links.insert(.mail)
                default: break
                }
            }
        }
        return links
    }

    /// The user in an audit token (effective: its second value, real: its fourth); of two, the one who is not `person`.
    static func user(of token: Data, person: uid_t) -> uid_t? {
        guard token.count == MemoryLayout<audit_token_t>.size else { return nil }
        let (effective, real) = token.withUnsafeBytes {
            ($0.loadUnaligned(fromByteOffset: 4, as: uid_t.self), $0.loadUnaligned(fromByteOffset: 12, as: uid_t.self))
        }
        return effective == person ? real : effective
    }

    /// The user a program on disk would run as; nil when its file cannot be asked.
    static func user(ofFile path: String?, person: uid_t) -> uid_t? {
        var file = stat()
        guard let path, stat(path, &file) == 0 else { return nil }
        return user(mode: file.st_mode, owner: file.st_uid, person: person)
    }

    /// With the setuid bit the owner, whoever starts it.
    static func user(mode: mode_t, owner: uid_t, person: uid_t) -> uid_t { mode & S_ISUID != 0 ? owner : person }

    private static func kernelIdentifier(_ token: Data) -> String? {
        var value = audit_token_t()
        withUnsafeMutableBytes(of: &value) { _ = token.copyBytes(to: $0) }
        guard let task = SecTaskCreateWithAuditToken(nil, value) else { return nil }
        return SecTaskCopySigningIdentifier(task, nil) as String?
    }

    private static func information(_ code: SecStaticCode, more: UInt32 = 0) -> [String: Any]? {
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation | more)
        guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess else { return nil }
        return info as? [String: Any]
    }

    private static func path(_ code: SecStaticCode) -> String? {
        var url: CFURL?
        guard SecCodeCopyPath(code, [], &url) == errSecSuccess, let url else { return nil }
        return realPath((url as URL).path)
    }

    private static func mainProgram(_ info: [String: Any]) -> String? {
        (info[kSecCodeInfoMainExecutable as String] as? URL).flatMap { realPath($0.path) }
    }

    private static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// For a bundle without a signature, whose Info.plist Security does not give. The first place that gives an id counts, and
    /// one that cannot be used is passed over: an id can only add a reason to say no or to ask.
    static func bundleID(at path: String) -> String? {
        for place in ["Contents/Info.plist", "Info.plist"] {
            guard let data = smallFile(path + "/" + place),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let id = plist["CFBundleIdentifier"] as? String else { continue }
            return id
        }
        return nil
    }

    /// #3299: the root helper reads this too, and the program chose what lies there: a regular file of 1 MB at most, no link,
    /// and no waiting for a pipe.
    private static func smallFile(_ path: String) -> Data? {
        let most = 1 << 20, file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var facts = stat()
        guard fstat(file, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG, facts.st_size <= most else { return nil }
        return try? FileHandle(fileDescriptor: file, closeOnDealloc: false).read(upToCount: most)
    }

    /// Every signed program and library in the bundle but its main program; nil when one cannot be read, or in time. Links are
    /// not followed.
    private func parts(in root: String, except main: String?, until end: DispatchTime) -> [ProgramFacts.Part]? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isFolder) else { return nil }
        guard isFolder.boolValue else { return [] }
        var failed = false
        guard let files = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isRegularFileKey],
                                                         errorHandler: { _, _ in failed = true; return false }) else { return nil }
        var parts: [ProgramFacts.Part] = []
        for case let file as URL in files {
            guard DispatchTime.now() < end else { return nil }
            before(.part)
            guard let isFile = try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile else { return nil }
            guard isFile else { continue }
            guard let isCode = Self.isCode(file.path) else { return nil }
            guard isCode, main == nil || Self.realPath(file.path) != main else { continue }
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code, let info = Self.information(code) else { return nil }
            guard let identifier = info[kSecCodeInfoIdentifier as String] as? String else { continue }   // unsigned
            parts.append(.init(identifier: identifier, team: info[kSecCodeInfoTeamIdentifier as String] as? String))
        }
        return failed ? nil : parts
    }

    /// Whether the file begins as a Mach-O file does; nil when it cannot be read.
    private static func isCode(_ path: String) -> Bool? {
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var head = [UInt8](repeating: 0, count: 8)
        let count = Foundation.read(file, &head, 8)
        guard count >= 0 else { return nil }
        guard count == 8 else { return false }
        let magic = head.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        switch magic {
        case 0xfeed_face, 0xfeed_facf, 0xcefa_edfe, 0xcffa_edfe: return true
        // Several architectures; then their number. A Java class begins the same, with its version (45 or more) there.
        case 0xcafe_babe, 0xcafe_babf: return head.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } < 45
        default: return false
        }
    }
}
