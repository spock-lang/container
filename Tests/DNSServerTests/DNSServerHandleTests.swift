//===----------------------------------------------------------------------===//
// Copyright (c) 2026 Apple Inc. and the container project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ContainerizationExtras
import Foundation
import Testing

@testable import DNSServer

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct DNSServerHandleTests {
    private static func freeUDPPort() -> Int {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private static func exchangeUDP(port: Int, query: Message) throws -> Message {
        let payload = try query.serialize()
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(fd) }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = UInt16(port).bigEndian

        _ = payload.withUnsafeBytes { ptr in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, ptr.baseAddress, payload.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        var buf = [UInt8](repeating: 0, count: 1024)
        let n = recv(fd, &buf, buf.count, 0)
        return try Message(deserialize: Data(buf[0..<max(0, n)]))
    }

    private static func withTestServer(
        _ body: (Int) async throws -> Void
    ) async throws {
        let port = freeUDPPort()
        let serverTask = Task.detached {
            let ip = try IPv4Address("10.0.0.2")
            let table = try HostTableResolver(hosts4: ["foo.": ip])
            let validator = StandardQueryValidator(handler: table)
            let server = DNSServer(handler: validator)
            try await server.run(host: "127.0.0.1", port: port)
        }
        defer { serverTask.cancel() }

        let probe = Message(id: 1, type: .query, questions: [Question(name: "foo.", type: .host)])
        for _ in 0..<100 {
            if let resp = try? exchangeUDP(port: port, query: probe), resp.id == 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        try await body(port)
    }

    @Test func preservesHandlerErrorReturnCodesOnWire() async throws {
        try await Self.withTestServer { port in
            // 1. Existing host queried for unsupported record type (MX) -> NOTIMP (not NXDOMAIN)
            let mxResp = try Self.exchangeUDP(
                port: port,
                query: Message(id: 10, type: .query, questions: [Question(name: "foo.", type: .mailExchange)])
            )
            #expect(mxResp.returnCode == .notImplemented)

            // 2. Non-standard opcode (NOTIFY) -> NOTIMP (not NXDOMAIN)
            let notifyResp = try Self.exchangeUDP(
                port: port,
                query: Message(id: 11, type: .query, operationCode: .notify, questions: [Question(name: "foo.", type: .host)])
            )
            #expect(notifyResp.returnCode == .notImplemented)

            // 3. Zero questions -> FORMERR (not NXDOMAIN)
            let zeroQResp = try Self.exchangeUDP(
                port: port,
                query: Message(id: 12, type: .query, questions: [])
            )
            #expect(zeroQResp.returnCode == .formatError)

            // 4. Response bit set on query -> FORMERR (not NXDOMAIN)
            let qrResp = try Self.exchangeUDP(
                port: port,
                query: Message(id: 13, type: .response, questions: [Question(name: "foo.", type: .host)])
            )
            #expect(qrResp.returnCode == .formatError)

            // 5. Unknown host (handler returns nil) -> NXDOMAIN
            let missingResp = try Self.exchangeUDP(
                port: port,
                query: Message(id: 14, type: .query, questions: [Question(name: "missing.", type: .host)])
            )
            #expect(missingResp.returnCode == .nonExistentDomain)

            // 6. Existing host queried for AAAA -> NODATA (.noError) preserved
            let aaaaResp = try Self.exchangeUDP(
                port: port,
                query: Message(id: 15, type: .query, questions: [Question(name: "foo.", type: .host6)])
            )
            #expect(aaaaResp.returnCode == .noError)
        }
    }
}
