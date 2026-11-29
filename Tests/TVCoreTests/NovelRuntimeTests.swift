import Foundation
import Testing
@testable import TVCore

#if canImport(WebKit) && os(macOS)
@Test func concurrentNovelWebViewRepliesStayWithTheirRequests() async throws {
    let firstArgument = try webViewArgument(html: "<html><body>first reply</body></html>")
    let secondArgument = try webViewArgument(html: "<html><body>second reply</body></html>")
    async let firstReply = novelWebViewReply(firstArgument)
    async let secondReply = novelWebViewReply(secondArgument)

    let first = try #require(JSONSerialization.jsonObject(with: Data((await firstReply).utf8)) as? [String: Any])
    let second = try #require(JSONSerialization.jsonObject(with: Data((await secondReply).utf8)) as? [String: Any])
    #expect(first["content"] as? String == "first reply")
    #expect(second["content"] as? String == "second reply")
}

@Test func novelWebViewWithoutURLOrHTMLReturnsFailure() async throws {
    let response = try await novelWebViewReply("{}")
    let result = try #require(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    #expect(result["failed"] as? String == "Nothing to load in the web view.")
}

private func webViewArgument(html: String) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: ["html": html, "js": "document.body.textContent"])
    return String(decoding: data, as: UTF8.self)
}

/// Run the synchronous host callback off MainActor so its WebKit task can make progress.
private func novelWebViewReply(_ argument: String) async throws -> String {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                guard let handled = try NovelHost().answer("novel.webview", argument) else {
                    throw TVError.unsupported("Novel web view request was not handled.")
                }
                guard let reply = handled else {
                    throw TVError.unsupported("Novel web view returned no reply.")
                }
                continuation.resume(returning: reply)
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
#endif
