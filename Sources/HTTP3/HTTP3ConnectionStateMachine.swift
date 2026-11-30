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

public import Logging
public import NIOQUICHelpers

@available(anyAppleOS 27, *)
public enum HTTP3ConnectionType: Sendable {
    case client
    case server
}

@_spi(PackageInternal)
@available(anyAppleOS 27, *)
public struct HTTP3ConnectionStateMachine: ~Copyable {
    struct InboundStreamCreationState: ~Copyable {
        private enum State: ~Copyable {
            case notCreated
            case created
        }

        private let state: State

        init() {
            self.init(state: .notCreated)
        }

        private init(state: consuming State) {
            self.state = state
        }

        enum StreamReceivedAction {
            case addHandlers
            case emitConnectionError(HTTP3Error)
        }

        mutating func streamReceived() -> StreamReceivedAction {
            switch consume self.state {
            case .notCreated:
                self = .init(state: .created)
                return .addHandlers
            case .created:
                // Receipt of a second instance of either stream type MUST be treated as a connection error of type H3_STREAM_CREATION_ERROR.
                self = .init(state: .created)
                return .emitConnectionError(
                    HTTP3Error(
                        code: .invalidStream,
                        message: "Received a duplicate incoming stream",
                        cause: nil,
                        errorCode: .streamCreationError,
                        location: .here()
                    )
                )
            }
        }
    }

    enum State: ~Copyable {
        case notStarted(NotStarted)
        case initialized(Initialized)
        /// We have shutdown the connection. The QUIC layer below us should also be shutdown, so we should not see any new streams, or any data on existing streams.
        /// If we do, we'll just drop it.
        case finished

        struct NotStarted: ~Copyable {
            /// Our own settings that we will send to the remote.
            let localSettings: HTTP3Settings
            /// The type of the connection (client or server).
            let type: HTTP3ConnectionType
            /// Whether the peer sent any datagrams before the state machine was initialized.
            var receivedDatagrams = false
        }

        struct Initialized: ~Copyable {
            /// Determines the settings that are in effect on the connection.
            enum NegotiatedSettingsState: ~Copyable {
                /// The peer's SETTINGS haven't arrived yet.
                case awaiting(Awaiting)

                /// The peer's SETTINGS have arrived.
                case received(NegotiatedSettings)

                struct Awaiting: ~Copyable {
                    /// The type of the connection (client or server).
                    let type: HTTP3ConnectionType

                    /// Our own settings that we sent to the peer.
                    let localSettings: HTTP3Settings

                    /// Whether the peer sent any datagrams before its SETTINGS arrived.
                    var receivedDatagrams = false
                }

                struct NegotiatedSettings: Hashable, Sendable {
                    /// Whether both peers advertised support for HTTP datagrams.
                    var datagramsSupported: Bool

                    /// Whether the server is willing to receive Extended CONNECT requests.
                    var extendedConnectSupported: Bool

                    init(datagramsSupported: Bool, extendedConnectSupported: Bool) {
                        self.datagramsSupported = datagramsSupported
                        self.extendedConnectSupported = extendedConnectSupported
                    }
                }

                enum SettingsReceivedAction {
                    /// The peer's SETTINGS are now in effect.
                    case applied(NegotiatedSettings)
                    /// A connection error should be emitted.
                    case emitConnectionError(HTTP3Error)
                }

                /// Updates the state with negotiated settings values.
                mutating func settingsReceived(_ peerSettings: HTTP3Settings) -> SettingsReceivedAction {
                    switch consume self {
                    case .awaiting(let awaiting):
                        let datagramsSupported = awaiting.localSettings.h3Datagram && peerSettings.h3Datagram

                        let extendedConnectSupported: Bool
                        switch awaiting.type {
                        case .server:
                            // Only servers can express `SETTINGS_ENABLE_CONNECT_PROTOCOL`. If a client sends us this
                            // setting, it is meaningless; just use the value we sent. See RFC 8441 § 3.
                            extendedConnectSupported = awaiting.localSettings.enableConnectProtocol

                        case .client:
                            extendedConnectSupported = peerSettings.enableConnectProtocol
                        }

                        let negotiatedSettings = NegotiatedSettings(
                            datagramsSupported: datagramsSupported,
                            extendedConnectSupported: extendedConnectSupported
                        )
                        self = .received(negotiatedSettings)

                        if awaiting.receivedDatagrams && !datagramsSupported {
                            // The peer sent us datagrams earlier, and now they sent us a SETTINGS frame with
                            // SETTINGS_H3_DATAGRAM set to 0. We should emit a connection error (see RFC 9297 § 2.1.1).
                            return .emitConnectionError(.datagramsNotNegotiated(location: .here()))
                        }
                        return .applied(negotiatedSettings)

                    case .received:
                        // The control stream validator only lets one SETTINGS frame through.
                        preconditionFailure("The peer's SETTINGS were received twice")
                    }
                }

                /// If we are awaiting the peer's SETTINGS, this method updates the state to mark that the peer has sent
                /// a datagram. This is so that if we later receive the peer's SETTINGS with SETTINGS_H3_DATAGRAM set to
                /// 0, we can emit a connection error.
                mutating func datagramReceived() {
                    switch consume self {
                    case .awaiting(var awaiting):
                        precondition(awaiting.localSettings.h3Datagram)
                        awaiting.receivedDatagrams = true
                        self = .awaiting(awaiting)

                    case .received(let negotiatedSettings):
                        precondition(negotiatedSettings.datagramsSupported)
                        self = .received(negotiatedSettings)
                    }
                }

                /// Whether the peer is allowed to send datagrams, as far as we know so far.
                var datagramsAllowed: Bool {
                    switch self {
                    case .awaiting(let awaiting):
                        return awaiting.localSettings.h3Datagram

                    case .received(let negotiatedSettings):
                        return negotiatedSettings.datagramsSupported
                    }
                }

