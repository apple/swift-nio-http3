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

import NIOQUICHelpers

/// A representation of a single capsule type.
///
/// See [RFC 9297 § 3.2](https://www.rfc-editor.org/rfc/rfc9297.html#section-3.2)
@available(anyAppleOS 27, *)
enum HTTP3CapsuleType: Hashable, Sendable {
    /// A `DATAGRAM` capsule, whose payload is one HTTP datagram.
    ///
    /// See [RFC 9297 § 3.5](https://www.rfc-editor.org/rfc/rfc9297.html#section-3.5)
    case datagram

    /// A capsule type we don't recognise. RFC 9297 § 3.2: these are skipped, not treated as errors.
    case unknown(type: UInt64)

    /// - Precondition: The value must be a QUIC-encodable integer, that means it must be between 0 and 2^62-1.
    init(rawValue: UInt64) {
        precondition(rawValue <= QUICEncodableInteger.maxValue, "Invalid capsule type \(rawValue)")
        switch rawValue {
        case 0x00: self = .datagram
        default: self = .unknown(type: rawValue)
        }
    }

    var rawValue: UInt64 {
        switch self {
        case .datagram: return 0x00
        case .unknown(let type): return type
        }
    }
}

/// A capsule's type and length, without its payload.
@available(anyAppleOS 27, *)
struct HTTP3CapsuleHead: Hashable, Sendable {
    var type: HTTP3CapsuleType
    /// The number of bytes the type and length take.
    var headerByteCount: Int
    var payloadByteCount: Int

    var totalByteCount: Int { self.headerByteCount + self.payloadByteCount }
}

/// Writes capsules into an `OutputRawSpan`.
@available(anyAppleOS 27, *)
enum HTTP3CapsuleEncoder {
    /// Appends a capsule's type and length. The payload must follow.
    ///
    /// - Precondition: `payloadLength` is not negative, and `output` has room for
    ///   ``Length/capsuleHead(type:payloadLength:)`` more bytes.
    static func encodeCapsuleHead(type: HTTP3CapsuleType, payloadLength: Int, into output: inout OutputRawSpan) {
        precondition(payloadLength >= 0, "Negative capsule payload length")
        output.appendQUICVarint(type.rawValue)
        output.appendQUICVarint(UInt64(payloadLength))
    }

    enum Length {
        /// The number of bytes ``HTTP3CapsuleEncoder/encodeCapsuleHead(type:payloadLength:into:)`` appends.
        static func capsuleHead(type: HTTP3CapsuleType, payloadLength: Int) -> Int {
            HTTP3FrameEncoder.Length.quicVarint(type.rawValue)
                &+ HTTP3FrameEncoder.Length.quicVarint(UInt64(payloadLength))
        }
    }
}

/// Finds capsules in a request stream's DATA payloads, which the caller buffers.
///
/// Call ``decodeNext(from:bufferedByteCount:)`` until it returns ``DecodeResult/needMoreBytes``,
/// removing each capsule it returns from the buffer.
@available(anyAppleOS 27, *)
struct HTTP3CapsuleDecoder: Sendable {
    enum DecodeResult: Sendable {
        /// A complete capsule is buffered: its head, then its payload.
        case capsule(HTTP3CapsuleHead)
        case needMoreBytes
        /// Nothing more is decoded after an error.
        case error(HTTP3Error)
    }

    enum HeadResult: Hashable, Sendable {
        case head(HTTP3CapsuleHead)
        case needMoreBytes
    }

    /// Two QUIC variable-length integers.
    static let maximumHeadByteCount = 16

    /// A capsule declaring a longer payload is an error, before the payload arrives.
    let maximumPayloadLength: Int

    private var failure: HTTP3Error?

    init(maximumPayloadLength: Int = .max) {
        precondition(maximumPayloadLength >= 0, "Negative maximum capsule payload length")
        self.maximumPayloadLength = maximumPayloadLength
    }

    /// - Parameters:
    ///   - prefix: The start of the buffered bytes: at least ``maximumHeadByteCount`` of them, or all of them.
    ///   - bufferedByteCount: The number of bytes buffered, if `prefix` doesn't hold all of them.
    /// - Returns: The next capsule, if all of it is buffered.
    mutating func decodeNext(from prefix: RawSpan, bufferedByteCount: Int? = nil) -> DecodeResult {
        if let failure = self.failure {
            return .error(failure)
        }
        let bufferedByteCount = bufferedByteCount ?? prefix.byteCount
        precondition(bufferedByteCount >= prefix.byteCount, "The prefix holds more than is buffered")
        precondition(
            prefix.byteCount >= min(bufferedByteCount, Self.maximumHeadByteCount),
            "The prefix is too short to hold a capsule head"
        )
        do throws(HTTP3Error) {
            guard case .head(let head) = try Self.decodeHead(from: prefix) else {
                return .needMoreBytes
            }
            guard head.payloadByteCount <= self.maximumPayloadLength else {
                throw HTTP3Error(
                    code: .malformedMessage,
                    message: "Capsule payload of \(head.payloadByteCount) bytes is over the limit",
                    cause: nil,
                    errorCode: .messageError,
                    location: .here()
                )
            }
            guard bufferedByteCount >= head.totalByteCount else {
                return .needMoreBytes
            }
            return .capsule(head)
        } catch {
            self.failure = error
            return .error(error)
        }
    }

    /// Call when the stream's input closes. RFC 9297 § 3.3: a truncated capsule makes the message malformed.
    func inputClosed(bufferedByteCount: Int) -> HTTP3Error? {
        if let failure = self.failure {
            return failure
        }
        guard bufferedByteCount > 0 else {
            return nil
        }
        return HTTP3Error(
            code: .malformedMessage,
            message: "The stream ended inside a capsule",
            cause: nil,
            errorCode: .messageError,
            location: .here()
        )
    }

    /// - Throws: If the length doesn't fit in an `Int`.
    static func decodeHead(from bytes: RawSpan) throws(HTTP3Error) -> HeadResult {
        guard bytes.byteCount > 0, case .value(let rawType, let typeLength) = QUICVarint.read(bytes, at: 0) else {
            return .needMoreBytes
        }
        guard bytes.byteCount > typeLength,
            case .value(let length, let lengthLength) = QUICVarint.read(bytes, at: typeLength)
        else {
            return .needMoreBytes
        }
        guard let payloadLength = Int(exactly: length) else {
            throw HTTP3Error(
                code: .integerTooLarge,
                message: "Capsule length \(length) is too large",
                cause: nil,
                errorCode: .messageError,
                location: .here()
            )
        }
        return .head(
            HTTP3CapsuleHead(
                type: HTTP3CapsuleType(rawValue: rawType),
                headerByteCount: typeLength &+ lengthLength,
                payloadByteCount: payloadLength
            )
        )
    }
}
