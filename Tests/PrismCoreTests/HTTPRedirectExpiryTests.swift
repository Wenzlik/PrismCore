import Foundation
import Libavformat
import os
import Testing
@testable import PrismCore

/// A redirect to a presigned target that stops answering mid-film: the reader
/// has to go back to the address the host gave it, once per fill.
@Suite("HTTP redirect expiry", .serialized)
struct HTTPRedirectExpiryTests {
    private static let block = HTTPRangeInput.blockSize
    /// Each block starts on a different byte, so a read served from the wrong
    /// offset cannot pass.
    private static let media = Data((0..<(3 * block)).map { UInt8($0 % 251) })

    /// The host's address and the CDN it redirects to, on two ports and so
    /// two origins. The n-th request for `/play` is sent to `/target/n`.
    private final class Origins {
        let source: ScriptedHTTPServer
        let cdn: ScriptedHTTPServer
        let url: URL

        /// - Parameters:
        ///   - hops: extra redirects on the source before the CDN.
        ///   - target: the answer of target n to its k-th request (from 1).
        ///   - play: overrides the answer to the n-th `/play` (from 1).
        init(
            hops: Int = 0,
            target: @escaping @Sendable (_ n: Int, _ k: Int, ScriptedHTTPServer.Request) -> ScriptedHTTPServer.Reply,
            play: @escaping @Sendable (_ n: Int) -> ScriptedHTTPServer.Reply? = { _ in nil }
        ) async throws {
            let hits = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
            let hit: @Sendable (String) -> Int = { path in
                hits.withLock { $0[path, default: 0] += 1; return $0[path]! }
            }
            cdn = try ScriptedHTTPServer { request in
                target(Int(request.path.split(separator: "/").last ?? "") ?? 0, hit(request.path), request)
            }
            let cdnRoot = try await cdn.start()
            source = try ScriptedHTTPServer { request in
                // The original headers are what earns a redirect.
                guard request.headers["x-media-token"] == "secret" else {
                    return .respond(status: 401, body: Data())
                }
                var hop = 0
                if request.path == "/play" {
                    if let reply = play(hit("/play")) { return reply }
                } else {
                    hop = Int(request.path.split(separator: "/").last ?? "") ?? 0
                }
                let plays = hits.withLock { $0["/play"] ?? 0 }
                let location = hop < hops
                    ? "/hop/\(hop + 1)"
                    : cdnRoot.appendingPathComponent("target/\(plays)").absoluteString
                return .respond(status: 302, headers: ["Location": location], body: Data())
            }
            url = try await source.start().appendingPathComponent("play")
        }

        deinit { source.stop(); cdn.stop() }
    }

    /// The reader behind a bare AVIO context; nothing demuxes here.
    private final class Reader {
        let guardian = ReadInterruptGuard()
        private var context: UnsafeMutablePointer<AVFormatContext>?

        init(_ url: URL) throws {
            let made = try #require(guardian.makeContext())
            context = made
            try guardian.installHTTPInput(on: made, url: url, headers: ["X-Media-Token": "secret"])
        }

        deinit { avformat_close_input(&context) }

