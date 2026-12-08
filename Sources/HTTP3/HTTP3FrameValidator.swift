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

import HTTPTypes

/// Validates incoming and outgoing frames to be a valid sequence for a given stream type.
@available(anyAppleOS 27, *)
enum HTTP3FrameValidator: ~Copyable {
    case incomingControlStream(IncomingControlStreamValidator)
    case outgoingControlStream(OutgoingControlStreamValidator)
    case incomingPushStream(IncomingPushStreamValidator)
    case outgoingPushStream(OutgoingPushStreamValidator)
    case incomingRequestStream(ServerRequestStreamValidator)
    case outgoingRequestStream(ClientRequestStreamValidator)

    /// Checks the order of frames is valid for a control stream.
    /// I.e. first the settings, and then anything but settings after that.
    /// This works for outbound and inbound streams.
    struct ControlStreamSequenceValidator: ~Copyable {
        private enum State: ~Copyable {
            case awaitingSettings
            case gotSettings
            case previousError
        }

        private let state: State

        init() {
            self.init(state: .awaitingSettings)
        }

        private init(state: consuming State) {
            self.state = state
        }

        mutating func processUnknownFrame() -> UnknownFrameAction {
            // RFC 9114 § 9: where a known frame type is required to be in a specific location, such as the SETTINGS frame as the first frame of
            // the control stream (see Section 6.2.1), an unknown frame type does not satisfy that requirement and SHOULD be treated as an error.
            switch consume self.state {
            case .awaitingSettings:
                self = .init(state: .previousError)
                return .emitConnectionError(
                    HTTP3Error(
                        code: .firstControlFrameNotSettings,
                        message: "Expected settings, got unknown",
                        cause: nil,
                        errorCode: .missingSettings,
                        location: .here()
                    )
                )
            case .gotSettings:
                self = .init(state: .gotSettings)
                return .dropFrame
            case .previousError:
                self = .init(state: .previousError)
                return .previousError
            }
        }