                /// Whether HTTP datagrams may be used on this connection.
                ///
                /// - Returns: `true` only once the peer's SETTINGS have arrived and both endpoints advertised
                /// `SETTINGS_H3_DATAGRAM` with a value of 1 (RFC 9297 § 2.1.1). Before then, it always returns `false`.
                var datagramsNegotiated: Bool {
                    switch self {
                    case .awaiting:
                        // We have not yet received the peer's SETTINGS frame. Therefore, we cannot say that datagrams
                        // are supported until then.
                        return false

                    case .received(let negotiatedSettings):
                        return negotiatedSettings.datagramsSupported
                    }
                }

                /// Whether Extended CONNECT requests may be used on this connection, i.e. whether the server sent
                /// `SETTINGS_ENABLE_CONNECT_PROTOCOL` with a value of 1 (RFC 9220 § 3).
                ///
                /// - Returns:
                ///   - For clients, `false` until the server's SETTINGS arrive, and from then on, the value of
                ///     `SETTINGS_ENABLE_CONNECT_PROTOCOL` in the server's SETTINGS.
                ///   - For servers, the value of ``HTTP3Settings/enableConnectProtocol`` passed when creating this
                ///     state machine (see ``HTTP3ConnectionStateMachine/init(settings:type:)``).
                var extendedConnectSupported: Bool {
                    switch self {
                    case .awaiting(let awaiting):
                        switch awaiting.type {
                        case .client:
                            // Only servers can express this setting. But we haven't received their SETTINGS yet, so per
                            // RFC 9114 § 7.2.4.2, we just use the default value 0 (RFC 9220) here.
                            return false

                        case .server:
                            // SETTINGS_ENABLE_CONNECT_PROTOCOL is not a negotiable setting; only the server can express
                            // whether it supports it or not. Therefore, if we are a server, we don't need to wait for
                            // the client's SETTINGS to arrive to know whether Extended CONNECT supported.
                            return awaiting.localSettings.enableConnectProtocol
                        }

                    case .received(let negotiatedSettings):
                        return negotiatedSettings.extendedConnectSupported
                    }
                }
            }

            var inboundControlStream: InboundStreamCreationState
            var inboundQPACKDecoderStream: InboundStreamCreationState
            var inboundQPACKEncoderStream: InboundStreamCreationState
            /// The type of the connection (client or server).
            let type: HTTP3ConnectionType
            var streamIDTracker = StreamIDTracker()
            var quiescingState: HTTP3ConnectionQuiescingStateMachine

            var settingsState: NegotiatedSettingsState

            init(notStarted: consuming NotStarted) {
                self.inboundControlStream = .init()
                self.inboundQPACKDecoderStream = .init()
                self.inboundQPACKEncoderStream = .init()
                self.type = notStarted.type
                self.settingsState = .awaiting(
                    NegotiatedSettingsState.Awaiting(
                        type: notStarted.type,
                        localSettings: notStarted.localSettings,
                        receivedDatagrams: notStarted.receivedDatagrams
                    )
                )
                self.quiescingState = .init(type: notStarted.type)
            }
        }
    }

    /// Whether Extended CONNECT requests may be used on this connection, i.e. whether the server sent
    /// `SETTINGS_ENABLE_CONNECT_PROTOCOL` with a value of 1 (RFC 9220 § 3).
    @_spi(PackageInternal)
    public var extendedConnectSupported: Bool {
        switch self.state {
        case .notStarted(let notStarted):
            switch notStarted.type {
            case .client:
                return false

            case .server:
                return notStarted.localSettings.enableConnectProtocol
            }

        case .initialized(let initialized):
            return initialized.settingsState.extendedConnectSupported

        case .finished:
            // A stream can finish being set up after the connection has finished. Nothing may be sent or received on
            // it, so Extended CONNECT isn't allowed either.
            return false
        }
    }

    /// Whether both peers advertised support for HTTP datagrams. Always `false` until the peer's SETTINGS arrive.
    @_spi(PackageInternal)
    public var datagramsNegotiated: Bool {
        switch self.state {
        case .notStarted:
            return false

        case .initialized(let initialized):
            return initialized.settingsState.datagramsNegotiated

        case .finished:
            return false
        }
    }

    private let state: State

    @_spi(PackageInternal)
    public init(settings: HTTP3Settings, type: HTTP3ConnectionType) {
        self.init(state: .notStarted(.init(localSettings: settings, type: type)))
    }

    private init(state: consuming State) {
        self.state = state
    }

    // MARK: Initialization

    @_spi(PackageInternal)
    public enum InitializeAction: Hashable, Sendable {
        case createControlAndDecoderStreams
        case createControlStream
    }

    @_spi(PackageInternal)
    public mutating func initialize() -> InitializeAction? {
        switch consume self.state {
        case .notStarted(let initializedState):
            let localSettings = initializedState.localSettings
            self = .init(
                state: .initialized(
                    .init(
                        notStarted: initializedState
                    )
                )
            )
            // RFC 9204 § 4.2: An endpoint MAY avoid creating a decoder stream if its decoder sets the maximum capacity of the dynamic table to zero.
            if localSettings.qpackMaximumTableCapacity > 0 {
                return .createControlAndDecoderStreams
            } else {
                return .createControlStream
            }
        case .initialized:
            fatalError("Cannot initialize HTTP3 connection twice")
        case .finished:
            self = .init(state: .finished)
            return .none
        }
    }

    // MARK: Datagrams

    @_spi(PackageInternal)
    public enum ReceivedDatagramAction {
        case buffer
        case forward
        case discard
        case connectionError(HTTP3Error)

        @inline(never)
        static func datagramsNotNegotiated(location: HTTP3Error.SourceLocation) -> Self {
            .connectionError(.datagramsNotNegotiated(location: location))
        }
    }