        /// The first 16 bytes of block `index`, or `nil` when the read
        /// failed. Every block is its own fill.
        func read(block index: Int) throws -> [UInt8]? {
            let io = try #require(context?.pointee.pb)
            guard avio_seek(io, Int64(index * HTTPRedirectExpiryTests.block), SEEK_SET) >= 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: 16)
            return avio_read(io, &bytes, 16) == 16 ? bytes : nil
        }
    }

    private static func expected(block index: Int) -> [UInt8] {
        Array(media[(index * block)..<(index * block + 16)])
    }

    private static func serve(_ request: ScriptedHTTPServer.Request, etag: String = "\"v1\"") -> ScriptedHTTPServer.Reply {
        ScriptedHTTPServer.ranged(media, for: request, validators: ["ETag": etag])
    }

    private static func isRefusal(_ failure: PrismCoreError?, status: Int) -> Bool {
        if case .originRefused(let refused, _)? = failure { return refused == status }
        return false
    }

    @Test(arguments: [401, 403, 404, 410])
    func expiredTargetIsReplacedThroughTheOriginalURL(status: Int) async throws {
        // Target 1 serves one range and then expires; target 2 is good.
        let origins = try await Origins { n, k, request in
            n == 1 && k > 1 ? .respond(status: status, body: Data()) : Self.serve(request)
        }
        let reader = try Reader(origins.url)

        #expect(try reader.read(block: 0) == Self.expected(block: 0))
        #expect(try reader.read(block: 1) == Self.expected(block: 1))
        #expect(origins.source.requests.map(\.path) == ["/play", "/play"])
        #expect(origins.source.requests.allSatisfy { $0.headers["x-media-token"] == "secret" })
        #expect(origins.cdn.requests.map(\.path) == ["/target/1", "/target/1", "/target/2"])
        #expect(origins.cdn.requests.allSatisfy { $0.headers["x-media-token"] == nil },
                "the caller's headers crossed an origin")
        #expect(reader.guardian.originFailure == nil)

        // The fresh target is kept: the next fill does not ask again.
        #expect(try reader.read(block: 2) == Self.expected(block: 2))
        #expect(origins.source.requests.count == 2)
    }

    @Test func originalURLRefusingTheFallbackEndsIt() async throws {
        let origins = try await Origins(
            target: { _, k, request in k > 1 ? .respond(status: 403, body: Data()) : Self.serve(request) },
            play: { n in n > 1 ? .respond(status: 403, body: Data()) : nil }
        )
        let reader = try Reader(origins.url)

        #expect(try reader.read(block: 0) == Self.expected(block: 0))
        #expect(try reader.read(block: 1) == nil)
        #expect(origins.source.requests.count == 2)
        #expect(origins.cdn.requests.count == 2)
        #expect(Self.isRefusal(reader.guardian.originFailure, status: 403))
    }

    @Test func aSecondRefusingTargetEndsTheFallback() async throws {
        let origins = try await Origins { n, k, request in
            n == 1 && k == 1 ? Self.serve(request) : .respond(status: 403, body: Data())
        }
        let reader = try Reader(origins.url)

        #expect(try reader.read(block: 0) == Self.expected(block: 0))
        #expect(try reader.read(block: 1) == nil)
        #expect(origins.source.requests.count == 2)
        #expect(origins.cdn.requests.map(\.path) == ["/target/1", "/target/1", "/target/2"])
        #expect(Self.isRefusal(reader.guardian.originFailure, status: 403))
    }

    @Test func aDirectRefusalIsNotRetried() async throws {
        let server = try ScriptedHTTPServer { _ in .respond(status: 403, body: Data()) }
        let url = try await server.start()
        defer { server.stop() }
        let reader = try Reader(url.appendingPathComponent("film.mkv"))

        #expect(try reader.read(block: 0) == nil)
        #expect(server.requests.count == 1)
        #expect(Self.isRefusal(reader.guardian.originFailure, status: 403))
    }

    @Test func everyLaterExpiryRecoversToo() async throws {
        // Every target serves exactly one range.
        let origins = try await Origins { _, k, request in
            k > 1 ? .respond(status: 403, body: Data()) : Self.serve(request)
        }
        let reader = try Reader(origins.url)

        for index in 0..<3 {
            #expect(try reader.read(block: index) == Self.expected(block: index))
        }
        #expect(origins.source.requests.count == 3)
        #expect(origins.cdn.requests.map(\.path)
            == ["/target/1", "/target/1", "/target/2", "/target/2", "/target/3"])
        #expect(reader.guardian.originFailure == nil)
    }

    /// `/play`, six hops and the target are all eight attempts of a fill, so
    /// the expired request in front of them must not come out of that budget.
    @Test func theFallbackCanFollowAsLongAChainAsTheFirstOpen() async throws {
        let origins = try await Origins(hops: 6) { n, k, request in
            n == 1 && k > 1 ? .respond(status: 403, body: Data()) : Self.serve(request)
        }
        let reader = try Reader(origins.url)

        #expect(try reader.read(block: 0) == Self.expected(block: 0))
        #expect(try reader.read(block: 1) == Self.expected(block: 1))
        #expect(origins.source.requests.count == 14)
    }

    @Test func aFreshTargetServingAnotherVersionIsRefused() async throws {
        let origins = try await Origins { n, k, request in
            n == 1 && k > 1 ? .respond(status: 403, body: Data()) : Self.serve(request, etag: "\"v\(n)\"")
        }
        let reader = try Reader(origins.url)

        #expect(try reader.read(block: 0) == Self.expected(block: 0))
        #expect(try reader.read(block: 1) == nil, "two versions of the file were mixed")
        #expect(origins.cdn.requests.count == 3)
    }
}
