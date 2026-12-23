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

import NIOCore
import Testing

@testable @_spi(PackageInternal) import HTTP3

struct HTTP3CapsuleTests {
    @available(anyAppleOS 27, *)
    private func encodedHead(type: HTTP3CapsuleType, payloadLength: Int) -> ByteBuffer {
        var buffer = ByteBuffer()
        let length = HTTP3CapsuleEncoder.Length.capsuleHead(type: type, payloadLength: payloadLength)
        buffer.writeWithOutputRawSpan(minimumWritableBytes: length) {
            HTTP3CapsuleEncoder.encodeCapsuleHead(type: type, payloadLength: payloadLength, into: &$0)
        }
        #expect(buffer.readableBytes == length)
        return buffer
    }

    @available(anyAppleOS 27, *)
    private func encodedCapsule(type: HTTP3CapsuleType, payload: [UInt8]) -> ByteBuffer {
        var buffer = self.encodedHead(type: type, payloadLength: payload.count)
        buffer.writeBytes(payload)
        return buffer
    }

    @available(anyAppleOS 27, *)
    @Test(arguments: [0x00, 0x01, 0x11, 0x17, (1 << 62) - 1] as [UInt64])
    func typeRoundTrips(rawValue: UInt64) {
        let type = HTTP3CapsuleType(rawValue: rawValue)
        #expect(type == (rawValue == 0 ? .datagram : .unknown(type: rawValue)))
        #expect(type.rawValue == rawValue)
    }

    @available(anyAppleOS 27, *)
    @Test(arguments: [0, 63, 64, 16_383, 16_384, 1_073_741_823, 1_073_741_824, (1 << 62) - 1])
    func headRoundTrips(payloadLength: Int) throws {
        for type in [HTTP3CapsuleType.datagram, .unknown(type: 0x17), .unknown(type: (1 << 62) - 1)] {
            let buffer = self.encodedHead(type: type, payloadLength: payloadLength)
            let decoded = try HTTP3CapsuleDecoder.decodeHead(from: buffer.readableBytesSpan)
            let expected = HTTP3CapsuleHead(
                type: type,
                headerByteCount: buffer.readableBytes,
                payloadByteCount: payloadLength
            )
            #expect(decoded == .head(expected))
        }
    }

    @available(anyAppleOS 27, *)
    @Test func everyTruncatedHeadNeedsMoreBytes() throws {
        let bytes = [UInt8](buffer: self.encodedHead(type: .unknown(type: (1 << 62) - 1), payloadLength: (1 << 62) - 1))
        #expect(bytes.count == 16)
        for count in 0..<bytes.count {
            let truncated = ByteBuffer(bytes: bytes.prefix(count))
            #expect(try HTTP3CapsuleDecoder.decodeHead(from: truncated.readableBytesSpan) == .needMoreBytes)
        }
    }

    /// Takes every complete capsule out of `buffer`, as a caller that keeps its own bytes does.
    /// Nil if the decoder reports an error.
    @available(anyAppleOS 27, *)
    private func drain(
        _ decoder: inout HTTP3CapsuleDecoder,
        _ buffer: inout ByteBuffer
    ) -> [(type: HTTP3CapsuleType, payload: ByteBuffer)]? {
        var capsules: [(type: HTTP3CapsuleType, payload: ByteBuffer)] = []
        while true {
            switch decoder.decodeNext(from: buffer.readableBytesSpan) {
            case .capsule(let head):
                buffer.moveReaderIndex(forwardBy: head.headerByteCount)
                guard let payload = buffer.readSlice(length: head.payloadByteCount) else {
                    Issue.record("The decoder reported a capsule that isn't all buffered")
                    return nil
                }
                capsules.append((head.type, payload))
            case .needMoreBytes:
                return capsules
            case .error:
                return nil
            }
        }
    }