    @_spi(PackageInternal)
    public mutating func receivedDatagram(streamID: QUICStreamID) -> ReceivedDatagramAction {
        switch consume self.state {
        case .notStarted(var notStarted):
            guard notStarted.localSettings.h3Datagram else {
                self = .init(state: .notStarted(notStarted))
                return .datagramsNotNegotiated(location: .here())
            }

            notStarted.receivedDatagrams = true
            self = .init(state: .notStarted(notStarted))
            return .buffer

        case .initialized(var initialized):
            // If the peer's SETTINGS frame hasn't arrived yet but we support receiving datagrams, we buffer the peer's
            // datagrams until they advertise their support.
            guard initialized.settingsState.datagramsAllowed else {
                self = .init(state: .initialized(initialized))
                return .datagramsNotNegotiated(location: .here())
            }

            initialized.settingsState.datagramReceived()

            // If the connection is quiescing then the datagram may never be allowed on some streams.
            if initialized.type == .server {
                if !initialized.quiescingState.inboundRequestStreamAllowed(incomingStreamID: streamID) {
                    self = .init(state: .initialized(initialized))
                    return .discard
                }
            }

            let openness = initialized.streamIDTracker.opennessOfStream(withID: streamID)
            let datagramsNegotiated = initialized.settingsState.datagramsNegotiated
            self = .init(state: .initialized(initialized))

            switch openness {
            case .notYetOpen, .initializing:
                return .buffer
            case .open:
                if datagramsNegotiated {
                    // We only forward datagrams when both peers have advertised support.
                    return .forward
                }
                // Until then, datagrams are buffered.
                return .buffer
            case .closed:
                return .discard
            }

        case .finished:
            self = .init(state: .finished)
            return .discard
        }
    }

    @_spi(PackageInternal)
    public enum SendDatagramAction {
        /// Send the datagram on the connection.
        case send
        /// Drop the datagram and fail any write promise with the given error.
        case drop(HTTP3Error)

        @inline(never)
        static func drop(
            code: HTTP3Error.Code,
            message: String,
            location: HTTP3Error.SourceLocation
        ) -> Self {
            let error = HTTP3Error(code: code, message: message, cause: nil, errorCode: nil, location: location)
            return .drop(error)
        }
    }

    /// Whether a datagram associated with the given stream may be sent to the remote.
    @_spi(PackageInternal)
    public func sendDatagram(streamID: QUICStreamID) -> SendDatagramAction {
        switch self.state {
        case .notStarted:
            return .drop(
                code: .datagramsNotNegotiated,
                message: "Datagrams can't be sent before the connection has been initialized",
                location: .here()
            )

        case .initialized(let initialized):
            guard initialized.settingsState.datagramsNegotiated else {
                return .drop(
                    code: .datagramsNotNegotiated,
                    message: "Datagrams have not been negotiated by both peers",
                    location: .here()
                )
            }

            // Datagrams can only be sent on client initiated bidirectional streams.
            // See: RFC 9297 § 2.1.
            guard streamID.type == .clientInitiatedBidirectional else {
                return .drop(
                    code: .invalidStream,
                    message: "Datagrams can only be sent on client-initiated bidirectional streams",
                    location: .here()
                )
            }

            switch initialized.streamIDTracker.opennessOfStream(withID: streamID) {
            case .open, .initializing:
                return .send
            case .notYetOpen:
                return .drop(
                    code: .invalidStream,
                    message: "Stream \(streamID) hasn't been opened",
                    location: .here()
                )
            case .closed:
                return .drop(
                    code: .invalidStream,
                    message: "Stream \(streamID) is closed",
                    location: .here()
                )
            }

        case .finished:
            return .drop(
                code: .connectionClosed,
                message: "Datagrams can't be sent once the connection has been closed",
                location: .here()
            )
        }
    }

    // Only used for an assertion.
    @_spi(PackageInternal)
    package func isStreamOpen(_ id: QUICStreamID) -> Bool {
        let isOpen: Bool

        switch self.state {
        case .notStarted:
            isOpen = false
        case .initialized(let state):
            switch state.streamIDTracker.opennessOfStream(withID: id) {
            case .open, .initializing:
                isOpen = true
            case .notYetOpen, .closed:
                isOpen = false
            }
        case .finished:
            isOpen = false
        }

        return isOpen
    }

    // MARK: Inbound streams

    @_spi(PackageInternal)
    public enum InboundRequestStreamReceivedAction {
        case addHandlers
        case emitStreamError(HTTP3Error)
        case emitConnectionError(HTTP3Error)
    }

    /// Call this when a new inbound request stream is received.
    ///
    /// - Note: If the stream is accepted, datagrams received for this stream are buffered until
    /// ``requestStreamCanReceiveDatagrams(streamID:)`` is called.
    @_spi(PackageInternal)
    public mutating func inboundRequestStreamReceived(streamID: QUICStreamID) -> InboundRequestStreamReceivedAction {
        precondition(streamID.isBidirectional, "Stream ID \(streamID) was expected to be bidirectional")
        switch consume self.state {
        case .notStarted:
            fatalError("Inbound request stream received before state machine started")
        case .finished:
            // reject this stream
            self = .init(state: .finished)
            return .emitStreamError(.rejectIncomingStreamDueToShuttingDown(location: .here()))
        case .initialized(var initializedState):
            switch initializedState.type {
            case .server:
                precondition(streamID.isClientInitiated, "Stream ID \(streamID) was expected to be client initiated")
                initializedState.streamIDTracker.streamOpened(id: streamID)
                if initializedState.quiescingState.inboundRequestStreamAllowed(incomingStreamID: streamID) {
                    self = .init(state: .initialized(initializedState))
                    return .addHandlers
                } else {
                    // This stream ID is too high, we won't accept it.
                    // When the server cancels a request without performing any application processing, the request is considered "rejected".
                    // The server SHOULD abort its response stream with the error code H3_REQUEST_REJECTED.
                    self = .init(state: .initialized(initializedState))
                    return .emitStreamError(
                        HTTP3Error(
                            code: .rejected,
                            message: "Stream rejected due to server shutting down",
                            cause: nil,
                            errorCode: .requestRejected,
                            location: .here()
                        )
                    )
                }
            case .client:
                precondition(streamID.isServerInitiated, "Stream ID \(streamID) was expected to be server initiated")
                self = .init(state: .finished)
                // 6.1: HTTP/3 does not use server-initiated bidirectional streams, though an extension could define a use for these streams.
                // Clients MUST treat receipt of a server-initiated bidirectional stream as a connection error of type H3_STREAM_CREATION_ERROR unless such an extension has been negotiated.
                return .emitConnectionError(
                    HTTP3Error(
                        code: .streamCreationError,
                        message: "Incoming request stream on client",
                        cause: nil,
                        errorCode: .streamCreationError,
                        location: .here()
                    )
                )
            }
        }
    }

