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

package import HTTPTypes

/// Validates the order of the messages on a request stream (RFC 9114 § 4.1), and that their content matches their
/// content-length (RFC 9114 § 4.1.2).
///
/// "Inbound" is the peer's message: the request for a server, the response for a client. Each message is a head (for
/// a response, possibly preceded by interim responses), any number of body parts, and optional trailers.
///
/// The validator works on message events rather than frames, so it doesn't care how the frames are parsed or encoded:
/// ``receivedFrame(_:length:)`` checks the type and length of the next frame before its payload is parsed, and
/// ``decodedHead(isInformational:fields:requestMethod:)`` records the head once it has been decoded.
/// ``receivedEnd()`` records the FIN.
///
/// A rejected frame or head leaves the state as it was. The validator doesn't remember errors: the caller decides
/// what an error means for the stream, and stops using the validator once the stream failed.
@available(anyAppleOS 27, *)
package struct HTTP3RequestStreamValidator: Sendable, ~Copyable {
    private enum InboundState: ~Copyable {
        /// Waiting for the (final) head. Interim responses bring a client back here. A HEADERS frame moves to
        /// `decodingHead`, the FIN to `ended`.
        case awaitingHead
        /// ``InboundFrameAction/decodeHead`` announced a head, which hasn't been recorded yet. An informational head
        /// moves back to `awaitingHead`, any other head to `awaitingBodyOrTrailers`. The FIN moves to `ended`.
        case decodingHead
        /// The final head was recorded, and the verifier counts the body against its content-length. Trailers or the
        /// FIN move to `ended`.
        case awaitingBodyOrTrailers(ContentLengthVerifier)
        /// Trailers or the FIN ended the message, complete or not. No more frames may follow.
        case ended
    }

    /// Whether this is the client's or the server's end of the stream.
    let connectionType: HTTP3ConnectionType

    private let inboundState: InboundState

    private var isServer: Bool {
        self.connectionType == .server
    }

    private var isDecodingHead: Bool {
        switch self.inboundState {
        case .decodingHead: true
        case .awaitingHead: false
        case .awaitingBodyOrTrailers: false
        case .ended: false
        }
    }

    package init(connectionType: HTTP3ConnectionType) {
        self.init(connectionType: connectionType, inboundState: .awaitingHead)
    }

    private init(connectionType: HTTP3ConnectionType, inboundState: consuming InboundState) {
        self.connectionType = connectionType
        self.inboundState = inboundState
    }

    // MARK: Inbound

    /// What to do with the next inbound frame.
    package enum InboundFrameAction: ~Copyable, Sendable {
        /// A HEADERS frame carrying the head (possibly an interim response): decode it, then call
        /// ``HTTP3RequestStreamValidator/decodedHead(isInformational:fields:requestMethod:)`` before validating the
        /// next frame.
        case decodeHead
        /// A HEADERS frame carrying trailers. The inbound message is complete.
        case decodeTrailers
        /// A DATA frame.
        case body
        /// A frame of an unknown type, which is ignored (RFC 9114 § 9).
        case ignore
        /// Processing the frame would result in a connection error.
        case connectionError(HTTP3Error)
        /// The frame makes the message malformed (RFC 9114 § 4.1.2): reset the stream with the error's code.
        case streamError(HTTP3Error)
    }

    /// Validates the type and length of the next inbound frame, before its payload is parsed.
    ///
    /// - Parameters:
    ///   - type: The frame's type.
    ///   - length: The length of the frame's payload. Only a DATA frame's length counts towards the content-length.
    /// - Returns: What to do with the frame.
    /// - Precondition: Traps if called after a previous ``receivedFrame(_:length:)`` returned
    ///   ``InboundFrameAction/decodeHead``, without a call to ``decodedHead(isInformational:fields:requestMethod:)``
    ///   in between.
    package mutating func receivedFrame(_ type: HTTP3FrameType, length: Int) -> InboundFrameAction {
        // The peer did nothing wrong: validating a frame before recording the head announced by `decodeHead` is a bug
        // in the caller.
        precondition(!self.isDecodingHead, "A frame was validated before the head announced by decodeHead was recorded")
        let isServer = self.isServer
        switch type {
        case .headers:
            switch consume self.inboundState {
            case .awaitingHead:
                self = .init(connectionType: self.connectionType, inboundState: .decodingHead)
                return .decodeHead

            case .awaitingBodyOrTrailers(let verifier):
                switch verifier.endOfMessage() {
                case .valid:
                    self = .init(connectionType: self.connectionType, inboundState: .ended)
                    return .decodeTrailers
                case .malformed(let error):
                    self = .init(connectionType: self.connectionType, inboundState: .awaitingBodyOrTrailers(verifier))
                    return .streamError(Self.malformedMessageError(error, location: .here()))
                }

            case .ended:
                // RFC 9114 § 4.1: receipt of an invalid sequence of frames MUST be treated as a connection error of type
                // H3_FRAME_UNEXPECTED.
                self = .init(connectionType: self.connectionType, inboundState: .ended)
                return .connectionError(
                    Self.unexpectedFrameError(type: type, inbound: .ended, isServer: isServer, location: .here())
                )

            case .decodingHead:
                fatalError("Ruled out by the precondition above")
            }

        case .data:
            switch consume self.inboundState {
            case .awaitingHead:
                // RFC 9114 § 4.1: receipt of an invalid sequence of frames MUST be treated as a connection error of type
                // H3_FRAME_UNEXPECTED.
                self = .init(connectionType: self.connectionType, inboundState: .awaitingHead)
                return .connectionError(
                    Self.unexpectedFrameError(type: type, inbound: .awaitingHead, isServer: isServer, location: .here())
                )

            case .awaitingBodyOrTrailers(let verifier):
                switch verifier.receivedData(length: length) {
                case .valid(let remaining):
                    self = .init(connectionType: self.connectionType, inboundState: .awaitingBodyOrTrailers(remaining))
                    return .body
                case .malformed(let error):
                    self = .init(connectionType: self.connectionType, inboundState: .awaitingBodyOrTrailers(verifier))
                    return .streamError(Self.malformedMessageError(error, location: .here()))
                }

            case .ended:
                // RFC 9114 § 4.1: receipt of an invalid sequence of frames MUST be treated as a connection error of type
                // H3_FRAME_UNEXPECTED.
                self = .init(connectionType: self.connectionType, inboundState: .ended)
                return .connectionError(
                    Self.unexpectedFrameError(type: type, inbound: .ended, isServer: isServer, location: .here())
                )

            case .decodingHead:
                fatalError("Ruled out by the precondition above")
            }

        case .unknown:
            // RFC 9114 § 9: frames of unknown types MUST be ignored.
            return .ignore

        case .settings, .goaway, .maxPushID, .cancelPush:
            // RFC 9114 § 7.2: these frames are only allowed on the control stream.
            return .connectionError(
                Self.unexpectedFrameError(type: type, inbound: self.inboundState, isServer: isServer, location: .here())
            )

        case .pushPromise:
            if isServer {
                // RFC 9114 § 7.2.5: a client MUST NOT send a PUSH_PROMISE frame. A server MUST treat the receipt of a
                // PUSH_PROMISE frame as a connection error of type H3_FRAME_UNEXPECTED.
                return .connectionError(
                    Self.unexpectedFrameError(
                        type: type,
                        inbound: self.inboundState,
                        isServer: isServer,
                        location: .here()
                    )
                )
            } else {
                // RFC 9114 § 7.2.5: a client MUST treat receipt of a PUSH_PROMISE frame that contains a larger push ID
                // than the client has advertised as a connection error of H3_ID_ERROR. We never send MAX_PUSH_ID, so
                // every push ID is larger than the one we advertised.
                return .connectionError(Self.unexpectedPushPromiseError(location: .here()))
            }
        }
    }

    /// Records the decoded head announced by ``InboundFrameAction/decodeHead``.
    ///
    /// - Parameters:
    ///   - isInformational: Whether the head is an interim (1xx) response, which keeps waiting for the final head.
    ///     Only a client receives responses, so a server must always pass `false`.
    ///   - fields: The head's field section, including the pseudo-header fields. Its content-length bounds the body.
    ///   - requestMethod: The method of the stream's request: for a server, the one in this head; for a client, the
    ///     one it sent. A response to HEAD has no content, and CONNECT requests and their successful responses are
    ///     not bounded by a content-length.
    /// - Throws: A stream error of type H3_MESSAGE_ERROR if the content-length is malformed (RFC 9114 § 4.1.2). The
    ///   head isn't recorded then.
    /// - Precondition: Traps if the last call to ``receivedFrame(_:length:)`` didn't return
    ///   ``InboundFrameAction/decodeHead``, or if a server passes `isInformational`.
    package mutating func decodedHead(
        isInformational: Bool,
        fields: [HTTPField],
        requestMethod: HTTPRequest.Method
    ) throws(HTTP3Error) {
        precondition(!(isInformational && self.isServer), "A request can't be informational")
        precondition(self.isDecodingHead, "A head was received which wasn't announced by decodeHead")
        if isInformational {
            // RFC 9114 § 4.1: a response MAY consist of multiple messages when and only when one or more interim
            // responses (1xx) precede a final response to the same request. Interim responses have no content.
            self = .init(connectionType: self.connectionType, inboundState: .awaitingHead)
            return
        }

        let verdict =
            if self.isServer {
                ContentLengthVerifier.verifyingRequest(fields, requestMethod: requestMethod)
            } else {
                ContentLengthVerifier.verifyingResponse(fields, requestMethod: requestMethod)
            }
        switch verdict {
        case .valid(let verifier):
            self = .init(connectionType: self.connectionType, inboundState: .awaitingBodyOrTrailers(verifier))
        case .malformed(let error):
            throw Self.malformedMessageError(error, location: .here())
        }
    }

    /// What to do when the peer finished its side of the stream.
    package enum InboundEndAction: Sendable {
        /// The inbound message was complete.
        case complete
        /// A server's request ended before its head: reset the stream with H3_REQUEST_INCOMPLETE (RFC 9114 § 4.1).
        case incompleteRequest(HTTP3Error)
        /// A client's response ended before its final head: tell the user, it must not be used (RFC 9114 § 4.1.1).
        case incompleteResponse(HTTP3Error)
        /// The body was shorter than the content-length (RFC 9114 § 4.1.2): reset the stream with the error's code.
        case malformedMessage(HTTP3Error)
    }

    /// Records that the peer finished its side of the stream (FIN).
    ///
    /// The FIN ends the inbound message whether or not it was complete: no frames can follow it.
    package mutating func receivedEnd() -> InboundEndAction {
        switch consume self.inboundState {
        case .awaitingHead:
            self = .init(connectionType: self.connectionType, inboundState: .ended)
            return Self.incompleteMessageAction(isServer: self.isServer, location: .here())

        case .decodingHead:
            // A head which was announced but not recorded hasn't been received. Callers record the head before they
            // handle the FIN. If one doesn't, an incomplete message is safer than trapping on the peer's FIN.
            self = .init(connectionType: self.connectionType, inboundState: .ended)
            return Self.incompleteMessageAction(isServer: self.isServer, location: .here())

        case .awaitingBodyOrTrailers(let verifier):
            self = .init(connectionType: self.connectionType, inboundState: .ended)
            switch verifier.endOfMessage() {
            case .valid:
                return .complete
            case .malformed(let error):
                return .malformedMessage(Self.malformedMessageError(error, location: .here()))
            }

        case .ended:
            self = .init(connectionType: self.connectionType, inboundState: .ended)
            return .complete
        }
    }

    private static func incompleteMessageAction(
        isServer: Bool,
        location: HTTP3Error.SourceLocation
    ) -> InboundEndAction {
        if isServer {
            // RFC 9114 § 4.1: if a client-initiated stream terminates without enough of the HTTP message to
            // provide a complete response, the server SHOULD abort its response stream with the error code
            // H3_REQUEST_INCOMPLETE.
            return .incompleteRequest(
                HTTP3Error(
                    code: .peerTerminatedInboundStream,
                    message: "Inbound request stream closed before a complete request was received",
                    cause: nil,
                    errorCode: .requestIncomplete,
                    location: location
                )
            )
        } else {
            // RFC 9114 § 4.1.1: if a stream is cancelled after receiving a partial response, the response SHOULD
            // NOT be used. This is not a stream or connection error: it's up to the user what to do.
            return .incompleteResponse(
                HTTP3Error(
                    code: .peerTerminatedInboundStream,
                    message: "Inbound response stream closed before a complete response was received",
                    cause: nil,
                    errorCode: nil,
                    location: location
                )
            )
        }
    }

    // MARK: Errors

    @inline(never)
    private static func unexpectedFrameError(
        type: HTTP3FrameType,
        inbound: borrowing InboundState,
        isServer: Bool,
        location: HTTP3Error.SourceLocation
    ) -> HTTP3Error {
        let expected =
            switch inbound {
            case .awaitingHead: "headers"
            case .decodingHead: "headers"
            case .awaitingBodyOrTrailers: "headers or data"
            case .ended:
                isServer ? "no further frames after request trailers" : "no further frames after response trailers"
            }
        return HTTP3Error(
            code: .unexpectedFrame,
            message: "Expected \(expected), got \(type)",
            cause: nil,
            errorCode: .frameUnexpected,
            location: location
        )
    }

    @inline(never)
    private static func unexpectedPushPromiseError(location: HTTP3Error.SourceLocation) -> HTTP3Error {
        HTTP3Error(
            code: .unexpectedFrame,
            message: "Unexpected push promise",
            cause: nil,
            errorCode: .idError,
            location: location
        )
    }

    @inline(never)
    private static func malformedMessageError(
        _ error: ContentLengthVerifier.Error,
        location: HTTP3Error.SourceLocation
    ) -> HTTP3Error {
        // RFC 9114 § 4.1.2: a request or response that is malformed MUST be treated as a stream error of type
        // H3_MESSAGE_ERROR.
        HTTP3Error(
            code: .malformedMessage,
            message: error.description,
            cause: error,
            errorCode: .messageError,
            location: location
        )
    }
}
