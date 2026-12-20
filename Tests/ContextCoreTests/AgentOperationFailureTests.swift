import AgentContract
import ContextCore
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