    @_spi(PackageInternal)
    public enum InboundControlStreamReceivedAction {
        case addHandlers
        case emitConnectionError(HTTP3Error)
        case emitStreamError(HTTP3Error)
    }

    @_spi(PackageInternal)
    public mutating func inboundControlStreamReceived(streamID: QUICStreamID) -> InboundControlStreamReceivedAction {
        precondition(streamID.isUnidirectional, "Stream ID \(streamID) was expected to be unidirectional")
        switch consume self.state {
        case .notStarted:
            fatalError("Inbound control stream received before state machine started")
        case .finished:
            // reject this stream
            self = .init(state: .finished)
            return .emitStreamError(.rejectIncomingStreamDueToShuttingDown(location: .here()))
        case .initialized(var initializedState):
            initializedState.streamIDTracker.streamOpened(id: streamID)
            let action = initializedState.inboundControlStream.streamReceived()
            switch action {
            case .addHandlers:
                self = .init(state: .initialized(initializedState))
                return .addHandlers
            case .emitConnectionError(let error):
                self = .init(state: .finished)
                return .emitConnectionError(error)
            }
        }
    }

    @_spi(PackageInternal)
    public enum InboundPushStreamReceivedAction {
        case emitConnectionError(HTTP3Error)
        case emitStreamError(HTTP3Error)
    }

    @_spi(PackageInternal)
    public mutating func inboundPushStreamReceived(streamID: QUICStreamID) -> InboundPushStreamReceivedAction {
        precondition(streamID.isUnidirectional, "Stream ID \(streamID) was expected to be unidirectional")
        switch consume self.state {
        case .notStarted:
            fatalError("Inbound push stream received before state machine started")
        case .finished:
            // reject this stream
            self = .init(state: .finished)
            return .emitStreamError(.rejectIncomingStreamDueToShuttingDown(location: .here()))
        case .initialized(var initializedState):
            initializedState.streamIDTracker.streamOpened(id: streamID)
            switch initializedState.type {
            case .server:
                // RFC 9114 § 6.2.2: Only servers can push; if a server receives a client-initiated push stream,
                // this MUST be treated as a connection error of type H3_STREAM_CREATION_ERROR.
                self = .init(state: .finished)
                return .emitConnectionError(
                    HTTP3Error(
                        code: .streamCreationError,
                        message: "Cannot accept push stream on server",
                        cause: nil,
                        errorCode: .streamCreationError,
                        location: .here()
                    )
                )
            case .client:
                // A client MUST treat receipt of a push stream as a connection error of type H3_ID_ERROR when no
                // MAX_PUSH_ID frame has been sent or when the stream references a push ID that is greater than the maximum push ID.
                // TODO: https://github.com/apple/swift-nio-http3/issues/1
                // Until then, all incoming push streams are an error.
                self = .init(state: .finished)
                return .emitConnectionError(
                    HTTP3Error(
                        code: .streamCreationError,
                        message: "Rejecting inbound push stream with invalid ID",
                        cause: nil,
                        errorCode: .idError,
                        location: .here()
                    )
                )
            }
        }
    }

    @_spi(PackageInternal)
    public enum InboundQPACKStreamReceivedAction {
        case addHandlers
        case emitConnectionError(HTTP3Error)
        case emitStreamError(HTTP3Error)
    }

    @_spi(PackageInternal)
    public mutating func inboundQPACKDecoderStreamReceived(
        streamID: QUICStreamID
    ) -> InboundQPACKStreamReceivedAction {
        precondition(streamID.isUnidirectional, "Stream ID \(streamID) was expected to be unidirectional")
        switch consume self.state {
        case .notStarted:
            fatalError("Inbound decoder stream received before state machine started")
        case .finished:
            // reject this stream
            self = .init(state: .finished)
            return .emitStreamError(.rejectIncomingStreamDueToShuttingDown(location: .here()))
        case .initialized(var initializedState):
            initializedState.streamIDTracker.streamOpened(id: streamID)
            let action = initializedState.inboundQPACKDecoderStream.streamReceived()
            switch action {
            case .addHandlers:
                self = .init(state: .initialized(initializedState))
                return .addHandlers
            case .emitConnectionError(let error):
                self = .init(state: .finished)
                return .emitConnectionError(error)
            }
        }
    }

    @_spi(PackageInternal)
    public mutating func inboundQPACKEncoderStreamReceived(streamID: QUICStreamID) -> InboundQPACKStreamReceivedAction {
        precondition(streamID.isUnidirectional, "Stream ID \(streamID) was expected to be unidirectional")
        switch consume self.state {
        case .notStarted:
            fatalError("Inbound encoder stream received before state machine started")
        case .finished:
            // reject this stream
            self = .init(state: .finished)
            return .emitStreamError(.rejectIncomingStreamDueToShuttingDown(location: .here()))
        case .initialized(var initializedState):
            initializedState.streamIDTracker.streamOpened(id: streamID)
            let action = initializedState.inboundQPACKEncoderStream.streamReceived()
            switch action {
            case .addHandlers:
                self = .init(state: .initialized(initializedState))
                return .addHandlers
            case .emitConnectionError(let error):
                self = .init(state: .finished)
                return .emitConnectionError(error)
            }
        }
    }

    @_spi(PackageInternal)
    public enum InboundUnknownStreamAction {
        case emitStreamError(HTTP3Error)
    }

