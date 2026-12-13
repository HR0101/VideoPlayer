//
//  VideoPlayerTests.swift
//  VideoPlayerTests
//
//  Created by hara ryuto   on 2025/06/16.
//

import AVFoundation
import Foundation
import Testing
@testable import VideoPlayer

@Suite(.serialized)
struct ServerAuthTests {

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.requestHandler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private func makeTestSession(cookieStorage: HTTPCookieStorage) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = cookieStorage
        config.httpShouldSetCookies = true
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeCookieStorage(_ name: String) -> HTTPCookieStorage {
        let storage = HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: "test.serverauth.\(name).\(UUID().uuidString)")
        ServerAuth.clearSessionCookies(cookieStorage: storage)
        return storage
    }

    @Test func mediaURLNeverAppendsPINQueryAndPreservesOtherQueries() {
        let address = "http://ark-media-test.local:8080"
        defer { ServerAuth.clear(for: address) }

        ServerAuth.setPIN("123456", for: address)

        let videoURL = ServerAuth.mediaURL(
            address: address,
            path: "/video/abc-123",
            query: [URLQueryItem(name: "q", value: "1080p")]
        )
        #expect(videoURL?.absoluteString == "http://ark-media-test.local:8080/video/abc-123?q=1080p")
        #expect(videoURL?.absoluteString.contains("pin=") == false)
        #expect(videoURL?.absoluteString.contains("123456") == false)

        let thumbURL = ServerAuth.mediaURL(
            address: address,
            path: "/thumbnail/abc-123",
            query: [
                URLQueryItem(name: "original", value: "true"),
                URLQueryItem(name: "max", value: "2400")
            ]
        )
        let items = URLComponents(url: thumbURL!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.contains(URLQueryItem(name: "original", value: "true")))
        #expect(items.contains(URLQueryItem(name: "max", value: "2400")))
        #expect(!items.contains(where: { $0.name == "pin" }))
    }

    @Test func requestAddsPINHeaderOnlyForMatchingOrigin() {
        let serverA = "http://ark-origin-a.local:8080"
        defer { ServerAuth.clear(for: serverA) }

        ServerAuth.setPIN("654321", for: serverA)

        let sameOriginURL = URL(string: "http://ark-origin-a.local:8080/video/1")!
        let sameReq = ServerAuth.request(sameOriginURL, address: serverA)
        #expect(sameReq.value(forHTTPHeaderField: "X-Auth-PIN") == "654321")

        let otherHostURL = URL(string: "http://ark-origin-b.local:8080/video/1")!
        let otherHostReq = ServerAuth.request(otherHostURL, address: serverA)
        #expect(otherHostReq.value(forHTTPHeaderField: "X-Auth-PIN") == nil)

        let otherPortURL = URL(string: "http://ark-origin-a.local:9090/video/1")!
        let otherPortReq = ServerAuth.request(otherPortURL, address: serverA)
        #expect(otherPortReq.value(forHTTPHeaderField: "X-Auth-PIN") == nil)
    }

    @Test func establishSessionWithValidPINStoresHttpOnlyCookieAndAttachesToAVURLAsset() async {
        let address = "http://Ark-Valid-Pin.local:8080"
        let storage = makeCookieStorage("valid_pin")
        let session = makeTestSession(cookieStorage: storage)
        defer {
            ServerAuth.clear(for: address)
            ServerAuth.invalidateSession(cookieStorage: storage)
            MockURLProtocol.requestHandler = nil
        }

        ServerAuth.setPIN("112233", for: address)

        var capturedMethod: String?
        var capturedPath: String?
        var capturedPINHeader: String?
        MockURLProtocol.requestHandler = { request in
            capturedMethod = request.httpMethod
            capturedPath = request.url?.path
            capturedPINHeader = request.value(forHTTPHeaderField: "X-Auth-PIN")
            let response = HTTPURLResponse(
                url: URL(string: request.url!.absoluteString.lowercased())!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json",
                    "Set-Cookie": "pin=112233; Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict"
                ]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }

        let ok = await ServerAuth.establishSession(for: address, session: session, cookieStorage: storage)
        #expect(ok == true)
        #expect(capturedMethod == "POST")
        #expect(capturedPath == "/login")
        #expect(capturedPINHeader == "112233")

        let videoURL = ServerAuth.mediaURL(address: address, path: "/video/video-1")!
        let cookies = ServerAuth.authCookies(for: videoURL, address: address, cookieStorage: storage)
        #expect(cookies.count == 1)
        #expect(cookies.first?.name == "pin")
        #expect(cookies.first?.value == "112233")
        #expect(cookies.first?.isHTTPOnly == true)

        let asset = ServerAuth.mediaAsset(url: videoURL, address: address, cookieStorage: storage)
        #expect(asset.url == videoURL)
    }

    @Test func establishSessionWithInvalidPINClearsStaleCookies() async {
        let address = "http://ark-invalid-pin.local:8080"
        let storage = makeCookieStorage("invalid_pin")
        let session = makeTestSession(cookieStorage: storage)
        defer {
            ServerAuth.clear(for: address)
            ServerAuth.invalidateSession(cookieStorage: storage)
            MockURLProtocol.requestHandler = nil
        }

        let staleCookie = HTTPCookie(properties: [
            .domain: "ark-invalid-pin.local",
            .path: "/",
            .name: "pin",
            .value: "000000"
        ])!
        storage.setCookie(staleCookie)

        ServerAuth.setPIN("999999", for: address)
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 401,
                httpVersion: "HTTP/1.1",
                headerFields: ["WWW-Authenticate": "PIN"]
            )!
            return (response, Data(#"{"error":"auth_required"}"#.utf8))
        }

        let ok = await ServerAuth.establishSession(for: address, session: session, cookieStorage: storage)
        #expect(ok == false)

        let videoURL = ServerAuth.mediaURL(address: address, path: "/video/video-1")!
        #expect(ServerAuth.authCookies(for: videoURL, address: address, cookieStorage: storage).isEmpty)
    }

    @Test func establishSessionWithoutPINWorksAndSkipsLoginEndpoint() async {
        let address = "http://ark-no-pin.local:8080"
        let storage = makeCookieStorage("no_pin")
        let session = makeTestSession(cookieStorage: storage)
        defer {
            ServerAuth.clear(for: address)
            ServerAuth.invalidateSession(cookieStorage: storage)
            MockURLProtocol.requestHandler = nil
        }

        ServerAuth.clear(for: address)
        var didCallNetwork = false
        MockURLProtocol.requestHandler = { request in
            didCallNetwork = true
            let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let ok = await ServerAuth.establishSession(for: address, session: session, cookieStorage: storage)
        #expect(ok == true)
        #expect(didCallNetwork == false)
    }

    @Test func pinChangeAndServerSwitchDoNotLeakOldCookies() async {
        let serverA = "http://ark-switch.local:8080"
        let serverB = "http://ark-switch.local:8081"
        let storage = makeCookieStorage("switch_server")
        let session = makeTestSession(cookieStorage: storage)
        defer {
            ServerAuth.clear(for: serverA)
            ServerAuth.clear(for: serverB)
            ServerAuth.invalidateSession(cookieStorage: storage)
            MockURLProtocol.requestHandler = nil
        }

        ServerAuth.setPIN("111111", for: serverA)
        MockURLProtocol.requestHandler = { request in
            let pin = request.value(forHTTPHeaderField: "X-Auth-PIN") ?? ""
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Set-Cookie": "pin=\(pin); Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict"]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }

        #expect(await ServerAuth.establishSession(for: serverA, session: session, cookieStorage: storage) == true)

        let serverBURL = ServerAuth.mediaURL(address: serverB, path: "/video/1")!
        #expect(ServerAuth.pin(for: serverB) == nil)
        #expect(ServerAuth.request(serverBURL, address: serverB).value(forHTTPHeaderField: "X-Auth-PIN") == nil)
        #expect(ServerAuth.authCookies(for: serverBURL, address: serverB, cookieStorage: storage).isEmpty)

        ServerAuth.invalidateSession(cookieStorage: storage)
        ServerAuth.setPIN("222222", for: serverA)
        #expect(await ServerAuth.establishSession(for: serverA, session: session, cookieStorage: storage) == true)

        let serverAURL = ServerAuth.mediaURL(address: serverA, path: "/video/1")!
        let updatedCookies = ServerAuth.authCookies(for: serverAURL, address: serverA, cookieStorage: storage)
        #expect(updatedCookies.count == 1)
        #expect(updatedCookies.first?.value == "222222")
    }

    @Test func rangeRequestsCarryAuthenticationWithoutQueryPIN() {
        let address = "http://ark-range.local:8080"
        defer { ServerAuth.clear(for: address) }

        ServerAuth.setPIN("778899", for: address)
        let videoURL = ServerAuth.mediaURL(address: address, path: "/video/sample")!

        var initialReq = ServerAuth.request(videoURL, address: address)
        initialReq.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        #expect(initialReq.url?.query == nil)
        #expect(initialReq.value(forHTTPHeaderField: "X-Auth-PIN") == "778899")
        #expect(initialReq.value(forHTTPHeaderField: "Range") == "bytes=0-65535")

        var seekReq = ServerAuth.request(videoURL, address: address)
        seekReq.setValue("bytes=1048576-2097151", forHTTPHeaderField: "Range")
        #expect(seekReq.url?.query == nil)
        #expect(seekReq.value(forHTTPHeaderField: "X-Auth-PIN") == "778899")
        #expect(seekReq.value(forHTTPHeaderField: "Range") == "bytes=1048576-2097151")
    }

    @Test func loginRequiresFreshCookie() async {
      let address = "http://ark-missing.local:8080"
      let storage = makeCookieStorage("missing")
      let session = makeTestSession(cookieStorage: storage)
      defer {
        ServerAuth.clear(for: address)
        ServerAuth.invalidateSession(cookieStorage: storage)
        MockURLProtocol.requestHandler = nil
      }
      ServerAuth.setPIN("123456", for: address)
      MockURLProtocol.requestHandler = { request in
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
      }
      let ok = await ServerAuth.establishSession(for: address, session: session, cookieStorage: storage)
      #expect(!ok)
    }
}

struct ChapterTimelineTests {
  @MainActor @Test func chapterBoundaries() {
    let duration = 125.0
    let targets = (0..<ChapterTimeline.count).map { ChapterTimeline.start($0, duration: duration) }
    #expect(targets == [0, 12.5, 25, 37.5, 50, 62.5, 75, 87.5, 100, 112.5])
    #expect(ChapterTimeline.index(at: 12.49, duration: duration) == 0)
    #expect(ChapterTimeline.index(at: 12.5, duration: duration) == 1)
    #expect(ChapterTimeline.index(at: duration, duration: duration) == 9)
    #expect(ChapterTimeline.index(at: .nan, duration: 0) == 0)
  }
}
