//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2026 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import Logging
import NIOCore
import NIOEmbedded
import NIOQUICHelpers
import Testing

@_spi(PackageInternal) @testable import HTTP3
@testable import NIOHTTP3

struct HTTP3DatagramTests {
    private let logger = Logger(label: "HTTP3DatagramTests")

    private struct InitializerError: Error {}

    @available(anyAppleOS 27, *)
    @Test func typeFitsInExistentialInlineStorage() {
        #expect(MemoryLayout<HTTP3Datagram>.size <= 24)
    }

    @available(anyAppleOS 27, *)
    @Test func testCoWBehavior() {
        let datagram1 = HTTP3Datagram(streamID: 1, payload: ByteBuffer(string: "Hello"))
        var datagram2 = datagram1
        datagram2.streamID = 2

        #expect(datagram1.streamID == 1)
        #expect(datagram2.streamID == 2)
        #expect(datagram1.payload == datagram2.payload)

        var datagram3 = datagram1
        datagram3.payload.writeString(", Datagrams!")
        #expect(datagram3.streamID == 1)
        #expect(datagram3.payload == ByteBuffer(string: "Hello, Datagrams!"))
        #expect(datagram1.payload == ByteBuffer(string: "Hello"))
    }

    @available(anyAppleOS 27, *)
    @Test func datagramFromEmptyBuffer() throws {
        var buffer = ByteBuffer()

        let error = try #require(throws: HTTP3Error.self) {
            _ = try buffer.parseDatagram()
        }