    @_spi(PackageInternal)
    public mutating func inboundUnknownStreamReceived(
        streamID: QUICStreamID,
        streamType: HTTP3StreamType.Unidirectional
    ) -> InboundUnknownStreamAction {
        precondition(streamID.isUnidirectional, "Stream ID \(streamID) was expected to be unidirectional")
        switch consume self.state {
        case .notStarted:
            fatalError("Inbound stream received before state machine started")
        case .finished:
            // reject this stream
            self = .init(state: .finished)
            return .emitStreamError(.rejectIncomingStreamDueToShuttingDown(location: .here()))
        case .initialized(var initializedState):
            initializedState.streamIDTracker.streamOpened(id: streamID)
            self = .init(state: .initialized(initializedState))
            // We don't understand the stream type
            // RFC 9114: Recipients of unknown stream types MUST either abort reading of the stream or discard incoming data without further processing
            // If reading is aborted, the recipient SHOULD use the H3_STREAM_CREATION_ERROR error code
            return .emitStreamError(
                HTTP3Error(
                    code: .streamCreationError,
                    message: "Rejecting inbound stream of unknown type \(streamType.rawValue)",
                    cause: nil,
                    errorCode: .streamCreationError,
                    location: .here()
                )
            )
        }
    }

    // MARK: Outbound Streams

    @_spi(PackageInternal)
    public mutating func outboundEncoderStreamReady(streamID: QUICStreamID) {
        precondition(streamID.isUnidirectional)
        switch consume self.state {
        case .initialized(var initializedState):
            initializedState.streamIDTracker.streamOpened(id: streamID)
            self = .init(state: .initialized(initializedState))
        case .notStarted:
            fatalError("Outbound encoder stream created before state machine started")
        case .finished:
            self = .init(state: .finished)
        }
    }

    @_spi(PackageInternal)
    public mutating func outboundDecoderStreamReady(streamID: QUICStreamID) {
        precondition(streamID.isUnidirectional)
        switch consume self.state {
        case .initialized(var initializedState):
            initializedState.streamIDTracker.streamOpened(id: streamID)
            self = .init(state: .initialized(initializedState))
        case .notStarted:
            fatalError("Outbound decoder stream created before state machine started")
        case .finished:
            self = .init(state: .finished)
        }
    }

    @_spi(PackageInternal)
    public enum OutboundRequestStreamRequestedAction {
        case create
        case failedToCreateStream(HTTP3Error)
    }

    /// Call this before making a request stream. It will tell you whether or not you may create it.
    @_spi(PackageInternal)
    public mutating func outboundRequestStreamRequested() -> OutboundRequestStreamRequestedAction {
        switch consume self.state {
        case .initialized(let initializedState):
            switch initializedState.type {
            case .client:
                // Need to make sure server isn't quiescing
                switch initializedState.quiescingState.createOutboundRequestStream() {
                case .create:
                    self = .init(state: .initialized(initializedState))
                    return .create
                case .failToCreate(let error):
                    self = .init(state: .initialized(initializedState))
                    return .failedToCreateStream(error)
                }
            case .server:
                self = .init(state: .initialized(initializedState))
                return .failedToCreateStream(
                    HTTP3Error(
                        code: .streamCreationError,
                        message: "Unable to make outbound request stream",
                        cause: nil,
                        errorCode: nil,
                        location: .here()
                    )
                )
            }
        case .notStarted:
            fatalError("Outbound request stream requested before state machine started")
        case .finished:
            self = .init(state: .finished)
            return .failedToCreateStream(
                HTTP3Error(
                    code: .streamCreationError,
                    message: "Connection already closed",
                    cause: nil,
                    errorCode: nil,
                    location: .here()
                )
            )
        }
    }

    /// Call this when a request stream that we asked for has been created.
    ///
    /// - Note: Datagrams received for this stream are buffered until ``requestStreamCanReceiveDatagrams(streamID:)`` is
    ///   called.
    @_spi(PackageInternal)
    public mutating func outboundRequestStreamReady(streamID: QUICStreamID) {
        precondition(streamID.isBidirectional)
        switch consume self.state {
        case .notStarted:
            fatalError("Outbound request stream created before state machine started")
        case .initialized(var initializedState):
            switch initializedState.type {
            case .server:
                preconditionFailure("Servers can't create request streams")
            case .client:
                initializedState.streamIDTracker.streamOpened(id: streamID)
                self = .init(state: .initialized(initializedState))
            }
        case .finished:
            self = .init(state: .finished)
        }
    }

    @_spi(PackageInternal)
    public enum RequestStreamCanReceiveDatagramsAction {
        /// Deliver the datagrams buffered for the stream.
        case deliverBufferedDatagrams

        /// Nothing to do. The stream has closed, or the datagrams for this stream stay buffered until the peer's
        /// SETTINGS arrive.
        case none
    }

    /// Call this once datagrams received for the request stream can be processed. Until then, they're buffered.
    @_spi(PackageInternal)
    public mutating func requestStreamCanReceiveDatagrams(
        streamID: QUICStreamID
    ) -> RequestStreamCanReceiveDatagramsAction {
        precondition(streamID.isBidirectional, "Stream ID \(streamID) is not bidirectional")
        switch consume self.state {
        case .notStarted:
            fatalError("requestStreamCanReceiveDatagrams(streamID:) called before state machine started")

        case .initialized(var initializedState):
            // Mark the stream as able to receive datagrams, if it's still open.
            let isStillOpen = initializedState.streamIDTracker.streamInitialized(id: streamID)

            // Now check if datagrams are supported
            let datagramsNegotiated = initializedState.settingsState.datagramsNegotiated

            self = .init(state: .initialized(initializedState))

            if isStillOpen && datagramsNegotiated {
                return .deliverBufferedDatagrams
            }

            return .none

        case .finished:
            self = .init(state: .finished)
            return .none
        }
    }

