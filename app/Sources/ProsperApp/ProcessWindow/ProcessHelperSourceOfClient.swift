import Foundation
import ProcessHelperAppSide
import StatsCore

extension ProcessHelperSource {
    /// #3305: the root helper's answers, for Process Inspector. Nothing calls it before #3202: the app has `.none`.
    static func of(_ client: ProcessHelperClient, now: @escaping @Sendable () -> Double = { NetworkReader.monotonicSeconds() }) -> ProcessHelperSource {
        ProcessHelperSource(isOn: { client.isOn }, numbers: { await client.ask(.processNumbers)?.answer?.entries }, page: { number, values in
            guard let reply = await client.ask(number: number, values: values) else { return nil }
            return ProcessHelperAnswer(result: reply.result.rawValue, entries: reply.answer?.entries ?? [], isCut: reply.answer?.isCut ?? false)
        }, end: { client.end() }, now: now)
    }
}
