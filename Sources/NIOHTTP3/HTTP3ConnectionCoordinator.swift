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

@_spi(PackageInternal) public import HTTP3
import HTTPTypes
public import Logging
public import NIOCore
public import NIOQUICHelpers
@_spi(PackageInternal) public import QPACK

/// This class owns the connection state machine and is responsible for opening streams and sending frames.
/// I.e. it coordinates everything across the connection, including qpack.
@available(anyAppleOS 27, *)
@usableFromInline
final class HTTP3ConnectionCoordinator<
    QUICStreamCreator: NIOQUICHelpers.QUICStreamCreator,
    InboundStreamInitializer: HTTP3InboundStreamInitializer
> {

    /// The QPACK coder used by all streams of this connection. The coordinator is both the QPACK
    /// connection delegate and the stream delegate of every stream handler.
    typealias QPACKCoder = NIOQPACKCoder<HTTP3ConnectionCoordinator, HTTP3ConnectionCoordinator>
    typealias StreamHandler = HTTP3StreamHandler<HTTP3ConnectionCoordinator, HTTP3ConnectionCoordinator>

    let eventLoop: any EventLoop
    private var qpackCoder: QPACKCoder?
    private var connectionStateMachine: HTTP3ConnectionStateMachine
    private let outboundControlStreamHandler: HTTP3OutboundControlStreamHandler
    private let streamCreator: QUICStreamCreator
    /// The connection handler.
    ///
    /// Setting this creates a strong retain cycle which is broken by the connection handler when
    /// it's removed from the channel pipeline.
    private var connection: HTTP3ConnectionHandler<QUICStreamCreator, InboundStreamInitializer>?
    private let preferHuffmanEncoding: Bool
    private let logger: Logger
    /// Instances of stream handlers which need to be pinged whenever a dynamic table entry is added.
    private var streamHandlers = [QUICStreamID: StreamHandler]()
    private var datagramBuffer: HTTP3DatagramBuffer
    /// The request streams whose stream initializer hasn't completed yet. Their datagrams stay buffered until it has.
    private var initializingRequestStreams = Set<QUICStreamID>()

    @usableFromInline
    init(
        eventLoop: any EventLoop,
        localSettings: HTTP3Settings,
        streamCreator: QUICStreamCreator,
        type: HTTP3ConnectionType,
        preferHuffmanEncoding: Bool,
        maxBufferedDatagramBytes: Int,
        logger: Logger,
    ) {
        precondition(maxBufferedDatagramBytes >= 0)
        self.eventLoop = eventLoop
        self.outboundControlStreamHandler = .init(settings: localSettings)
        self.connectionStateMachine = .init(settings: localSettings, type: type)
        self.streamCreator = streamCreator
        self.logger = logger
        self.preferHuffmanEncoding = preferHuffmanEncoding
        self.datagramBuffer = HTTP3DatagramBuffer(maxAllowedSize: maxBufferedDatagramBytes)

        self.qpackCoder = QPACKCoder(
            encoderTableMaxCapacity: Int(clamping: localSettings.qpackMaximumTableCapacity),
            decoderTableMaxCapacity: Int(clamping: localSettings.qpackMaximumTableCapacity),
            decoderMaxBlockedStreams: Int(clamping: localSettings.qpackBlockedStreams),
            errorDelegate: self
        )
    }

    func setConnectionHandler(_ handler: HTTP3ConnectionHandler<QUICStreamCreator, InboundStreamInitializer>?) {
        self.eventLoop.preconditionInEventLoop()
        self.connection = handler
    }

    func initialize() {
        self.eventLoop.preconditionInEventLoop()
        // Initialize the connection state machine, then make whichever outbound streams it tells us to make
        let action = self.connectionStateMachine.initialize()
        switch action {
        case .createControlAndDecoderStreams:
            self.createControlStream()
            self.createQPACKDecoderInstructionStream()
        case .createControlStream:
            self.createControlStream()
        case .none:
            break
        }
    }

    /// Opt a request stream into half-closure on `STOP_SENDING`, so that a peer's `STOP_SENDING` only ends our sending
    /// side and we keep reading (RFC 9114 § 4.1).
    ///
    /// - Returns: `nil` if the option is set, or a future of setting it on a channel without synchronous options.
    private static func optIntoHalfClosure(on streamChannel: any Channel) throws -> EventLoopFuture<Void>? {
        if let sync = streamChannel.syncOptions {
            try sync.setOption(.halfCloseOnStopSending, value: true)
            return nil
        }
        return streamChannel.setOption(.halfCloseOnStopSending, value: true)
    }

    // MARK: Datagram

    enum ReceivedDatagramAction {
        /// Deliver the datagram to the connection channel.
        case deliver
        /// Don't deliver the datagram: it was either buffered or dropped.
        case drop
        /// Close the connection with the given error.
        case closeConnection(HTTP3Error)
    }

    /// Returns what the connection should do with the given datagram.
    ///
    /// Datagrams may be buffered if the stream isn't open yet or dropped if the connection
    /// isn't in a state to receive datagrams.
    func receivedDatagram(_ datagram: HTTP3Datagram) -> ReceivedDatagramAction {
        self.eventLoop.assertInEventLoop()

        switch self.connectionStateMachine.receivedDatagram(streamID: datagram.streamID) {
        case .forward where self.initializingRequestStreams.contains(datagram.streamID):
            // The stream's inbound stream initializer hasn't completed yet; we can only deliver datagrams after the
            // stream initializer has completed.
            self.datagramBuffer.append(datagram)
            return .drop
        case .forward:
            return .deliver
        case .buffer:
            self.datagramBuffer.append(datagram)
            return .drop
        case .discard:
            return .drop
        case .connectionError(let error):
            return .closeConnection(error)
        }
    }

    /// Whether a datagram associated with the given stream may be sent to the remote.
    func sendDatagram(streamID: QUICStreamID) -> HTTP3ConnectionStateMachine.SendDatagramAction {
        self.eventLoop.assertInEventLoop()
        return self.connectionStateMachine.sendDatagram(streamID: streamID)
    }

    /// Delivers any datagrams which were buffered for the given stream, if the stream is open and if both peers have
    /// advertised support for datagrams.
    private func emitBufferedDatagramsIfNegotiated(forStream streamID: QUICStreamID) {
        self.eventLoop.assertInEventLoop()
        guard self.connectionStateMachine.datagramsNegotiated else { return }

        // The stream may have been closed while delivering another stream's datagrams. If so, its datagrams were
        // discarded then.
        assert(self.connection != nil)
        if let datagrams = self.datagramBuffer.unbufferDatagrams(forStream: streamID) {
            self.connection?.emitDatagrams(datagrams)
        }
    }

    /// Runs the request stream initializer, then delivers any datagrams buffered for that stream.
    ///
    /// - Parameters:
    ///   - streamID: The ID of the request stream.
    ///   - initializer: The stream initializer.
    /// - Returns: The result of `initializer`.
    private func runRequestStreamInitializer<Output: Sendable>(
        streamID: QUICStreamID,
        _ initializer: () -> EventLoopFuture<Output>
    ) -> EventLoopFuture<Output> {
        self.initializingRequestStreams.insert(streamID)
        return initializer().assumeIsolated().map { output in
            // First check if the stream is still open.
            let isStreamOpen = self.initializingRequestStreams.remove(streamID) != nil

            // Emit the buffered datagrams if the stream is open.
            if isStreamOpen {
                self.emitBufferedDatagramsIfNegotiated(forStream: streamID)
            }

            return output
        }.nonisolated()
    }

    // MARK: Outbound streams

    /// Create an outbound stream, write the stream type, add the handlers and hand the stream to the QPACK coder.
    @usableFromInline
    // private but usableFromInline
    func createQPACKEncoderInstructionStream() {
        self.eventLoop.assertInEventLoop()
        self.createOutboundUnidirectionalStream(ofType: .qpackEncoder) {
            let streamChannel = $0.channel
            let streamID = $0.streamID

            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.qpackEncoder)
            )

            let outboundQPACKEncoderStream = QPACKOutboundEncoderStream(
                channel: streamChannel,
                preferHuffmanEncoding: self.preferHuffmanEncoding
            )

            let qpackCoder = self.forceUnwrapQPACKCoder(sourceLocation: .here())
            qpackCoder.outboundEncoderStreamReady(outboundQPACKEncoderStream)

            return streamChannel.eventLoop.makeSucceededFuture(streamID)
        }.assumeIsolated().whenComplete {
            switch $0 {
            case .success(let streamID):
                self.logger.trace(
                    "Opened outbound QPACK encoder stream",
                    metadata: [LoggingKeys.quicStreamID: "\(streamID)"]
                )
                self.connectionStateMachine.outboundEncoderStreamReady(streamID: streamID)
            case .failure(let error):
                self.logger.error(
                    "Failed to create QPACK encoder stream",
                    metadata: [LoggingKeys.error: "\(error)"]
                )
            }
        }
    }

    /// Create an outbound stream, write the stream type, add the handlers and hand the stream to the QPACK coder.
    private func createQPACKDecoderInstructionStream() {
        self.eventLoop.assertInEventLoop()
        self.createOutboundUnidirectionalStream(ofType: .qpackDecoder) {
            let streamChannel = $0.channel
            let streamID = $0.streamID

            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.qpackDecoder)
            )

            let outboundQPACKDecoderStream = QPACKOutboundDecoderStream(channel: streamChannel)
            let qpackCoder = self.forceUnwrapQPACKCoder(sourceLocation: .here())
            qpackCoder.outboundDecoderStreamReady(outboundQPACKDecoderStream)

            return streamChannel.eventLoop.makeSucceededFuture(streamID)
        }.assumeIsolated().whenComplete {
            switch $0 {
            case .success(let streamID):
                self.logger.trace(
                    "Opened outbound QPACK decoder stream",
                    metadata: [LoggingKeys.quicStreamID: "\(streamID)"]
                )
                self.connectionStateMachine.outboundDecoderStreamReady(streamID: streamID)
            case .failure(let error):
                self.logger.error(
                    "Failed to create QPACK decoder stream",
                    metadata: [LoggingKeys.error: "\(error)"]
                )
            }
        }
    }

    /// Create an outbound stream, write the stream type, add the handlers. The handler will write the initial settings.
    private func createControlStream() {
        self.eventLoop.assertInEventLoop()
        self.createOutboundUnidirectionalStream(ofType: .control) {
            let streamChannel = $0.channel
            let streamID = $0.streamID
            return streamChannel.eventLoop.assumeIsolated().makeCompletedFuture {
                self.connectionStateMachine.outboundControlStreamReady(streamID: streamID)
                try self.addHTTP3FrameHandlers(
                    streamChannel: streamChannel,
                    streamID: streamID,
                    streamType: .control,
                    incoming: false
                )
                try streamChannel.pipeline.syncOperations.addHandler(self.outboundControlStreamHandler)
                return streamID
            }
        }.assumeIsolated().whenComplete {
            switch $0 {
            case .success(let streamID):
                self.logger.trace("Opened outbound control stream", metadata: [LoggingKeys.quicStreamID: "\(streamID)"])
            case .failure(let error):
                self.logger.error("Failed to open outbound control stream", metadata: [LoggingKeys.error: "\(error)"])
            }
        }
    }

    @discardableResult
    func createOutboundUnidirectionalStream<T: Sendable>(
        ofType type: HTTP3StreamType.Unidirectional,
        initializer: @escaping (HTTP3StreamInitializerParameters) -> EventLoopFuture<T>
    ) -> EventLoopFuture<T> {
        self.eventLoop.preconditionInEventLoop()
        let logger = self.logger
        return self.streamCreator.assumeIsolated().createUnidirectionalStream {
            logger.debug(
                "Creating outbound stream",
                metadata: [LoggingKeys.quicStreamID: "\($0.streamID)", LoggingKeys.h3StreamType: "\(type)"]
            )
            $0.channel.writeStreamType(type)
            return initializer(HTTP3StreamInitializerParameters($0))
        }
    }

    func createOutboundRequestStream<InitializerOutput: Sendable>(
        addTypeHandlers: Bool,
        streamInitializer: @escaping (HTTP3StreamInitializerParameters) -> EventLoopFuture<InitializerOutput>
    ) -> EventLoopFuture<InitializerOutput> {
        self.eventLoop.preconditionInEventLoop()
        let action = self.connectionStateMachine.outboundRequestStreamRequested()
        switch action {
        case .create:
            return self.streamCreator.assumeIsolated().createBidirectionalStream { params in
                let streamChannel = params.channel
                let streamID = params.streamID
                return streamChannel.eventLoop.makeCompletedFuture {
                    let halfClosureFuture = try Self.optIntoHalfClosure(on: params.channel)
                    self.connectionStateMachine.outboundRequestStreamReady(streamID: streamID)
                    try self.addHTTP3FrameHandlers(
                        streamChannel: streamChannel,
                        streamID: streamID,
                        streamType: .request,
                        incoming: false
                    )
                    if addTypeHandlers {
                        try streamChannel.pipeline.syncOperations.addHandler(
                            HTTP3ToHTTPClientCodec(
                                extendedConnectSupported: self.connectionStateMachine.extendedConnectSupported
                            )
                        )
                    }
                    return (HTTP3StreamInitializerParameters(params), halfClosureFuture)
                }.assumeIsolated().flatMap { (params, halfClosureFuture) in
                    self.runRequestStreamInitializer(streamID: streamID) {
                        // The future is only set if syncOptions are not available.
                        if let halfClosureFuture {
                            return halfClosureFuture.assumeIsolated().flatMap {
                                streamInitializer(params)
                            }.nonisolated()
                        }
                        return streamInitializer(params)
                    }
                }.nonisolated()
            }
        case .failedToCreateStream(let error):
            return self.eventLoop.makeFailedFuture(error)
        }
    }

    // MARK: - New Inbound streams -

    func inboundStreamInitializer(
        parameters: HTTP3StreamInitializerParameters,
        addTypeHandlers: Bool,
        userInboundStreamInitializer: InboundStreamInitializer,
        internalInboundStreamInitializer: (
            (
                any Channel, QUICStreamID, HTTP3StreamType.Unidirectional
            ) -> EventLoopFuture<Void>
        )?
    ) -> EventLoopFuture<Void> {
        self.eventLoop.preconditionInEventLoop()
        if parameters.streamID.isBidirectional {
            // A bidirectional stream must be a request stream
            // Add the h3 handlers which will en/decode the h3 frames
            return self.inboundRequestStreamInitializer(
                parameters: parameters,
                addTypeHandlers: addTypeHandlers,
                userInboundStreamInitializer: userInboundStreamInitializer
            )
        } else {
            return self.inboundUnidirectionalStreamInitializer(
                parameters: parameters,
                internalInboundStreamInitializer: internalInboundStreamInitializer
            )
        }
    }

    private func inboundRequestStreamInitializer(
        parameters: HTTP3StreamInitializerParameters,
        addTypeHandlers: Bool,
        userInboundStreamInitializer: InboundStreamInitializer
    ) -> EventLoopFuture<Void> {
        let streamID = parameters.streamID
        let streamChannel = parameters.channel
        let action = self.connectionStateMachine.inboundRequestStreamReceived(streamID: streamID)
        switch action {
        case .addHandlers:
            do {
                let halfClosureFuture = try Self.optIntoHalfClosure(on: streamChannel)
                try self.addHTTP3FrameHandlers(
                    streamChannel: streamChannel,
                    streamID: streamID,
                    streamType: .request,
                    incoming: true
                )
                if addTypeHandlers {
                    try streamChannel.pipeline.syncOperations.addHandler(
                        HTTP3ToHTTPServerCodec(
                            extendedConnectSupported: self.connectionStateMachine.extendedConnectSupported
                        )
                    )
                }
                return self.runRequestStreamInitializer(streamID: streamID) {
                    if let halfClosureFuture {
                        return halfClosureFuture.assumeIsolated().flatMap {
                            userInboundStreamInitializer.initialize(parameters)
                        }.nonisolated()
                    }
                    return userInboundStreamInitializer.initialize(parameters)
                }
            } catch {
                self.datagramBuffer.discardDatagrams(forStream: streamID)
                return streamChannel.eventLoop.makeFailedFuture(error)
            }
        case .emitConnectionError(let error):
            self.datagramBuffer.discardDatagrams(forStream: streamID)
            return streamChannel.eventLoop.makeCompletedFuture {
                self.addStreamClosedCallback(
                    streamChannel: streamChannel,
                    streamID: streamID,
                    streamType: .request
                )
                self.connection?.emitConnectionError(error)
            }
        case .emitStreamError:
            self.logger.trace("Rejecting inbound stream", metadata: [LoggingKeys.quicStreamID: "\(streamID)"])
            self.datagramBuffer.discardDatagrams(forStream: streamID)
            return streamChannel.eventLoop.makeCompletedFuture {
                self.addStreamClosedCallback(
                    streamChannel: streamChannel,
                    streamID: streamID,
                    streamType: .request
                )
                streamChannel.triggerUserOutboundEvent(
                    QUICStopSendingEvent(code: QUICApplicationErrorCode(.requestRejected)),
                    promise: nil
                )
                streamChannel.triggerUserOutboundEvent(
                    QUICResetStreamEvent(code: QUICApplicationErrorCode(.requestRejected)),
                    promise: nil
                )
                // Rejected streams count as open, and graceful shutdown waits until none are. With both directions
                // aborted, nothing else closes this one reliably: the peer may not abort its sending part in return.
                streamChannel.close(promise: nil)
            }
        }
    }

    private func inboundUnidirectionalStreamInitializer(
        parameters: HTTP3StreamInitializerParameters,
        internalInboundStreamInitializer: (
            (
                any Channel, QUICStreamID, HTTP3StreamType.Unidirectional
            ) -> EventLoopFuture<Void>
        )?,
    ) -> EventLoopFuture<Void> {
        let streamID = parameters.streamID
        let streamChannel = parameters.channel

        // An inbound unidirectional stream should send us its type in the stream header
        // We add a handler which will read that first byte to know the type
        // Then, it will call the provided callback and there we can add more handlers accordingly
        let typeDecoderHandler = HTTP3UnidirectionalStreamTypeDecoderHandler(logger: logger) { streamType in
            self.logger.trace(
                "Received a new inbound stream",
                metadata: [
                    LoggingKeys.quicStreamID: "\(streamID)", LoggingKeys.h3StreamType: "\(streamType.rawValue)",
                ]
            )
            return streamChannel.eventLoop.makeCompletedFuture {
                switch streamType {
                case .push:
                    try self.handleInboundPushStream(streamChannel, streamID: streamID)
                case .unknown:
                    try self.handleInboundUnknownStream(streamChannel, streamID: streamID, streamType: streamType)
                case .control:
                    try self.handleInboundControlStream(streamChannel, streamID: streamID)
                case .qpackEncoder:
                    try self.handleInboundQPACKEncoderStream(streamChannel, streamID: streamID)
                case .qpackDecoder:
                    try self.handleInboundQPACKDecoderStream(streamChannel, streamID: streamID)
                }
            }.assumeIsolated().flatMap { _ in
                if let int = internalInboundStreamInitializer {
                    return int(streamChannel, streamID, streamType).map { _ in .ready }
                }
                return streamChannel.eventLoop.makeSucceededFuture(.ready)
            }.nonisolated()
        }
        return streamChannel.eventLoop.assumeIsolated().makeCompletedFuture {
            try streamChannel.pipeline.syncOperations.addHandler(typeDecoderHandler)
        }
    }

    private func handleInboundPushStream(
        _ streamChannel: any Channel,
        streamID: QUICStreamID,
    ) throws {
        let action = self.connectionStateMachine.inboundPushStreamReceived(streamID: streamID)
        switch action {
        case .emitConnectionError(let error):
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.push)
            )
            self.connection?.emitConnectionError(error)
        case .emitStreamError(let error):
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.push)
            )
            throw error
        }
    }

    private func handleInboundUnknownStream(
        _ streamChannel: any Channel,
        streamID: QUICStreamID,
        streamType: HTTP3StreamType.Unidirectional
    ) throws {
        let action = self.connectionStateMachine.inboundUnknownStreamReceived(
            streamID: streamID,
            streamType: streamType
        )
        switch action {
        case .emitStreamError(let error):
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(streamType)
            )
            throw error
        }

    }

    private func handleInboundControlStream(
        _ streamChannel: any Channel,
        streamID: QUICStreamID,
    ) throws {
        let action = self.connectionStateMachine.inboundControlStreamReceived(streamID: streamID)
        switch action {
        case .addHandlers:
            // Control streams carry h3 frames
            try self.addHTTP3FrameHandlers(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .control,
                incoming: true
            )

            // This is internal. Don't add the users handlers. Instead, add the control stream handler
            let internalHandler = HTTP3InboundControlStreamHandler(
                coordinator: self,
                streamID: streamID
            )
            try streamChannel.pipeline.syncOperations.addHandler(internalHandler)
        case .emitConnectionError(let error):
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.control)
            )
            self.connection?.emitConnectionError(error)
        case .emitStreamError(let error):
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.control)
            )
            throw error
        }
    }

    private func handleInboundQPACKEncoderStream(
        _ streamChannel: any Channel,
        streamID: QUICStreamID,
    ) throws {
        let action = self.connectionStateMachine.inboundQPACKEncoderStreamReceived(streamID: streamID)
        switch action {
        case .addHandlers:
            let qpackCoder = self.forceUnwrapQPACKCoder(sourceLocation: .here())
            // qpack streams do not carry h3 frames
            let forwarder = QPACKInboundEncoderStreamHandler(
                delegate: QPACKInboundStreamDelegate(
                    qpackCoder: qpackCoder,
                    connection: self
                )
            )
            try streamChannel.pipeline.syncOperations.addHandler(forwarder)
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.qpackEncoder)
            )
        case .emitConnectionError(let error):
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.qpackEncoder)
            )
            self.connection?.emitConnectionError(error)
        case .emitStreamError(let error):
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.control)
            )
            throw error
        }
    }

    private func handleInboundQPACKDecoderStream(
        _ streamChannel: any Channel,
        streamID: QUICStreamID,
    ) throws {
        let action = self.connectionStateMachine.inboundQPACKDecoderStreamReceived(streamID: streamID)
        switch action {
        case .addHandlers:
            let qpackCoder = self.forceUnwrapQPACKCoder(sourceLocation: .here())
            // qpack streams do not carry h3 frames
            let forwarder = QPACKInboundDecoderStreamHandler(
                delegate: QPACKInboundStreamDelegate(
                    qpackCoder: qpackCoder,
                    connection: self
                )
            )
            try streamChannel.pipeline.syncOperations.addHandler(forwarder)
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.qpackDecoder)
            )
        case .emitConnectionError(let error):
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.qpackDecoder)
            )
            self.connection?.emitConnectionError(error)
        case .emitStreamError(let error):
            self.addStreamClosedCallback(
                streamChannel: streamChannel,
                streamID: streamID,
                streamType: .unidirectional(.qpackDecoder)
            )
            throw error
        }
    }

    // MARK: Inbound frames

    /// Handler must call this every time we receive an incoming frame on the control stream.
    func receivedControlFrame(_ frame: HTTP3Frame, streamID: QUICStreamID) {
        self.eventLoop.preconditionInEventLoop()
        self.logger.trace(
            "Received control frame",
            metadata: [LoggingKeys.h3Frame: "\(frame)", LoggingKeys.quicStreamID: "\(streamID)"]
        )

        let action = self.connectionStateMachine.receivedControlFrame(frame)
        switch action {
        case .none:
            break
        case .emitConnectionError(let error):
            self.connection?.emitConnectionError(error)
        case .onSettings(let onSettings):
            let qpackCoder = self.forceUnwrapQPACKCoder(sourceLocation: .here())
            do {
                try qpackCoder.receivedRemoteSettings(
                    maxQueueSize: Int(clamping: onSettings.qpackBlockedStreams),
                    peersDecoderTableMaxCapacity: Int(clamping: onSettings.qpackMaximumTableCapacity)
                )
            } catch {
                assert(error.isConnectionError)
                self.emitConnectionErrorFromStream(HTTP3Error(error, location: .here()))
                return
            }
            let receivedSettings = ReceivedSettings(
                datagramsSupported: onSettings.datagrams.isSupported,
                extendedConnectSupported: onSettings.extendedConnect.isSupported
            )

            if case .supported(let streamIDsToNotify) = onSettings.extendedConnect {
                for streamID in streamIDsToNotify {
                    self.streamHandlers[streamID]?.peerSettingsReceived(receivedSettings)
                }
            }

            self.connection?.fireReceivedSettingsEvent(receivedSettings)

            switch onSettings.datagrams {
            case .supported(let streamIDsToNotify):
                // Deliver datagrams which were buffered for open streams while awaiting the SETTINGS. Datagrams for
                // streams which are still initializing are delivered once their initializers have completed.
                for streamID in streamIDsToNotify where !self.initializingRequestStreams.contains(streamID) {
                    self.emitBufferedDatagramsIfNegotiated(forStream: streamID)
                }

            case .unsupported:
                self.datagramBuffer.discardAllDatagrams()
            }
        case .cancelStreams(let ids):
            self.cancelStreamsDueToReceivingGoaway(ids)
        case .closeConnection:
            self.logger.trace("GOAWAY with stream id \(streamID) resulting in immediate connection closure")
            self.shutdownConnectionImmediately()
        }
    }

    // MARK: Handlers

    /// Add a handler which waits for close then informs the state machine that the stream was closed.
    /// This should not be added to streams which already have a HTTP3StreamHandler.
    /// This is for QPACK streams and unknown streams, or rejected streams (because rejected streams don't get the HTTP3StreamHandler).
    /// It is critical because we keep state of all open streams, so we need to know when a stream has closed.
    private func addStreamClosedCallback(
        streamChannel: any Channel,
        streamID: QUICStreamID,
        streamType: HTTP3StreamType
    ) {
        streamChannel.closeFuture.assumeIsolated().whenComplete { _ in
            self.onStreamClosed(streamID: streamID, seenEOF: true, streamType: streamType)
        }
    }

    private func addHTTP3FrameHandlers(
        streamChannel: any Channel,
        streamID: QUICStreamID,
        streamType: HTTP3StreamType.Framed,
        incoming: Bool
    ) throws {
        self.eventLoop.assertInEventLoop()
        streamChannel.eventLoop.assertInEventLoop()
        var logger = self.logger
        logger[metadataKey: LoggingKeys.h3StreamType] = "\(streamType)"
        logger[metadataKey: LoggingKeys.quicStreamID] = "\(streamID)"
        let streamHandler = StreamHandler(
            stateMachine: .init(streamType: streamType, incoming: incoming),
            streamID: streamID,
            streamType: streamType,
            qpackCoder: self.forceUnwrapQPACKCoder(sourceLocation: .here()),
            preferHuffmanEncoding: self.preferHuffmanEncoding,
            delegate: self,
            logger: logger
        )
        try streamChannel.pipeline.syncOperations.addHandler(streamHandler)
        self.streamHandlers[streamID] = streamHandler
    }

    // MARK: Actions

    /// Call this to tell the coordinator that a stream has been closed. Will drop pending QPACK decodes and perform other cleanup.
    /// - Parameters:
    ///   - streamID: The ID of the stream which was closed.
    ///   - seenEOF: True if the stream was closed without potentially dropping incoming frames.
    ///   - streamType: The type of the stream which was closed.
    private func onStreamClosed(streamID: QUICStreamID, seenEOF: Bool, streamType: HTTP3StreamType) {
        self.eventLoop.assertInEventLoop()
        self.logger.trace("Stream has closed", metadata: [LoggingKeys.quicStreamID: "\(streamID)"])
        // It's safe to remove this now: the coder drops any decode still queued for this stream below.
        self.streamHandlers[streamID] = nil
        if case .request = streamType {
            // Only request streams carry field sections, so only they can have QPACK state to clean up.
            self.qpackCoder?.requestStreamClosed(streamID: streamID, seenEOF: seenEOF)
        }
        // Anything buffered will never be delivered, drop them.
        self.datagramBuffer.discardDatagrams(forStream: streamID)
        self.initializingRequestStreams.remove(streamID)
        let action = self.connectionStateMachine.streamClosed(
            streamID: streamID,
            streamType: streamType
        )
        switch action {
        case .closeConnection:
            self.logger.trace(
                "Shutting connection because we previously got a GOAWAY, and there are now no more streams open"
            )
            self.shutdownConnectionImmediately()
        case .emitConnectionError(let error):
            self.connection?.emitConnectionError(error)
        case .none:
            break
        }
    }

    /// Immediately close down the connection and emit NO\_ERROR as the reason.
    func shutdownConnectionImmediately() {
        self.eventLoop.preconditionInEventLoop()
        self.logger.trace("Immediately closing connection")
        let action = self.connectionStateMachine.shutdownConnectionImmediately()
        switch action {
        case .shutdown:
            self.connection?.emitConnectionError(
                .init(
                    code: .none,
                    message: "",
                    cause: nil,
                    errorCode: .noError,
                    location: .here()
                )
            )
        }
    }

    // MARK: Closing

    /// Tell the indicated streams that they have been cancelled due to a GOAWAY being sent.
    private func cancelStreamsDueToSendingGoaway(_ ids: [QUICStreamID]) {
        self.eventLoop.assertInEventLoop()
        // Tell each handler that we got cancelled
        for id in ids {
            guard let handler = self.streamHandlers[id] else {
                assertionFailure("Stream \(id) cancelled but we didn't have a handler")
                continue
            }
            handler.cancelStreamDueToSendingGoaway()
        }
    }

    /// Tell the indicated streams that they have been cancelled due to a GOAWAY being received.
    private func cancelStreamsDueToReceivingGoaway(_ ids: [QUICStreamID]) {
        self.eventLoop.assertInEventLoop()
        // Tell each handler that we got cancelled
        for id in ids {
            guard let handler = self.streamHandlers[id] else {
                assertionFailure("Stream \(id) cancelled but we didn't have a handler")
                continue
            }
            handler.cancelStreamDueToReceivedGoaway()
        }
    }

    /// Tell the indicated streams that they have been cancelled due to the connection being closed.
    private func cancelStreamsDueToConnectionClose(_ ids: [QUICStreamID]) {
        self.eventLoop.assertInEventLoop()
        for id in ids {
            guard let handler = self.streamHandlers[id] else {
                assertionFailure("Stream \(id) cancelled but we didn't have a handler")
                continue
            }
            handler.cancelStreamDueToConnectionClose()
        }
    }

    /// Whether a graceful shutdown can be initiated by this endpoint.
    ///
    /// Returns `false` if the connection is not yet open or has already finished, or if a graceful shutdown has already
    /// been initiated.
    func canInitiateGracefulShutdown() -> Bool {
        self.connectionStateMachine.canInitiateGracefulShutdown()
    }

    /// Send a GOAWAY to the remote and begin shutting down the connection.
    ///
    /// - Throws: If the given ID is not valid, for example it is higher than a previously given ID.
    func sendGoaway(goawayID: HTTP3GoawayID) throws {
        self.eventLoop.preconditionInEventLoop()
        let action = self.connectionStateMachine.sendGoaway(goawayID: goawayID)
        switch action {
        case .closeImmediately:
            // We will only reach here if the connection state machine is in the `.notStarted` case; the state machine
            // can only be in the `.notStarted` case if `channelActive` has not been called.
            self.shutdownConnectionImmediately()
        case .sendGoaway(let id, let streamsToCancel, let lowestRejectedStreamID):
            self.logger.trace("Sending goaway", metadata: [LoggingKeys.goawayID: "\(id)"])
            self.outboundControlStreamHandler.sendGoaway(id: id)
            self.cancelStreamsDueToSendingGoaway(streamsToCancel)
            if let lowestRejectedStreamID {
                // These streams will never be opened: drop any datagrams for them.
                self.datagramBuffer.discardDatagrams(forStreamsAtOrAbove: lowestRejectedStreamID)
            }
        case .throwError(let error):
            throw error
        case .none:
            break
        }
    }

    /// Returns the next expected client-initiated bidirectional stream ID, or `nil` if the connection is not in the
    /// `HTTP3ConnectionStateMachine/State/initialized` state.
    func nextExpectedClientInitiatedBidirectionalStreamID() -> QUICStreamID? {
        self.connectionStateMachine.nextExpectedClientInitiatedBidirectionalStreamID()
    }

    private func forceUnwrapQPACKCoder(sourceLocation: HTTP3Error.SourceLocation) -> QPACKCoder {
        if let qpackCoder = self.qpackCoder {
            return qpackCoder
        }
        fatalError(
            """
            QPACKCoder is only released after all streams have been closed. See `assertNoOpenStreamsAndDropQPACKCoder()`.
            Expected to have a QPACKCoder in function: \(sourceLocation.function), file: \(sourceLocation.file), line: \(sourceLocation.line)
            """
        )
    }

    /// Asserts that there are currently no streams open according to the connection state.
    ///
    /// Once all open streams are closed, we can savely drop the QPACKCoder.
    func assertNoOpenStreamsAndDropQPACKCoder() {
        self.connectionStateMachine.assertNoOpenStreams(logger: self.logger)
        self.qpackCoder = nil
    }

    /// Call this when a stream wants to emit a connection-level error.
    func emitConnectionErrorFromStream(_ error: HTTP3Error) {
        self.logger.debug("Emitting connection error", metadata: [LoggingKeys.error: "\(error)"])
        let action = self.connectionStateMachine.emitConnectionErrorFromStream(error: error)
        switch action {
        case .emitConnectionError(let error):
            self.connection?.emitConnectionError(error)
        case .none:
            assertionFailure("Tried to emit stream error when already finished.")
        }
    }

    /// Call this when the remote sends a datagram which can't be accepted, i.e. it can't be parsed
    /// or wasn't negotiated.
    func receivedInvalidDatagram(_ error: HTTP3Error) {
        self.eventLoop.assertInEventLoop()
        self.logger.debug("Emitting connection error", metadata: [LoggingKeys.error: "\(error)"])
        switch self.connectionStateMachine.emitConnectionErrorFromStream(error: error, allowNotStarted: true) {
        case .emitConnectionError(let error):
            self.connection?.emitConnectionError(error)
        case .none:
            ()  // Already closed, nothing to do.
        }
    }

    /// Call this when we catch an error coming in from the remote
    func caughtRemoteError(_ error: HTTP3Error) {
        let action = self.connectionStateMachine.caughtRemoteError(error)
        switch action {
        case .cancelStreams(let ids):
            self.cancelStreamsDueToConnectionClose(ids)
        case nil:
            break
        }
    }
}