    @available(anyAppleOS 27, *)
    @Test func capsuleSplitAcrossBuffers() throws {
        let payload: [UInt8] = [1, 2, 3, 4, 5]
        let bytes = [UInt8](buffer: self.encodedCapsule(type: .datagram, payload: payload))
        var decoder = HTTP3CapsuleDecoder()
        var buffer = ByteBuffer()
        for byte in bytes.dropLast() {
            buffer.writeBytes([byte])
            let capsules = try #require(self.drain(&decoder, &buffer))
            #expect(capsules.isEmpty)
        }
        buffer.writeBytes(bytes.suffix(1))
        let capsules = try #require(self.drain(&decoder, &buffer))
        #expect(capsules.count == 1)
        #expect(capsules.first?.type == .datagram)
        #expect(capsules.first?.payload == ByteBuffer(bytes: payload))
        #expect(decoder.inputClosed(bufferedByteCount: buffer.readableBytes) == nil)
    }

    @available(anyAppleOS 27, *)
    @Test func severalCapsulesInOneBuffer() throws {
        var buffer = self.encodedCapsule(type: .datagram, payload: [1, 2])
        buffer.writeImmutableBuffer(self.encodedCapsule(type: .unknown(type: 0x17), payload: [3]))
        buffer.writeImmutableBuffer(self.encodedCapsule(type: .datagram, payload: []))
        var decoder = HTTP3CapsuleDecoder()
        let capsules = try #require(self.drain(&decoder, &buffer))
        #expect(capsules.map(\.type) == [.datagram, .unknown(type: 0x17), .datagram])
        #expect(capsules.map(\.payload) == [ByteBuffer(bytes: [1, 2]), ByteBuffer(bytes: [3]), ByteBuffer()])
        #expect(buffer.readableBytes == 0)
        #expect(decoder.inputClosed(bufferedByteCount: buffer.readableBytes) == nil)
    }

    @available(anyAppleOS 27, *)
    @Test func prefixOfNonContiguousStorage() {
        // A caller whose bytes are not contiguous shows only the start of them.
        let payload = [UInt8](repeating: 7, count: 100)
        let bytes = [UInt8](buffer: self.encodedCapsule(type: .datagram, payload: payload))
        let prefix = ByteBuffer(bytes: bytes.prefix(HTTP3CapsuleDecoder.maximumHeadByteCount))
        var decoder = HTTP3CapsuleDecoder()
        let span = prefix.readableBytesSpan
        guard case .needMoreBytes = decoder.decodeNext(from: span, bufferedByteCount: bytes.count - 1) else {
            Issue.record("Reported a capsule whose last byte isn't buffered")
            return
        }
        guard case .capsule(let head) = decoder.decodeNext(from: span, bufferedByteCount: bytes.count) else {
            Issue.record("Expected the capsule")
            return
        }
        #expect(head == HTTP3CapsuleHead(type: .datagram, headerByteCount: 3, payloadByteCount: 100))
    }

    @available(anyAppleOS 27, *)
    @Test func payloadLimit() throws {
        var decoder = HTTP3CapsuleDecoder(maximumPayloadLength: 4)
        var buffer = self.encodedCapsule(type: .datagram, payload: [1, 2, 3, 4])
        let capsules = try #require(self.drain(&decoder, &buffer))
        #expect(capsules.map(\.payload) == [ByteBuffer(bytes: [1, 2, 3, 4])])

        // Over the limit fails on the head alone, and the error sticks.
        buffer.writeImmutableBuffer(self.encodedHead(type: .datagram, payloadLength: 5))
        guard case .error(let error) = decoder.decodeNext(from: buffer.readableBytesSpan) else {
            Issue.record("Expected an error")
            return
        }
        #expect(error.h3ErrorCode == .messageError)
        buffer.writeBytes([1, 2, 3, 4, 5])
        guard case .error = decoder.decodeNext(from: buffer.readableBytesSpan) else {
            Issue.record("The error must stick")
            return
        }
        #expect(decoder.inputClosed(bufferedByteCount: 0) != nil)
    }

    @available(anyAppleOS 27, *)
    @Test func inputClosedInsideACapsuleIsMalformed() throws {
        let bytes = [UInt8](buffer: self.encodedCapsule(type: .datagram, payload: [1, 2, 3]))
        var decoder = HTTP3CapsuleDecoder()
        var buffer = ByteBuffer(bytes: bytes.dropLast())
        let capsules = try #require(self.drain(&decoder, &buffer))
        #expect(capsules.isEmpty)
        #expect(decoder.inputClosed(bufferedByteCount: buffer.readableBytes)?.h3ErrorCode == .messageError)
    }
}