        #expect(error.code == .remoteConnectionError)
        #expect(error.h3ErrorCode == .datagramError)
    }

    @available(anyAppleOS 27, *)
    @Test func datagramWithInvalidQuarterStreamID() throws {
        let invalidQuarterStreamID: UInt64 = 1 << 60
        var buffer = ByteBuffer()
        let bytesWritten = buffer.writeEncodedInteger(invalidQuarterStreamID, strategy: .quic)
        #expect(bytesWritten > 0)

        let error = try #require(throws: HTTP3Error.self) {
            _ = try buffer.parseDatagram()
        }

        #expect(error.code == .remoteConnectionError)
        #expect(error.h3ErrorCode == .datagramError)

    }

    @Test(arguments: [42, HTTP3Datagram.largestValidQuarterStreamID])
    @available(anyAppleOS 27, *)
    func datagramWithValidQuarterStreamID(quarterStreamID: UInt64) throws {
        var buffer = ByteBuffer()
        let bytesWritten = buffer.writeEncodedInteger(quarterStreamID, strategy: .quic)
        #expect(bytesWritten > 0)
        buffer.writeString("Hello, Datagram!")

        let datagram = try buffer.parseDatagram()
        #expect(datagram.streamID == QUICStreamID(rawValue: quarterStreamID * 4))
        #expect(String(buffer: datagram.payload) == "Hello, Datagram!")
    }

    @available(anyAppleOS 27, *)
    @Test func writeEmptyDatagramToBuffer() throws {
        var buffer = ByteBuffer()
        let bytesWritten = buffer.writeDatagram(HTTP3Datagram(streamID: 40, payload: ByteBuffer()))
        #expect(bytesWritten == 1)  // 40 can be encoded in a single byte.

        let decoded = try buffer.parseDatagram()
        #expect(decoded.streamID == 40)
        #expect(decoded.payload == ByteBuffer())
    }

    @available(anyAppleOS 27, *)
    @Test func writeNonEmptyDatagramToBuffer() throws {
        let payload = ByteBuffer(repeating: 1, count: 1024)

        var buffer = ByteBuffer()
        let bytesWritten = buffer.writeDatagram(HTTP3Datagram(streamID: 40, payload: payload))
        #expect(bytesWritten == 1025)  // 1025 = 1 (streamID) + 1024 (data)

        let decoded = try buffer.parseDatagram()
        #expect(decoded.streamID == 40)
        #expect(decoded.payload == payload)
    }

    @Test(.enableInDebugBuilds)
    @available(anyAppleOS 27, *)
    func writeInvalidStreamIDTrapsOnWrite() async {
        @Sendable
        func writeDatagramWithStreamID(_ streamID: QUICStreamID) {
            let datagram = HTTP3Datagram(streamID: streamID, payload: ByteBuffer())
            var buffer = ByteBuffer()
            buffer.writeDatagram(datagram)
        }

        // #expect(processExitsWith:expression:) can't capture the stream ID so it's not possible
        // to parameterize these tests.
        await #expect(processExitsWith: .failure) {
            writeDatagramWithStreamID(1)
        }

        await #expect(processExitsWith: .failure) {
            writeDatagramWithStreamID(2)
        }

        await #expect(processExitsWith: .failure) {
            writeDatagramWithStreamID(3)
        }
    }

    @available(anyAppleOS 27, *)
    @Test func inboundStreamDatagramsBufferedUntilInitializerSucceeds() throws {
        let loop = EmbeddedEventLoop()
        let initializerPromise = loop.makePromise(of: Void.self)
        let server = try TestConnection(type: .server, loop: loop, logger: self.logger) { _ in
            initializerPromise.futureResult
        }
        defer { server.close() }
        try server.receivePeerSettings()

        let (_, initializedFuture) = try server.receiveRequestStream(id: 0)
        // These datagrams should be buffered until the stream initializer has completed.
        try server.receiveDatagram(streamID: 0, "a")
        try server.receiveDatagram(streamID: 0, "b")
        #expect(try server.readDatagrams() == [])

        // Now complete the stream initializer; the datagrams should now be emitted.
        initializerPromise.succeed()
        try initializedFuture.wait()
        #expect(try server.readDatagrams() == ["a", "b"])

        // From now on, datagrams for this stream are emitted immediately.
        try server.receiveDatagram(streamID: 0, "c")
        #expect(try server.readDatagrams() == ["c"])
    }

    @available(anyAppleOS 27, *)
    @Test func outboundStreamDatagramsBufferedUntilInitializerSucceeds() throws {
        let loop = EmbeddedEventLoop()
        let client = try TestConnection(type: .client, loop: loop, logger: self.logger)
        defer { client.close() }
        try client.receivePeerSettings()

        let initializerPromise = loop.makePromise(of: Void.self)
        let initializerFuture = client.handler.createRequestStream { _ in initializerPromise.futureResult }
        // This datagrams should be buffered until the stream initializer has completed.
        try client.receiveDatagram(streamID: 0, "a")
        #expect(try client.readDatagrams() == [])

        // Now complete the stream initializer; the datagram should now be emitted.
        initializerPromise.succeed()
        try initializerFuture.wait()
        #expect(try client.readDatagrams() == ["a"])

        // From now on, datagrams for this stream are emitted immediately.
        try client.receiveDatagram(streamID: 0, "b")
        #expect(try client.readDatagrams() == ["b"])
    }

    @available(anyAppleOS 27, *)
    @Test func datagramsDroppedWhenInitializerFails() throws {
        let loop = EmbeddedEventLoop()
        let initializerPromise = loop.makePromise(of: Void.self)
        let server = try TestConnection(type: .server, loop: loop, logger: self.logger) { _ in
            initializerPromise.futureResult
        }
        defer { server.close() }
        try server.receivePeerSettings()

        let (streamChannel, initializerFuture) = try server.receiveRequestStream(id: 0)
        try server.receiveDatagram(streamID: 0, "a")

        // Fail the stream initializer.
        initializerPromise.fail(InitializerError())
        #expect(throws: InitializerError.self) { try initializerFuture.wait() }
        // The buffered datagrams should be dropped.
        #expect(try server.readDatagrams() == [])

        try streamChannel.close().wait()
        try server.receiveDatagram(streamID: 0, "b")
        #expect(try server.readDatagrams() == [])
    }

    @available(anyAppleOS 27, *)
    @Test func datagramsDroppedWhenStreamClosesBeforeInitializerSucceeds() throws {
        let loop = EmbeddedEventLoop()
        let initializerPromise = loop.makePromise(of: Void.self)
        let server = try TestConnection(type: .server, loop: loop, logger: self.logger) { _ in
            initializerPromise.futureResult
        }
        defer { server.close() }
        try server.receivePeerSettings()

        let (streamChannel, initializerFuture) = try server.receiveRequestStream(id: 0)
        try server.receiveDatagram(streamID: 0, "a")
        // Close the stream; the buffered datagram should be dropped.
        try streamChannel.close().wait()

        initializerPromise.succeed()
        try initializerFuture.wait()
        // Even though the initializer succeeded, the stream was closed. Therefore, we shouldn't see any datagrams for
        // this stream.
        #expect(try server.readDatagrams() == [])
    }

    @available(anyAppleOS 27, *)
    @Test func datagramsStillBufferedWhenPeerSettingsArriveWhileInitializerPending() throws {
        let loop = EmbeddedEventLoop()
        let initializerPromise = loop.makePromise(of: Void.self)
        let server = try TestConnection(type: .server, loop: loop, logger: self.logger) { _ in
            initializerPromise.futureResult
        }
        defer { server.close() }

        let (_, initializerFuture) = try server.receiveRequestStream(id: 0)
        // The initializer hasn't completed yet; this datagram should be buffered.
        try server.receiveDatagram(streamID: 0, "a")

        // The peer's SETTINGS frame arrives, with SETTINGS_H3_DATAGRAM=1. This should not result in the buffered
        // datagrams being emitted, because the stream initializer hasn't completed yet.
        try server.receivePeerSettings(h3Datagram: true)
        #expect(try server.readDatagrams() == [])

        // Now complete the initializer; the buffered datagrams should now be emitted.
        initializerPromise.succeed()
        try initializerFuture.wait()
        #expect(try server.readDatagrams() == ["a"])

        try server.receiveDatagram(streamID: 0, "b")
        #expect(try server.readDatagrams() == ["b"])
    }
}

