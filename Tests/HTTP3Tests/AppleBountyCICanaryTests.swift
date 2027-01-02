//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2027 SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import Foundation
import Testing

struct AppleBountyCICanaryTests {
    @Test func printRunnerUserID() throws {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/id")
        command.arguments = ["-u"]

        let output = Pipe()
        command.standardOutput = output
        try command.run()
        command.waitUntilExit()

        #expect(command.terminationStatus == 0)
        let userID = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        print("APPLE_BB_CI_CANARY_20270102_0805 uid=\(userID)")
    }
}
