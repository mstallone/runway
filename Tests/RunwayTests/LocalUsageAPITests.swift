import XCTest
@testable import Runway

/// Covers the local HTTP API's routing and wire format (documented in docs/local-http-api.md):
/// collection ordering + enablement filtering, single-provider status codes, method/route errors,
/// and the documented JSON keys (`providerId`, `fetchedAt`, tagged `lines` with `format.kind`).
final class LocalUsageAPITests: XCTestCase {
    private func makeState() -> LocalUsageAPI.State {
        let refreshedAt = RunwayISO8601.date(from: "2026-03-26T11:16:29.000Z")!
        let claude = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            plan: "Pro",
            lines: [
                .progress(label: "Session", used: 42, limit: 100, format: .percent,
                          resetsAt: RunwayISO8601.date(from: "2026-03-26T13:00:00.161Z"),
                          periodDurationMs: 18_000_000),
                .values(label: "Today", values: [
                    MetricValue(number: 5.17, kind: .dollars),
                    MetricValue(number: 9_200_000, kind: .count, label: "tokens")
                ])
            ],
            refreshedAt: refreshedAt
        )
        let cursor = ProviderSnapshot(
            providerID: "cursor",
            displayName: "Cursor",
            lines: [.progress(label: "Requests", used: 12, limit: 500, format: .count(suffix: "requests"))],
            refreshedAt: refreshedAt
        )
        return LocalUsageAPI.State(
            enabledOrderedIDs: ["cursor", "claude"],          // user order, devin disabled
            knownIDs: ["claude", "cursor", "devin"],
            snapshots: ["claude": claude, "cursor": cursor]
        )
    }

    private func json(_ data: Data?) throws -> Any {
        try JSONSerialization.jsonObject(with: XCTUnwrap(data))
    }

    func testCollectionReturnsEnabledProvidersInUserOrder() throws {
        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage", state: makeState())

        XCTAssertEqual(response.status, 200)
        let array = try XCTUnwrap(try json(response.body) as? [[String: Any]])
        XCTAssertEqual(array.map { $0["providerId"] as? String }, ["cursor", "claude"])
        XCTAssertEqual(array[1]["plan"] as? String, "Pro")
        XCTAssertEqual(array[1]["fetchedAt"] as? String, "2026-03-26T11:16:29.000Z")
    }

    func testWireShapeMatchesDocumentedFormat() throws {
        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude", state: makeState())

        XCTAssertEqual(response.status, 200)
        let array = try XCTUnwrap(try json(response.body) as? [[String: Any]])
        let object = try XCTUnwrap(array.first)
        XCTAssertEqual(array.count, 1)
        let lines = try XCTUnwrap(object["lines"] as? [[String: Any]])

        let progress = try XCTUnwrap(lines.first { $0["type"] as? String == "progress" })
        XCTAssertEqual(progress["used"] as? Double, 42)
        XCTAssertEqual((progress["format"] as? [String: Any])?["kind"] as? String, "percent")
        XCTAssertEqual(progress["resetsAt"] as? String, "2026-03-26T13:00:00.161Z")
        XCTAssertEqual(progress["periodDurationMs"] as? Int, 18_000_000)
        XCTAssertTrue(progress.keys.contains("color"))        // explicit null, like the original

        let text = try XCTUnwrap(lines.first { $0["type"] as? String == "text" })
        XCTAssertEqual(text["value"] as? String, "$5.17 · 9.2M tokens")
        XCTAssertTrue(text.keys.contains("subtitle"))
    }

    func testCountFormatCarriesSuffix() throws {
        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/cursor", state: makeState())
        let object = try XCTUnwrap((try json(response.body) as? [[String: Any]])?.first)
        let line = try XCTUnwrap((object["lines"] as? [[String: Any]])?.first)

        XCTAssertEqual((line["format"] as? [String: Any])?["kind"] as? String, "count")
        XCTAssertEqual((line["format"] as? [String: Any])?["suffix"] as? String, "requests")
    }

    func testSingleTokenStatusCodes() throws {
        let state = makeState()

        // Known but never fetched → 200 with an empty array (the shape never changes; "no data yet"
        // is just zero elements).
        let pending = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/devin", state: state)
        XCTAssertEqual(pending.status, 200)
        XCTAssertEqual(try XCTUnwrap(try json(pending.body) as? [Any]).count, 0)

        // A token naming no known card and no family → 404 provider_not_found.
        let unknown = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/nope", state: state)
        XCTAssertEqual(unknown.status, 404)
        XCTAssertEqual((try json(unknown.body) as? [String: Any])?["error"] as? String, "provider_not_found")

        let unknownLimits = LocalUsageAPI.respond(method: "GET", path: "/v1/limits/nope", state: state)
        XCTAssertEqual(unknownLimits.status, 404)
    }

    func testFamilyTokenMatchesEveryCardOfTheFamily() throws {
        // Matching is plain string comparison — a token names an exact card id or, as a family id,
        // every card of that family. Nothing about the answer depends on runtime state.
        var state = makeState()
        let refreshedAt = RunwayISO8601.date(from: "2026-03-26T11:16:29.000Z")!
        state.knownIDs.insert("claude@ab12cd34")
        state.snapshots["claude@ab12cd34"] = ProviderSnapshot(
            providerID: "claude@ab12cd34",
            displayName: "Claude",
            lines: [.progress(label: "Session", used: 7, limit: 100, format: .percent)],
            refreshedAt: refreshedAt
        )

        let family = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude", state: state)
        XCTAssertEqual(family.status, 200)
        let matched = try XCTUnwrap(try json(family.body) as? [[String: Any]])
        XCTAssertEqual(matched.compactMap { $0["providerId"] as? String }, ["claude", "claude@ab12cd34"])

        // The exact card id names just that card.
        let exact = LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude@ab12cd34", state: state)
        let single = try XCTUnwrap(try json(exact.body) as? [[String: Any]])
        XCTAssertEqual(single.compactMap { $0["providerId"] as? String }, ["claude@ab12cd34"])

        // The limits envelope is keyed by card id, so a family token carries every matched card too.
        let limits = LocalUsageAPI.respond(method: "GET", path: "/v1/limits/claude", state: state)
        XCTAssertEqual(limits.status, 200)
        let envelope = try XCTUnwrap(try json(limits.body) as? [String: Any])
        let providers = try XCTUnwrap(envelope["providers"] as? [String: Any])
        XCTAssertEqual(Set(providers.keys), ["claude", "claude@ab12cd34"])
    }

    func testResolvedTitlesOverrideSnapshotDisplayNamesAtTheBoundary() throws {
        // Snapshots always store the derived name; the boundary re-resolves against the account
        // registry so API/CLI output carries renames without ever persisting them.
        let state = makeState().resolvingDisplayNames(["claude": "Claude Team"])

        let response = LocalUsageAPI.respond(method: "GET", path: "/v1/usage", state: state)
        let array = try XCTUnwrap(try json(response.body) as? [[String: Any]])
        XCTAssertEqual(array.first { $0["providerId"] as? String == "claude" }?["displayName"] as? String, "Claude Team")
        XCTAssertEqual(
            array.first { $0["providerId"] as? String == "cursor" }?["displayName"] as? String,
            "Cursor",
            "cards without a record keep their baked name"
        )
    }

    func testMethodAndRouteErrors() throws {
        let state = makeState()

        let post = LocalUsageAPI.respond(method: "POST", path: "/v1/usage", state: state)
        XCTAssertEqual(post.status, 405)
        XCTAssertEqual((try json(post.body) as? [String: Any])?["error"] as? String, "method_not_allowed")

        let preflight = LocalUsageAPI.respond(method: "OPTIONS", path: "/v1/usage", state: state)
        XCTAssertEqual(preflight.status, 204)

        let unknownRoute = LocalUsageAPI.respond(method: "GET", path: "/v2/everything", state: state)
        XCTAssertEqual(unknownRoute.status, 404)
        XCTAssertEqual((try json(unknownRoute.body) as? [String: Any])?["error"] as? String, "not_found")

        // Bare query-only paths previously trapped on `split(separator: "?")[0]`.
        for malformed in ["?", "??", "?foo=bar"] {
            let response = LocalUsageAPI.respond(method: "GET", path: malformed, state: state)
            XCTAssertEqual(response.status, 404, "path '\(malformed)' must return 404 without trapping")
            XCTAssertEqual((try json(response.body) as? [String: Any])?["error"] as? String, "not_found")
        }
    }
}

