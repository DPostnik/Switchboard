import AgentContract
@testable import AppCore
import Testing

@Test func unverifiedVersionMessageIsProviderAgnosticInBothLanguages() {
    let en = AgentOperationFailure.versionMessage("9.9.9", language: .english)
    let ru = AgentOperationFailure.versionMessage("9.9.9", language: .russian)
    #expect(!en.contains("Codex"))
    #expect(!ru.contains("Codex"))
    #expect(en.contains("Agent version 9.9.9 is unverified"))
    #expect(en.contains("before checking your account"))
    #expect(ru.contains("Версия агента 9.9.9 не проверена"))
    #expect(ru.contains("до проверки аккаунта"))

    let enNoVersion = AgentOperationFailure.versionMessage(nil, language: .english)
    let ruNoVersion = AgentOperationFailure.versionMessage(nil, language: .russian)
    #expect(enNoVersion.contains("Agent version is unverified"))
    #expect(ruNoVersion.contains("Версия агента не проверена"))
}

@Test func onlyATypedLimitOpensTheNextProviderAfterAConfirmedDelivery() {
    func failure(_ delivery: AgentFailure.Delivery, _ text: String? = nil, stop: AgentStopReason? = nil, limit: AgentUsageLimitStop? = nil) -> AgentOperationFailure {
        .init(rejection: nil, failure: .init(delivery: delivery, diagnostic: text, stopReason: stop, usageLimit: limit))
    }
    #expect(failure(.confirmed, stop: .usageLimit).isQuotaExhausted && failure(.confirmed, limit: .init(resetsAt: nil)).isQuotaExhausted)
    // The text is never read.
    #expect(!failure(.confirmed, "usageLimitExceeded: rate_limit").isQuotaExhausted && !failure(.confirmed, stop: .failed).isQuotaExhausted)
    #expect(!AgentOperationFailure(rejection: .routeUnavailable, failure: nil).isQuotaExhausted)

    #expect(failure(.notSent).allowsNextProvider && failure(.confirmed, stop: .usageLimit).allowsNextProvider)
    #expect(!failure(.confirmed).allowsNextProvider && !failure(.uncertain).allowsNextProvider)
    #expect(!failure(.uncertain, stop: .usageLimit, limit: .init(resetsAt: nil)).allowsNextProvider)
}
