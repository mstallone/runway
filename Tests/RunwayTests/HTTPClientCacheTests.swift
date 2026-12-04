import Foundation
import XCTest
@testable import Runway

final class HTTPClientCacheTests: XCTestCase {
    func testSessionConfigurationDisablesURLCacheWithOrWithoutProxy() {
        let proxy = ProxyConfig(scheme: .socks5, host: "127.0.0.1", port: 1080)
        for (name, proxy) in [("no proxy", nil), ("proxy", proxy)] as [(String, ProxyConfig?)] {
            let config = URLSessionHTTPClient.sessionConfiguration(proxy: proxy)
            XCTAssertNil(config.urlCache, name)
            XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalCacheData, name)
            XCTAssertEqual(config.proxyConfigurations.count, proxy == nil ? 0 : 1, name)
        }
    }
}