    @_spi(PackageInternal)
    public mutating func outboundControlStreamReady(streamID: QUICStreamID) {
        precondition(streamID.isUnidirectional)
        switch consume self.state {
        case .notStarted:
            fatalError("Outbound request stream created before state machine started")
        case .initialized(var initializedState):
            initializedState.streamIDTracker.streamOpened(id: streamID)
            self = .init(state: .initialized(initializedState))
        case .finished:
            self = .init(state: .finished)
        }
    }

    // MARK: Control stream

    @_spi(PackageInternal)
    public enum ControlFrameReceivedAction {
        /// The remote's SETTINGS were processed; do each thing it indicates.
        case onSettings(OnSettings)
        /// A connection error should be emitted
        case emitConnectionError(HTTP3Error)
        /// The following streams should be cancelled (we got a GOAWAY)
        case cancelStreams(ids: [QUICStreamID])
        /// The connection should be immediately closed without an error.
        case closeConnection

        @_spi(PackageInternal)
        public struct OnSettings: Hashable, Sendable {
            /// Whether both peers have agreed to use HTTP datagrams. The outcome must be reported downstream.
            public var datagrams: DatagramsSupport
            /// The peer's maximum QPACK decoder table capacity
            public var qpackMaximumTableCapacity: UInt64
            /// The peer's maximum number of QPACK blocked streams
            public var qpackBlockedStreams: UInt64
            /// Whether the server is willing to receive Extended CONNECT requests (`SETTINGS_ENABLE_CONNECT_PROTOCOL`).
            public var extendedConnect: ExtendedConnectSupport

            @_spi(PackageInternal)
            public enum DatagramsSupport: Hashable, Sendable {
                /// At least one peer did not advertise support for HTTP datagrams.
                case unsupported

                /// Both peers advertised support for HTTP datagrams.
                ///
                /// `streamIDsToNotify` contains the request streams that were opened and initialized before the peer's
                /// SETTINGS arrived. Datagrams received for these streams in the meantime were buffered, and must now
                /// be delivered.
                case supported(streamIDsToNotify: [QUICStreamID])

                /// Whether both peers advertised support for HTTP datagrams.
                public var isSupported: Bool {
                    switch self {
                    case .unsupported:
                        return false

                    case .supported:
                        return true
                    }
                }
            }

            @_spi(PackageInternal)
            public enum ExtendedConnectSupport: Hashable, Sendable {
                /// The server does not support Extended CONNECT.
                case unsupported

                /// The server supports Extended CONNECT.
                ///
                /// `streamIDsToNotify` contains the outbound request streams that were opened before the server's
                /// SETTINGS arrived. These streams must now be notified about the fact that the server supports
                /// Extended CONNECT. This array is empty unless we are the client.
                case supported(streamIDsToNotify: [QUICStreamID])

                /// Whether the server supports Extended CONNECT.
                public var isSupported: Bool {
                    switch self {
                    case .unsupported:
                        return false

                    case .supported:
                        return true
                    }
                }
            }
        }
    }