/// An active HTTP/3 connection on an `EmbeddedChannel`.
@available(anyAppleOS 27, *)
private struct TestConnection {
    typealias Handler = HTTP3ConnectionHandler<SingleChannelStreamCreator, HTTP3ClosureInboundStreamInitializer>

    let type: HTTP3ConnectionType
    let channel: EmbeddedChannel
    let handler: Handler

    init(
        type: HTTP3ConnectionType,
        loop: EmbeddedEventLoop,
        logger: Logger,
        inboundStreamInitializer: @escaping (HTTP3StreamInitializerParameters) -> EventLoopFuture<Void> = {
            $0.channel.eventLoop.makeSucceededVoidFuture()
        }
    ) throws {
        let settings = HTTP3Settings(h3Datagram: true)
        let initializer = HTTP3ClosureInboundStreamInitializer(inboundStreamInitializer)

        switch type {
        case .server:
            self.handler = .server(
                eventLoop: loop,
                configuration: .defaults,
                settings: settings,
                streamCreator: try SingleChannelStreamCreator(
                    mode: .server,
                    eventLoop: loop,
                    embeddedStreamChannel: EmbeddedChannel(loop: loop)
                ),
                logger: logger,
                inboundRequestStreamInitializer: initializer
            )

        case .client:
            self.handler = .client(
                eventLoop: loop,
                configuration: .defaults,
                settings: settings,
                streamCreator: try SingleChannelStreamCreator(
                    mode: .client,
                    eventLoop: loop,
                    embeddedStreamChannel: EmbeddedChannel(loop: loop)
                ),
                logger: logger,
                inboundPushStreamInitializer: initializer
            )
        }

        self.type = type
        self.channel = EmbeddedChannel(handler: self.handler, loop: loop)
        try self.channel.connect(to: .init(ipAddress: "127.0.0.1", port: 8000)).wait()
    }

    func close() {
        try? self.channel.close().wait()
    }

    /// Simulates receiving the peer's SETTINGS frame.
    ///
    /// - Parameter `h3Datagram`: The `SETTINGS_H3_DATAGRAM` value.
    func receivePeerSettings(h3Datagram: Bool = true) throws {
        let controlStreamChannel = EmbeddedChannel(loop: self.channel.embeddedEventLoop)

        // The peer's first unidirectional stream.
        let streamID: UInt64 = self.type == .server ? 2 : 3
        try controlStreamChannel.syncOptions?.setOption(.quicStreamID, value: streamID)
        try self.handler.inboundStreamReceived(controlStreamChannel).wait()

        var buffer = ByteBuffer()
        // The control stream type.
        buffer.writeInteger(UInt8(0x00))
        buffer.writeHTTP3Frame(.settings(.init(settings: HTTP3Settings(h3Datagram: h3Datagram))))
        try controlStreamChannel.writeInbound(buffer)
    }

    /// Simulates receiving a new request stream.
    ///
    /// - Returns: The stream channel and the stream initializer future.
    func receiveRequestStream(id: UInt64) throws -> (EmbeddedChannel, EventLoopFuture<Void>) {
        let streamChannel = EmbeddedChannel(loop: self.channel.embeddedEventLoop)
        try streamChannel.syncOptions?.setOption(.quicStreamID, value: id)
        let streamInitializerFuture = self.handler.inboundStreamReceived(streamChannel)

        return (streamChannel, streamInitializerFuture)
    }

    /// Simulates receiving an HTTP/3 datagram.
    ///
    /// - Parameters:
    ///   - streamID: The stream the datagram is addressed to.
    ///   - payload: The datagram payload.
    ///
    /// - Throws: If the write fails.
    func receiveDatagram(streamID: QUICStreamID, _ payload: String) throws {
        var buffer = ByteBuffer()
        buffer.writeDatagram(HTTP3Datagram(streamID: streamID, payload: ByteBuffer(string: payload)))
        try self.channel.writeInbound(buffer)
    }

    /// Returns the payloads of the datagrams emitted on the connection channel since the last call.
    func readDatagrams() throws -> [String] {
        var payloads: [String] = []
        while let datagram = try self.channel.readInbound(as: HTTP3Datagram.self) {
            payloads.append(String(buffer: datagram.payload))
        }
        return payloads
    }
}