final class LocalUsageServerRequestLineTests: XCTestCase {
    func testParsesWellFormedRequestLine() {
        let (method, path) = LocalUsageServer.parseRequestLine("GET /v1/usage HTTP/1.1\r\nHost: localhost\r\n")
        XCTAssertEqual(method, "GET")
        XCTAssertEqual(path, "/v1/usage")
    }

    func testEmptyHeadDegradesToDefaultsInsteadOfCrashing() {
        // A request that begins with the CRLFCRLF terminator (or carries invalid UTF-8, decoded to "")
        // yields an empty head. The previous `head.split(...)[0]` force-index trapped here, crashing
        // the whole menu-bar process; it must now degrade to ("", "/") so the router returns a 404.
        let (method, path) = LocalUsageServer.parseRequestLine("")
        XCTAssertEqual(method, "")
        XCTAssertEqual(path, "/")
    }

    func testRequestLineWithoutPathDefaultsPath() {
        let (method, path) = LocalUsageServer.parseRequestLine("GET\r\n")
        XCTAssertEqual(method, "GET")
        XCTAssertEqual(path, "/")
    }

    @MainActor
    func testIdleConnectionsTimeOutAndReleaseSlots() async throws {
        let server = LocalUsageServer(port: 0, headTimeout: .milliseconds(120)) {
            LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        }
        server.start()
        defer { server.stop() }

        // Wait for the kernel to bind an ephemeral loopback port.
        var port: UInt16?
        for _ in 0 ..< 50 {
            if let bound = server.boundPort, bound > 0 {
                port = bound
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let listenPort = try XCTUnwrap(port, "LocalUsageServer did not bind an ephemeral port")

        // Open 16 idle sockets that never send a request head, filling all connection slots.
        var idleFDs: [Int32] = []
        defer {
            for fd in idleFDs { close(fd) }
        }
        for _ in 0 ..< 16 {
            let fd = try Self.connectLoopback(port: listenPort)
            idleFDs.append(fd)
        }

        // Poll until the 120ms head deadline cancels the idle sockets and frees slots so a
        // subsequent request succeeds with 200 OK instead of 503 server_busy.
        var lastReply = ""
        for _ in 0 ..< 20 {
            try await Task.sleep(for: .milliseconds(75))
            let reply = try await Task.detached {
                let clientFD = try Self.connectLoopback(port: listenPort)
                defer { close(clientFD) }
                var tv = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                let request = Data("GET /v1/usage HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
                let written = request.withUnsafeBytes { ptr in
                    send(clientFD, ptr.baseAddress, ptr.count, 0)
                }
                guard written == request.count else { throw POSIXError(.EIO) }
                var buffer = [UInt8](repeating: 0, count: 1024)
                let count = recv(clientFD, &buffer, buffer.count, 0)
                guard count > 0 else { throw POSIXError(.ETIMEDOUT) }
                return String(decoding: buffer.prefix(count), as: UTF8.self)
            }.value
            lastReply = reply
            if reply.hasPrefix("HTTP/1.1 200 OK") {
                break
            }
        }
        XCTAssertTrue(lastReply.hasPrefix("HTTP/1.1 200 OK"), "expected 200 OK after idle slots timed out, got: \(lastReply)")
    }

    private static func connectLoopback(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            close(fd)
            throw POSIXError(.ECONNREFUSED)
        }
        return fd
    }
}
