import Foundation
import Testing
import ContextCore

@Test func requestRouteDecodesLegacyOptimizerAndExternalConfigurationValuesToDirect() throws {
    for raw in ["direct", "headroom", "optimizer", "externalConfiguration", "future_plugin"] {
        let route = try JSONDecoder().decode(RequestRoute.self, from: Data("\"\(raw)\"".utf8))
        #expect(route == .direct)
    }

    let legacyChat = Data(#"{"id":"t","projectID":"00000000-0000-0000-0000-000000000001","title":"Old","model":"model","updated":0,"route":"headroom"}"#.utf8)
    let chat = try JSONDecoder().decode(Chat.self, from: legacyChat)
    #expect(chat.route == .direct)

    let legacyState = Data(#"{"projects":[],"chats":[{"id":"t","projectID":"00000000-0000-0000-0000-000000000001","title":"Old","model":"model","updated":0,"route":"externalConfiguration"}],"model":"gpt-5","defaultRoute":"headroom"}"#.utf8)
    let state = try JSONDecoder().decode(SavedState.self, from: legacyState)
    #expect(state.defaultRoute == .direct)
    #expect(state.chats.first?.route == .direct)

    var sampleJob = ManagedJob()
    sampleJob.name = "Job"
    sampleJob.prompt = "Check"
    let rawJob = try String(decoding: JSONEncoder().encode(sampleJob), as: UTF8.self)
        .replacingOccurrences(of: #""route":"direct""#, with: #""route":"headroom""#)
    let job = try JSONDecoder().decode(ManagedJob.self, from: Data(rawJob.utf8))
    #expect(job.route == .direct)
}