        mutating func processNextFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            // RFC 9114 § 7.2.4: A SETTINGS frame MUST be sent as the first frame of each control stream (see Section 6.2.1) by each peer, and it MUST NOT be sent subsequently.
            // RFC 9114 § 7: Only CANCEL_PUSH, GOAWAY and MAX_PUSH_ID are allowed after the first settings frame.
            switch consume self.state {
            case .awaitingSettings:
                switch frame {
                case .settings:
                    self = .init(state: .gotSettings)
                    return .forwardFrame(frame)
                case .cancelPush, .goaway, .maxPushID, .data, .headers, .pushPromise:
                    self = .init(state: .previousError)
                    // If the first frame of the control stream is any other frame type, this MUST be treated as a connection error of type H3_MISSING_SETTINGS
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .firstControlFrameNotSettings,
                            message: "Expected settings, got \(frame.type)",
                            cause: nil,
                            errorCode: .missingSettings,
                            location: .here()
                        )
                    )
                }
            case .gotSettings:
                switch frame {
                case .data, .headers, .pushPromise:
                    self = .init(state: .previousError)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Expected cancelPush or goaway or maxPushID, got \(frame.type)",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: .here()
                        )
                    )
                case .settings:
                    // if we already got settings, we must not get settings again
                    @inline(never)
                    func duplicateSettingsError(location: HTTP3Error.SourceLocation) -> HTTP3Error {
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Received a second settings frame",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: location
                        )
                    }
                    self = .init(state: .previousError)
                    return .emitConnectionError(duplicateSettingsError(location: .here()))
                case .cancelPush, .goaway, .maxPushID:
                    self = .init(state: .gotSettings)
                    return .forwardFrame(frame)
                }
            case .previousError:
                self = .init(state: .previousError)
                return .previousError
            }
        }
    }

    /// Checks the order of frames is valid for a push stream.
    /// TODO: https://github.com/apple/swift-nio-http3/issues/1
    /// Not implemented yet,  only validates the frame types. This works for outbound and inbound streams.
    struct PushStreamSequenceValidator: ~Copyable {
        private enum State: ~Copyable {
            case none
            case previousError
        }

        private let state: State

        private init(state: consuming State) {
            self.state = state
        }

        init() {
            self.init(state: .none)
        }

        mutating func processNextFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            // For now, we are only implementing the frame types which are allowed
            // RFC 9114 § 7: Only headers and data frames are allowed in push streams
            switch consume self.state {
            case .none:
                switch frame {
                case .headers, .data:
                    self = .init(state: .none)
                    return .forwardFrame(frame)
                case .cancelPush, .goaway, .maxPushID, .settings, .pushPromise:
                    self = .init(state: .previousError)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Expected headers or data, got \(frame.type)",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: .here()
                        )
                    )
                }
            case .previousError:
                self = .init(state: .previousError)
                return .previousError
            }
        }
    }

    /// Checks the order of frames read and written is correct for a request stream.
    /// It looks at both request and response frames.
    /// When using this validator for a client, the request frames are the outbound and the response frames are inbound.
    /// This is reversed for a server.
    private struct RequestStreamValidator: ~Copyable {
        /// Models the state of one side of the connection.
        enum State {
            /// Nothing has happened yet.
            case idle
            /// Headers have been processed. We may or may not have also received data.
            case headersProcessed(ContentLengthVerifier, requestMethod: HTTPRequest.Method)
            /// Trailers have been processed. Nothing more should be received now.
            case trailersProcessed(requestMethod: HTTPRequest.Method)
            /// We previously hit an error so we're refusing to do anything now.
            case previousError
        }

        private var requestState: State
        private var responseState: State

        private init(requestState: consuming State, responseState: consuming State) {
            self.requestState = requestState
            self.responseState = responseState
        }

        init() {
            self.init(requestState: .idle, responseState: .idle)
        }

        mutating func processResponseFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            let existingRequestState = self.requestState
            let existingResponseState = self.responseState
            _ = consume self  // Force us to always choose a new state
            switch (existingRequestState, existingResponseState) {
            case (.idle, _):
                // There is no request yet, we can't have a response
                self = .init(requestState: existingRequestState, responseState: .previousError)
                return .emitStreamError(
                    HTTP3Error(
                        code: .malformedMessage,
                        message: "A HTTP response was sent before a request",
                        cause: nil,
                        errorCode: .messageError,
                        location: .here()
                    )
                )
            case (.previousError, _), (_, .previousError):
                // we previously hit an error, so we refuse to do anything now
                self = .init(requestState: existingRequestState, responseState: existingResponseState)
                return .previousError
            case (.headersProcessed(_, let requestMethod), .idle), (.trailersProcessed(let requestMethod), .idle):
                // response side is idle, so we haven't received anything yet. Expect head
                switch frame {
                case .headers(let headers):
                    // A response MAY consist of multiple messages when and only when one or more interim responses (1xx; see Section 15.2 of [HTTP]) precede a final response to the same request.
                    // Interim responses do not contain content or trailer sections.
                    if headers.representsInterimResponse {
                        // This header doesn't affect our state because it's interim. We just pass it through
                        self = .init(requestState: existingRequestState, responseState: existingResponseState)
                        return .forwardFrame(frame)
                    } else {
                        switch ContentLengthVerifier.verifyingResponse(headers.fields, requestMethod: requestMethod) {
                        case .valid(let verifier):
                            self = .init(
                                requestState: existingRequestState,
                                responseState: .headersProcessed(verifier, requestMethod: requestMethod)
                            )
                            return .forwardFrame(frame)
                        case .malformed(let error):
                            self = .init(requestState: existingRequestState, responseState: .previousError)
                            return .emitStreamError(HTTP3Error(error, location: .here()))
                        }
                    }
                case .data, .pushPromise, .maxPushID, .goaway, .settings, .cancelPush:
                    self = .init(requestState: existingRequestState, responseState: .previousError)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Expected headers, got \(frame.type)",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: .here()
                        )
                    )
                }
            case (.headersProcessed, .headersProcessed(let verifier, let requestMethod)),
                (.trailersProcessed, .headersProcessed(let verifier, let requestMethod)):
                // response side is headersProcessed. Expect data or trailers
                switch frame {
                case .headers:
                    // These are the trailers
                    switch verifier.endOfMessage() {
                    case .valid:
                        self = .init(
                            requestState: existingRequestState,
                            responseState: .trailersProcessed(requestMethod: requestMethod)
                        )
                        return .forwardFrame(frame)
                    case .malformed(let error):
                        self = .init(requestState: existingRequestState, responseState: .previousError)
                        return .emitStreamError(HTTP3Error(error, location: .here()))
                    }
                case .data(let data):
                    switch verifier.receivedData(length: data.payload.readableBytes) {
                    case .valid(let verifier):
                        self = .init(
                            requestState: existingRequestState,
                            responseState: .headersProcessed(verifier, requestMethod: requestMethod)
                        )
                        return .forwardFrame(frame)
                    case .malformed(let error):
                        self = .init(requestState: existingRequestState, responseState: .previousError)
                        return .emitStreamError(HTTP3Error(error, location: .here()))
                    }
                case .pushPromise, .maxPushID, .goaway, .settings, .cancelPush:
                    self = .init(requestState: existingRequestState, responseState: .previousError)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Expected headers or data, got \(frame.type)",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: .here()
                        )
                    )
                }
            case (.headersProcessed, .trailersProcessed), (.trailersProcessed, .trailersProcessed):
                switch frame {
                case .cancelPush, .goaway, .maxPushID, .settings, .pushPromise, .data, .headers:
                    // response side is trailersProcessed. We should not be receiving anything more
                    self = .init(requestState: existingRequestState, responseState: .previousError)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Expected no further frames after response trailers, got \(frame.type)",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: .here()
                        )
                    )
                }
            }
        }

        mutating func processRequestFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            // Receipt of an invalid sequence of frames MUST be treated as a connection error of type H3_FRAME_UNEXPECTED
            let existingRequestState = self.requestState
            let existingResponseState = self.responseState
            _ = consume self  // Force us to always choose a new state
            switch (existingRequestState, existingResponseState) {
            case (.previousError, _), (_, .previousError):
                // we previously hit an error, so we refuse to do anything now
                self = .init(requestState: existingRequestState, responseState: existingResponseState)
                return .previousError
            case (.idle, _):
                // This should be headers
                switch frame {
                case .headers(let headers):
                    guard
                        let requestMethod = headers.fields.first(where: { $0.name == .method })
                            .flatMap({ HTTPRequest.Method($0.value) })
                    else {
                        self = .init(requestState: .previousError, responseState: existingResponseState)
                        return .emitStreamError(
                            HTTP3Error(
                                code: .malformedMessage,
                                message: "Request is missing a valid :method",
                                cause: nil,
                                errorCode: .messageError,
                                location: .here()
                            )
                        )
                    }
                    switch ContentLengthVerifier.verifyingRequest(headers.fields, requestMethod: requestMethod) {
                    case .valid(let verifier):
                        self = .init(
                            requestState: .headersProcessed(verifier, requestMethod: requestMethod),
                            responseState: existingResponseState
                        )
                        return .forwardFrame(frame)
                    case .malformed(let error):
                        self = .init(requestState: .previousError, responseState: existingResponseState)
                        return .emitStreamError(HTTP3Error(error, location: .here()))
                    }
                case .cancelPush, .goaway, .maxPushID, .settings, .pushPromise, .data:
                    self = .init(requestState: .previousError, responseState: existingResponseState)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Expected headers, got \(frame.type)",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: .here()
                        )
                    )
                }
            case (.headersProcessed(let verifier, let requestMethod), _):
                // This should be data or trailers
                switch frame {
                case .headers:
                    // these are the trailers
                    switch verifier.endOfMessage() {
                    case .valid:
                        self = .init(
                            requestState: .trailersProcessed(requestMethod: requestMethod),
                            responseState: existingResponseState
                        )
                        return .forwardFrame(frame)
                    case .malformed(let error):
                        self = .init(requestState: .previousError, responseState: existingResponseState)
                        return .emitStreamError(HTTP3Error(error, location: .here()))
                    }
                case .data(let data):
                    // This is the body
                    switch verifier.receivedData(length: data.payload.readableBytes) {
                    case .valid(let verifier):
                        self = .init(
                            requestState: .headersProcessed(verifier, requestMethod: requestMethod),
                            responseState: existingResponseState
                        )
                        return .forwardFrame(frame)
                    case .malformed(let error):
                        self = .init(requestState: .previousError, responseState: existingResponseState)
                        return .emitStreamError(HTTP3Error(error, location: .here()))
                    }
                case .cancelPush, .goaway, .maxPushID, .settings, .pushPromise:
                    // Any other frame is an error
                    self = .init(requestState: .previousError, responseState: existingResponseState)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Expected headers or data, got \(frame.type)",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: .here()
                        )
                    )
                }
            case (.trailersProcessed, _):
                switch frame {
                case .cancelPush, .goaway, .maxPushID, .settings, .pushPromise, .data, .headers:
                    // We already got request trailers, so nothing more can go in the request now
                    self = .init(requestState: .previousError, responseState: existingResponseState)
                    return .emitConnectionError(
                        HTTP3Error(
                            code: .unexpectedFrame,
                            message: "Expected no further frames after request trailers, got \(frame.type)",
                            cause: nil,
                            errorCode: .frameUnexpected,
                            location: .here()
                        )
                    )
                }
            }
        }

        /// Records that the inbound request stream has closed.
        mutating func processInboundRequestStreamClosed() -> InboundClosedAction {
            let requestState = self.requestState
            switch requestState {
            case .idle:
                // The input closed before we saw a *complete* request. Per RFC 9114 § 4.1:
                // "If a client-initiated stream terminates without enough of the HTTP message to provide a complete
                //  response, the server SHOULD abort its response stream with the error code H3\_REQUEST\_INCOMPLETE".
                //
                // We therefore need to reset the stream.
                self = .init(requestState: .previousError, responseState: .previousError)
                return .resetStream(
                    HTTP3Error(
                        code: .peerTerminatedInboundStream,
                        message: "Inbound request stream closed before a complete request was received",
                        cause: nil,
                        errorCode: .requestIncomplete,
                        location: .here()
                    )
                )

            case .headersProcessed(let verifier, _):
                switch verifier.endOfMessage() {
                case .valid:
                    return .doNothing
                case .malformed(let error):
                    // Content-length mismatch: the request is malformed (RFC 9114 § 4.1.2).
                    self = .init(requestState: .previousError, responseState: .previousError)
                    return .resetStream(HTTP3Error(error, location: .here()))
                }

            case .trailersProcessed:
                // If we have processed trailers, we have seen the full request.
                return .doNothing

            case .previousError:
                // There was already an error. That will result in the stream closing anyway.
                return .doNothing
            }
        }

        /// Records that the inbound response stream has closed.
        func processInboundResponseStreamClosed() -> InboundClosedAction {
            switch self.responseState {
            case .idle:
                // The input closed before we saw a *complete* response. Per RFC 9114 § 4.1.1:
                // "... if a stream is cancelled after receiving a partial response, the response SHOULD NOT be used".
                //
                // We therefore need to inform the downstream so they can decide what to do with the incomplete response.
                //
                // This is not a stream or connection error, so we don't modify the request or response state.
                return .notifyDownstream(
                    HTTP3Error(
                        code: .peerTerminatedInboundStream,
                        message: "Inbound response stream closed before a complete response was received",
                        cause: nil,
                        errorCode: nil,
                        location: .here()
                    )
                )

            case .headersProcessed(let verifier, _):
                switch verifier.endOfMessage() {
                case .valid:
                    return .doNothing
                case .malformed(let error):
                    // Content-length mismatch: the response is malformed (RFC 9114 § 4.1.2).
                    return .resetStream(HTTP3Error(error, location: .here()))
                }

            case .trailersProcessed:
                // If we have processed trailers, we have seen the full response.
                return .doNothing

            case .previousError:
                // There was already an error. That will result in the stream closing anyway.
                return .doNothing
            }
        }
    }

    /// The action to take when the inbound side of a stream closes.
    enum InboundClosedAction {
        /// We received the full request or response before the inbound closed. As such, there is nothing to do.
        case doNothing

        /// The inbound closed before we received the full response. The downstream should be notified so they can
        /// decide what to do with the partial response.
        case notifyDownstream(HTTP3Error)

        /// The inbound closed before we received the full request. Per RFC 9114 § 4.1, the server should abort the
        /// response stream by sending a RESET_STREAM frame.
        case resetStream(HTTP3Error)
    }

    struct ServerRequestStreamValidator: ~Copyable {
        private var underlying = RequestStreamValidator()

        /// Validates an inbound request frame.
        mutating func processInboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            self.underlying.processRequestFrame(frame)
        }

        /// Validates an outbound response frame.
        mutating func processOutboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            self.underlying.processResponseFrame(frame)
        }

        /// Records that the inbound request stream has closed.
        mutating func processInboundClosed() -> InboundClosedAction {
            self.underlying.processInboundRequestStreamClosed()
        }
    }

    struct ClientRequestStreamValidator: ~Copyable {
        private var underlying = RequestStreamValidator()

        /// Validates an inbound response frame.
        mutating func processInboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            self.underlying.processResponseFrame(frame)
        }

        /// Validates an outbound request frame.
        mutating func processOutboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            self.underlying.processRequestFrame(frame)
        }

        /// Records that the inbound response stream has closed.
        func processInboundClosed() -> InboundClosedAction {
            self.underlying.processInboundResponseStreamClosed()
        }
    }

    /// Checks that incoming frames are in the right order for a control stream, and that there are no outgoing frames.
    struct IncomingControlStreamValidator: ~Copyable {
        private var sequenceValidator = ControlStreamSequenceValidator()

        mutating func processInboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            // The only thing to check is the ordering, we don't need to do anything more than the sequence validator
            self.sequenceValidator.processNextFrame(frame)
        }

        mutating func processOutboundFrame(_: HTTP3Frame) -> ProcessFrameAction {
            .emitConnectionError(
                HTTP3Error(
                    code: .invalidStream,
                    message: "Tried to write on an incoming unidirectional control stream",
                    cause: nil,
                    errorCode: nil,
                    location: .here()
                )
            )
        }

        mutating func processInboundUnknownFrame() -> UnknownFrameAction {
            self.sequenceValidator.processUnknownFrame()
        }
    }

    /// Checks that outgoing frames are in the right order for a control stream, and there are no incoming frames.
    struct OutgoingControlStreamValidator: ~Copyable {
        private var sequenceValidator = ControlStreamSequenceValidator()

        mutating func processInboundFrame(_: HTTP3Frame) -> ProcessFrameAction {
            .emitConnectionError(
                HTTP3Error(
                    code: .invalidStream,
                    message: "Tried to read on an outgoing unidirectional control stream",
                    cause: nil,
                    errorCode: nil,
                    location: .here()
                )
            )
        }

        mutating func processOutboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            // The only thing to check is the ordering, we don't need to do anything more than the sequence validator
            self.sequenceValidator.processNextFrame(frame)
        }

        mutating func processInboundUnknownFrame() -> UnknownFrameAction {
            .emitConnectionError(
                HTTP3Error(
                    code: .invalidStream,
                    message: "Tried to read on an outgoing unidirectional control stream",
                    cause: nil,
                    errorCode: nil,
                    location: .here()
                )
            )
        }
    }

    /// Checks that incoming frames are in the right order for a push stream, and there are no outgoing frames.
    struct IncomingPushStreamValidator: ~Copyable {
        private var sequenceValidator = PushStreamSequenceValidator()

        mutating func processInboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            // The only thing to check is the ordering, we don't need to do anything more than the sequence validator
            self.sequenceValidator.processNextFrame(frame)
        }

        mutating func processOutboundFrame(_: HTTP3Frame) -> ProcessFrameAction {
            .emitConnectionError(
                HTTP3Error(
                    code: .invalidStream,
                    message: "Tried to write on an incoming unidirectional push stream",
                    cause: nil,
                    errorCode: nil,
                    location: .here()
                )
            )
        }
    }

    /// Checks that outgoing frames are in the right order for a push stream, and there are no incoming frames.
    struct OutgoingPushStreamValidator: ~Copyable {
        private var sequenceValidator = PushStreamSequenceValidator()

        mutating func processInboundFrame(_: HTTP3Frame) -> ProcessFrameAction {
            .emitConnectionError(
                HTTP3Error(
                    code: .invalidStream,
                    message: "Tried to read on an outgoing unidirectional push stream",
                    cause: nil,
                    errorCode: nil,
                    location: .here()
                )
            )
        }

        mutating func processOutboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
            // The only thing to check is the ordering, we don't need to do anything more than the sequence validator
            self.sequenceValidator.processNextFrame(frame)
        }
    }

    init(streamType: HTTP3StreamType.Framed, incoming: Bool) {
        switch (streamType, incoming) {
        case (.control, true): self = .incomingControlStream(.init())
        case (.request, true): self = .incomingRequestStream(.init())
        case (.push, true): self = .incomingPushStream(.init())
        case (.control, false): self = .outgoingControlStream(.init())
        case (.request, false): self = .outgoingRequestStream(.init())
        case (.push, false): self = .outgoingPushStream(.init())
        }
    }

    enum ProcessFrameAction {
        case forwardFrame(HTTP3Frame)
        case emitConnectionError(HTTP3Error)
        case emitStreamError(HTTP3Error)
        case previousError
    }

    mutating func processInboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
        switch consume self {
        case .incomingControlStream(var v):
            let result = v.processInboundFrame(frame)
            self = .incomingControlStream(v)
            return result
        case .outgoingControlStream(var v):
            let result = v.processInboundFrame(frame)
            self = .outgoingControlStream(v)
            return result
        case .incomingRequestStream(var v):
            let result = v.processInboundFrame(frame)
            self = .incomingRequestStream(v)
            return result
        case .outgoingRequestStream(var v):
            let result = v.processInboundFrame(frame)
            self = .outgoingRequestStream(v)
            return result
        case .incomingPushStream(var v):
            let result = v.processInboundFrame(frame)
            self = .incomingPushStream(v)
            return result
        case .outgoingPushStream(var v):
            let result = v.processInboundFrame(frame)
            self = .outgoingPushStream(v)
            return result
        }
    }

    mutating func processOutboundFrame(_ frame: HTTP3Frame) -> ProcessFrameAction {
        switch consume self {
        case .incomingControlStream(var v):
            let result = v.processOutboundFrame(frame)
            self = .incomingControlStream(v)
            return result
        case .outgoingControlStream(var v):
            let result = v.processOutboundFrame(frame)
            self = .outgoingControlStream(v)
            return result
        case .incomingRequestStream(var v):
            let result = v.processOutboundFrame(frame)
            self = .incomingRequestStream(v)
            return result
        case .outgoingRequestStream(var v):
            let result = v.processOutboundFrame(frame)
            self = .outgoingRequestStream(v)
            return result
        case .incomingPushStream(var v):
            let result = v.processOutboundFrame(frame)
            self = .incomingPushStream(v)
            return result
        case .outgoingPushStream(var v):
            let result = v.processOutboundFrame(frame)
            self = .outgoingPushStream(v)
            return result
        }
    }

    enum UnknownFrameAction {
        case dropFrame
        case emitConnectionError(HTTP3Error)
        case previousError
    }

    mutating func processInboundUnknownFrame() -> UnknownFrameAction {
        // Only the control stream cares about unknown frames, the other streams can just drop it.
        switch consume self {
        case .incomingControlStream(var v):
            let result = v.processInboundUnknownFrame()
            self = .incomingControlStream(v)
            return result
        case .outgoingControlStream(var v):
            let result = v.processInboundUnknownFrame()
            self = .outgoingControlStream(v)
            return result
        case .incomingRequestStream(let v):
            self = .incomingRequestStream(v)
            return .dropFrame
        case .outgoingRequestStream(let v):
            self = .outgoingRequestStream(v)
            return .dropFrame
        case .incomingPushStream(let v):
            self = .incomingPushStream(v)
            return .dropFrame
        case .outgoingPushStream(let v):
            self = .outgoingPushStream(v)
            return .dropFrame
        }
    }

    /// Records that the inbound side of the stream has closed.
    mutating func processInboundClosed() -> InboundClosedAction {
        switch self {
        case .incomingRequestStream(var validator):
            let result = validator.processInboundClosed()
            self = .incomingRequestStream(validator)
            return result

        case .outgoingRequestStream(let validator):
            let result = validator.processInboundClosed()
            self = .outgoingRequestStream(validator)
            return result

        case .incomingControlStream(let validator):
            self = .incomingControlStream(validator)
            return .doNothing

        case .outgoingControlStream(let validator):
            self = .outgoingControlStream(validator)
            return .doNothing

        case .incomingPushStream(let validator):
            self = .incomingPushStream(validator)
            return .doNothing

        case .outgoingPushStream(let validator):
            self = .outgoingPushStream(validator)
            return .doNothing
        }
    }
}

@available(anyAppleOS 27, *)
extension HTTP3Frame {
    @_spi(PackageInternal)
    public var type: HTTP3FrameType {
        switch self {
        case .headers: return .headers
        case .data: return .data
        case .cancelPush: return .cancelPush
        case .settings: return .settings
        case .goaway: return .goaway
        case .maxPushID: return .maxPushID
        case .pushPromise: return .pushPromise
        }
    }
}

@available(anyAppleOS 27, *)
extension HTTP3Error {
    fileprivate init(_ error: ContentLengthVerifier.Error, location: SourceLocation) {
        self.init(
            code: .malformedMessage,
            message: error.description,
            cause: error,
            errorCode: .messageError,
            location: location
        )
    }
}
