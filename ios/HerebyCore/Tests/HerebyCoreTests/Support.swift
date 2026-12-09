import Foundation
import Testing
@testable import HerebyCore

/// Values sealed by `hereby-review/web/box.mjs` itself, so these tests fail the day the two sides stop agreeing.
enum Vector {
    static let secret = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    static let sync = "__79_Pv6-fj39vX08_Lx8O_u7ezr6uno5-bl5OPi4eA"
    static let id = "AAMGCQwPEhUYGx4hJCcqLQ"
    static let access = "Hy2iu1xc07a2gri2McxSg1jQiDsJsI8QbL0xLxiVOvs"
    static let accessHash = "uqq4YdRP7rAFSSKiLX_FJXKBVY3aJvGOnBo9cmM8_Zk"
    static let reviewBox = SealedBox(
        iv: "zRbQhOzFmwyMFdxc",
        ct: "416UNXUz-ljYNQorz1Qi3aZmfC4bH79QRGZne2saHGmiE8m1tKENE0mutHVvEDNuN-bujAa0hIk-3OEC7At7iwmBYDauTR_iRNsK4E2624BmZZSrbiHZLBUW5VjEFVtO7t4z-SrcaicJB29b7lxcf_43rZbC5PViSQR8mlEcdMNg1mWvVFob4fU2GzJAy7y_H6vh832QQOgccMhHnGkWVWYHE9LLKyWACB2x9D6g5rtw1R1zQ9UmqtVF_M7GuWkL1hWzpwkOqN2Ka65jYhuMuJDDTDzC7Pq3e_GjGtu_26Pq_02CxTOGGfACMGXQuH5IFf4LTOQGKWD_X3sYv--zmZZkqVpDOaB-RoC-YoHK5CngsgC0WgM1o781MoyO4jtBmkJ-zMwEas0TZGxLlwqNQztPh7YBjoEfg3bRSmKsYQ5RsphUSmIhkmTW")
    static let keyBox = SealedBox(
        iv: "orBPOAMLRQ9WvNRr",
        ct: "yfbu6Z0yaOwVx1EI8wAGQ2Oj_Se6bfkUwTGzoJSl6c0Lweu-wv_Ddeml8sx5Od7jJHTg7UcH2wOz_AU7dBgsVwN9WXVzeNqU")
    static let answerBox = SealedBox(
        iv: "JCYUVzuJtsb9_idw",
        ct: "wCeFwT4Vqu9yBy5pwd-pzomyIZBnCiV-amgDi6YsSgnj2YmFVa1fP969GRCekgM2AqXYuOWqsJdGi8YkMvGuVxntSvYUpdIdUt-AWqKsLWIfUv-0YudvzD5HlSkKzEJBycxanGYx3lU3V1IuYZSeFB0E7CVk6UXl7HcoVsEcT-pViCQZJrdxTyDjBZQa5FmK8Edtd7KOx9SapT8a9cJiU01dCBDda_J0H3uxhOwibPM7fEYmjJgBofgLmkl26g_HXhALj0yQ7fzALkdbqSAlf1w")
    static let sessionId = "_9xKzAbCdEfGhIjKlMnOpQ"
    static let sessionBox = SealedBox(
        iv: "7f6_ra2VfILE5Rvn",
        ct: "iv5uEhEmJBMyILB3pNyANsvEW-BvrVxp0rgYomtX1kmWOa1xZb0jXbVlK-952pghWKgxMCXot-R7tiPab7E_HWIPc9WmHhEvb3Nx9VQjqAWLVjAt4IVIjNPcfhFqnvBxsmI6hpa9clT4qVl2OM3L-cy4y-iVSR9awnroDkQAHVYkBMAfge5EXbLXkCqwXvh_4hm81EwjZvvayxpfx_BsCfVw8hGzAj6NFR1mqhqbkmFmuy4UwnWNznL-zAlEvwffYPBUJt5gE4JE_pNAW0fA8WacQEisSrz7q1YxV4nX87sdaHY99sL_09Yy4mGGViuuDXHLdRcAxxHpeyDNJQLByg0IRugs1O4LLTndSfXrKLUplnA3kGSV7U1Baig2UpOLkr2hjKejzWo_pLP7romttId7ySV-4mfnWbc_wUeZ4u3WI3Uv1sxw-y_iG_Yln6soYDmZuRc0jGCavi2b3stC-s1dSSBFWUMl5PLlfuHnlO6P1sNMU-LfH_yR6t8IoIv1dwi3lNg")
    static let review = Review(
        meeting: ReviewMeeting(title: "Roadmap sync", date: "2026-12-03", people: ["Dana Ruiz", "Sam Ortiz"],
                               summary: "Agreed the plan."),
        tasks: [ReviewTask(id: "t1", title: "Send the proposal", detail: "", due: "2026-12-12")],
        questions: [ReviewQuestion(id: "q1", text: "Which week?", options: ["This week", "Next week"])])

    static let pairing = Pairing(appURL: URL(string: "https://app.example")!, relayURL: URL(string: "https://relay.example")!,
                                 deviceId: "dev_1", deviceToken: "device-token", syncSecret: sync, scope: "iphone")
}

struct Sent: Equatable {
    let method: String
    let url: String
    let bearer: String?
    let body: Data?

    func json() throws -> NSDictionary {
        let data = try #require(body)
        return try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }
}

/// Answers each request from a queue and remembers what was asked.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    enum Reply {
        case json(Int, String)
        case offline
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private var log: [Sent] = []

    init(_ replies: Reply...) { self.replies = replies }

    var sent: [Sent] { lock.withLock { log } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply = lock.withLock {
            log.append(Sent(method: request.httpMethod ?? "", url: request.url?.absoluteString ?? "",
                            bearer: request.value(forHTTPHeaderField: "Authorization"), body: request.httpBody))
            return replies.isEmpty ? Reply.json(200, "{}") : replies.removeFirst()
        }
        switch reply {
        case .offline:
            throw URLError(.notConnectedToInternet)
        case .json(let status, let body):
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }
}

func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("hereby-tests-\(UUID().uuidString)")
}