@available(*, unavailable)
extension HTTP3ConnectionCoordinator: Sendable {}

extension Channel {
    @available(anyAppleOS 27, *)
    fileprivate func writeStreamType(_ streamType: HTTP3StreamType.Unidirectional) {
        let buffer = self.allocator.buffer(capacity: HTTP3FrameEncoder.Length.streamType(streamType)) {
            HTTP3FrameEncoder.encodeStreamType(streamType, into: &$0)
        }
        self.writeAndFlush(buffer, promise: nil)
    }
}

@available(anyAppleOS 27, *)
extension HTTP3ConnectionCoordinator: HTTP3StreamDelegate {
    func onStreamClosed(_ sawEOF: Bool, streamID: NIOQUICHelpers.QUICStreamID, streamType: HTTP3.HTTP3StreamType.Framed)
    {
        self.onStreamClosed(streamID: streamID, seenEOF: sawEOF, streamType: .init(streamType))
    }

    func onConnectionError(_ error: HTTP3.HTTP3Error) {
        self.emitConnectionErrorFromStream(error)
    }

}

@available(anyAppleOS 27, *)
extension HTTP3ConnectionCoordinator: QPACKConnectionDelegate {
    @inlinable
    func makeOutboundEncoderStream() {
        self.createQPACKEncoderInstructionStream()
    }
}