    @_spi(PackageInternal)
    public mutating func receivedControlFrame(_ frame: HTTP3Frame) -> ControlFrameReceivedAction? {
        switch frame {
        case .settings(let payload):
            let settings = payload.settings
            switch consume self.state {
            case .initialized(var initializedState):
                switch initializedState.settingsState.settingsReceived(settings) {
                case .applied(let negotiatedSettings):
                    let datagramsSupport: ControlFrameReceivedAction.OnSettings.DatagramsSupport
                    if negotiatedSettings.datagramsSupported {
                        // Datagrams received for open request streams were buffered until the peer's SETTINGS
                        // arrived. Now that both peers have advertised support, the buffered datagrams for these
                        // streams must be delivered.
                        let streamIDsToNotify = initializedState.streamIDTracker.getInitializedStreamIDs { streamID in
                            streamID.type == .clientInitiatedBidirectional
                        }
                        datagramsSupport = .supported(streamIDsToNotify: streamIDsToNotify)
                    } else {
                        datagramsSupport = .unsupported
                    }

                    let extendedConnect: ControlFrameReceivedAction.OnSettings.ExtendedConnectSupport
                    if negotiatedSettings.extendedConnectSupported {
                        var streamIDsToNotify: [QUICStreamID] = []
                        // If we are a client, we may have opened outbound request streams before we received the
                        // server's SETTINGS. Now that the server has confirmed they support Extended CONNECT, we need
                        // to inform all open outbound request streams about it.
                        if initializedState.type == .client {
                            streamIDsToNotify = initializedState.streamIDTracker.getOpenStreamIDs { streamID in
                                streamID.type == .clientInitiatedBidirectional
                            }
                        }
                        extendedConnect = .supported(streamIDsToNotify: streamIDsToNotify)
                    } else {
                        extendedConnect = .unsupported
                    }

                    self = .init(state: .initialized(initializedState))
                    return .onSettings(
                        ControlFrameReceivedAction.OnSettings(
                            datagrams: datagramsSupport,
                            qpackMaximumTableCapacity: payload.settings.qpackMaximumTableCapacity,
                            qpackBlockedStreams: payload.settings.qpackBlockedStreams,
                            extendedConnect: extendedConnect
                        )
                    )

                case .emitConnectionError(let error):
                    self = .init(state: .finished)
                    return .emitConnectionError(error)
                }
            case .notStarted:
                fatalError("Inbound control frame received before state machine started")
            case .finished:
                // Drop incoming frames now since we already closed
                self = .init(state: .finished)
                return .none
            }
        case .data, .headers, .pushPromise:
            // The frame validator will prevent this
            fatalError("Invalid frame for control stream")
        case .goaway(let payload):
            let newRemoteGoawayID = payload.id
            switch consume self.state {
            case .initialized(var initializedState):
                switch initializedState.quiescingState.receivedGoaway(newGoawayID: newRemoteGoawayID) {
                case .cancelStreamsOrCloseIfNone(let newMaxStreamID):
                    // Requests equal to or above the indicated ID are cancelled
                    let idsToCancel = initializedState.streamIDTracker.getOpenStreamIDs {
                        $0 >= newMaxStreamID && $0.isBidirectional && $0.isClientInitiated
                    }
                    let hasOpenRequestStreams = initializedState.streamIDTracker.hasOpenRequestStreams()
                    self = .init(state: .initialized(initializedState))
                    if idsToCancel.isEmpty {
                        if hasOpenRequestStreams {
                            // Can't close because we have requests in flight. We'll check again on stream close.
                            return .none
                        } else {
                            // We are a client, we were told to go away, and nothing is in flight
                            return .closeConnection
                        }
                    } else {
                        // There is stuff to be cancelled
                        return .cancelStreams(ids: idsToCancel)
                    }
                case .emitConnectionError(let error):
                    self = .init(state: .finished)
                    return .emitConnectionError(error)
                case .none:
                    // Keep state as it was
                    self = .init(state: .initialized(initializedState))
                    return .none
                }
            case .notStarted:
                fatalError("Received control frame before connection initialized")
            case .finished:
                // Drop incoming frames now since we already closed
                self = .init(state: .finished)
                return .none
            }
        case .maxPushID:
            switch consume self.state {
            case .initialized(let initializedState):
                switch initializedState.type {
                case .client:
                    // RFC 9114 § 7.2.7: A server MUST NOT send a MAX_PUSH_ID frame.
                    // A client MUST treat the receipt of a MAX_PUSH_ID frame as a connection error of type H3_FRAME_UNEXPECTED.
                    self = .init(state: .finished)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Received MAX_PUSH_ID on client",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: .here()
                        )
                    )
                case .server:
                    // TODO: https://github.com/apple/swift-nio-http3/issues/1
                    // Drop push-related stuff for now.
                    self = .init(state: .initialized(initializedState))
                    return nil
                }
            case .notStarted:
                fatalError("Received control frame before connection initialized")
            case .finished:
                // Drop incoming frames now since we already closed
                self = .init(state: .finished)
                return .none
            }
        case .cancelPush:
            // TODO: https://github.com/apple/swift-nio-http3/issues/1
            // Drop push-related stuff for now.
            return nil
        }
    }

    // MARK: Shutdown

    /// Whether a graceful shutdown can be initiated by this endpoint.
    ///
    /// Returns `false` if the connection is not yet open or has already finished, or if a graceful shutdown has already
    /// been initiated.
    @_spi(PackageInternal)
    public func canInitiateGracefulShutdown() -> Bool {
        switch self.state {
        case .notStarted:
            return false

        case .finished:
            return false

        case .initialized(let initializedState):
            return initializedState.quiescingState.canInitiateGracefulShutdown()
        }
    }

    @_spi(PackageInternal)
    public enum CloseAction {
        /// Send a GOAWAY frame containing ``id`` and close any existing streams with an id in ``idsToCancel``.
        ///
        /// Streams with an ID greater than or equal to ``lowestRejectedStreamID`` will be rejected and can therefore
        /// never be created. This is `nil` for clients, whose GOAWAY carries a push ID rather than a stream ID.
        case sendGoaway(
            id: HTTP3GoawayID,
            idsToCancel: [QUICStreamID],
            lowestRejectedStreamID: QUICStreamID?
        )
        /// Throw an error: the caller of this function has made a mistake and gave us an invalid id.
        case throwError(any Error)
        /// Close the connection immediately.
        case closeImmediately
    }

    @_spi(PackageInternal)
    public mutating func sendGoaway(goawayID newLocalMaxID: HTTP3GoawayID) -> CloseAction? {
        switch consume self.state {
        case .notStarted:
            self = .init(state: .finished)
            return .closeImmediately
        case .finished:
            self = .init(state: .finished)
            return nil
        case .initialized(var initializedState):
            let action = initializedState.quiescingState.sendGoaway(goawayID: newLocalMaxID)

            let idsToCancel: [QUICStreamID]
            let lowestRejectedStreamID: QUICStreamID?
            switch initializedState.type {
            case .client:
                // TODO: Once we implement server push, explicitly cancel pushes above the max ID here
                idsToCancel = []
                lowestRejectedStreamID = nil
            case .server:
                // RFC 9114 § 5.2: Upon sending a GOAWAY frame, the endpoint SHOULD explicitly cancel (see Sections 4.1.1 and 7.2.3) any requests or
                // pushes that have identifiers greater than or equal to the one indicated, in order to clean up transport state for the affected streams
                let sentID = QUICStreamID(goawayID: newLocalMaxID)
                idsToCancel = initializedState.streamIDTracker.getOpenStreamIDs {
                    $0 >= sentID && $0.isBidirectional && $0.isClientInitiated
                }
                lowestRejectedStreamID = sentID
            }
            self = .init(state: .initialized(initializedState))
            switch action {
            case .throwError(let error):
                return .throwError(error)
            case .sendGoaway(let id):
                return .sendGoaway(id: id, idsToCancel: idsToCancel, lowestRejectedStreamID: lowestRejectedStreamID)
            }
        }
    }

    /// Returns the next expected client-initiated bidirectional stream ID, or `nil` if the connection is not in the
    /// `.initialized` state.
    @_spi(PackageInternal)
    public func nextExpectedClientInitiatedBidirectionalStreamID() -> QUICStreamID? {
        switch self.state {
        case .notStarted:
            return nil

        case .finished:
            return nil

        case .initialized(let initializedState):
            return initializedState.streamIDTracker.nextExpectedClientInitiatedBidirectionalStreamID()
        }
    }

    @_spi(PackageInternal)
    public enum StreamClosedAction {
        case closeConnection
        case emitConnectionError(HTTP3Error)
    }

    /// Call this to tell the machine that a stream has been closed.
    /// - Parameters:
    ///   - streamID: The ID of the stream which was closed.
    ///   - streamType: The type of the stream which was closed.
    /// - Returns: The next action to take.
    @_spi(PackageInternal)
    public mutating func streamClosed(
        streamID: QUICStreamID,
        streamType: HTTP3StreamType
    ) -> StreamClosedAction? {
        switch consume self.state {
        case .notStarted:
            fatalError("Stream closed before connection initialized")
        case .initialized(var initializedState):
            switch streamType {
            case .request:
                if !initializedState.streamIDTracker.streamClosed(id: streamID) {
                    assertionFailure(
                        "[\(initializedState.type)] Trying to remove a non existent stream \(streamID) from tracker"
                    )
                }
                let hasOpenStreams = initializedState.streamIDTracker.hasOpenRequestStreams()
                switch initializedState.quiescingState.shouldCloseConnection() {
                case .closeIfNoOpenStreams:
                    self = .init(state: .initialized(initializedState))
                    if hasOpenStreams {
                        return .none
                    } else {
                        return .closeConnection
                    }
                case .closeIfExhaustedStreamsAndNonOpen(let maxID):
                    let hasExhaustedStreams = initializedState.streamIDTracker.hasExhaustedSameTypeStreams(
                        withIDsLessThan: maxID
                    )
                    self = .init(state: .initialized(initializedState))
                    if !hasOpenStreams && hasExhaustedStreams {
                        return .closeConnection
                    } else {
                        return .none
                    }
                case .doNotClose:
                    self = .init(state: .initialized(initializedState))
                    return .none
                }
            case .unidirectional(let unidirectionalStreamType):
                if !initializedState.streamIDTracker.streamClosed(id: streamID) {
                    assertionFailure(
                        "[\(initializedState.type)] Trying to remove a non existent stream \(streamID) \(streamType) from tracker"
                    )
                }

                switch unidirectionalStreamType {
                case .control, .qpackEncoder, .qpackDecoder:
                    // RFC 9114 § 6.2.1: If either control stream is closed at any point, this MUST be treated as a connection error of type H3_CLOSED_CRITICAL_STREAM.
                    // RFC 9204 § 4.2: Closure of either [QPACK] unidirectional stream type MUST be treated as a connection error of type H3_CLOSED_CRITICAL_STREAM.
                    let typeName =
                        switch streamID.type {
                        case .serverInitiatedBidirectional, .serverInitiatedUnidirectional: "server-initiated"
                        case .clientInitiatedBidirectional, .clientInitiatedUnidirectional: "client-initiated"
                        }
                    self = .init(state: .finished)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .criticalStreamClosed,
                            message: "The \(typeName) \(unidirectionalStreamType) stream was closed",
                            cause: nil,
                            errorCode: .closedCriticalStream,
                            location: .here()
                        )
                    )
                case .push, .unknown:
                    self = .init(state: .initialized(initializedState))
                }
                return nil
            }
        case .finished:
            // We don't care about tracking streams anymore (in fact, we can't). Just ignore it
            self = .init(state: .finished)
            return nil
        }
    }

    @_spi(PackageInternal)
    public enum ShutdownCompleteAction: Hashable {
        /// The connection should be closed now
        case shutdown
    }

    /// Call this when the connection has been completely shut down for any reason.
    @_spi(PackageInternal)
    public mutating func shutdownConnectionImmediately() -> ShutdownCompleteAction {
        // TODO: verify that we really did close all bidi streams?
        // There will still be open streams here if the connection channel was closed suddenly rather than gracefully.
        self = .init(state: .finished)
        return .shutdown
    }

    /// Assert that there are no open streams right now.
    @_spi(PackageInternal)
    public func assertNoOpenStreams(logger: Logger) {
        switch self.state {
        case .initialized(let initialized):
            let openStreams = initialized.streamIDTracker.openStreams
            if !openStreams.isEmpty {
                logger.debug("Unexpected open streams \(openStreams)")
                assertionFailure()
            }
        default:
            break
        }
    }

    @_spi(PackageInternal)
    public enum EmitConnectionErrorAction {
        case emitConnectionError(HTTP3Error)
        case none
    }

    /// Call this when a stream wants to emit a connection-level error.
    @_spi(PackageInternal)
    public mutating func emitConnectionErrorFromStream(
        error: HTTP3Error,
        allowNotStarted: Bool = false
    ) -> EmitConnectionErrorAction {
        switch consume self.state {
        case .finished:
            // We already finished, so emitting a connection error is now pointless.
            self = .init(state: .finished)
            return .none
        case .initialized:
            self = .init(state: .finished)
            return .emitConnectionError(error)
        case .notStarted:
            if allowNotStarted {
                self = .init(state: .finished)
                return .emitConnectionError(error)
            } else {
                fatalError("Stream emitted connection error before started")
            }
        }
    }

    @_spi(PackageInternal)
    public enum CaughtRemoteErrorAction {
        /// Cancel these streams because the remote closed the connection.
        case cancelStreams([QUICStreamID])
    }

    /// Call this when the remote sends us an error.
    @_spi(PackageInternal)
    public mutating func caughtRemoteError(_: HTTP3Error) -> CaughtRemoteErrorAction? {
        switch consume self.state {
        case .initialized(let initializedState):
            let idsToCancel = initializedState.streamIDTracker.getOpenStreamIDs {
                $0.isBidirectional
            }
            self = .init(state: .finished)
            return .cancelStreams(idsToCancel)
        case .notStarted:
            self = .init(state: .finished)
            return nil
        case .finished:
            self = .init(state: .finished)
            return nil
        }
    }
}

@available(anyAppleOS 27, *)
extension HTTP3Error {
    fileprivate static func datagramsNotNegotiated(location: SourceLocation) -> Self {
        .init(
            code: .datagramsNotNegotiated,
            message: "Received an HTTP datagram but datagrams weren't negotiated by both peers",
            cause: nil,
            errorCode: .generalProtocolError,
            location: location
        )
    }

    fileprivate static func rejectIncomingStreamDueToShuttingDown(location: SourceLocation) -> Self {
        .init(
            code: .streamCreationError,
            message: "Endpoint is shutting down",
            cause: nil,
            errorCode: .streamCreationError,
            location: location
        )
    }
}
