//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

// VERNAM: test harness only. The few SignalServiceKit helpers that VernamEntropy.swift and
// VernamRawCamera.swift call, so the real files compile without Signal.

import Foundation
import VernamFfi

public func OWSLocalizedString(_ key: String, comment: String) -> String { key }

public extension String {
    static func nonPluralLocalizedStringWithFormat(_ format: String, _ arguments: String...) -> String {
        "\(format) \(arguments.joined(separator: " "))"
    }
}

public enum OWSFileSystem {
    @discardableResult
    public static func protectFileOrFolder(atPath path: String, fileProtectionType: FileProtectionType = .completeUntilFirstUserAuthentication) -> Bool {
        (try? FileManager.default.setAttributes([.protectionKey: fileProtectionType], ofItemAtPath: path)) != nil
    }
}

public enum VernamStorage {
    public static var rootDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vernam", isDirectory: true)
    }

    public static func prepare() throws {
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }
}

public enum VernamPadService {
    static func gradeNumber(_ grade: EntropyGrade) -> Int {
        switch grade {
        case .physicalTrng: return 0
        case .trngXorCsprng: return 1
        case .csprngOnly: return 2
        }
    }
}

/// The harness never hands bytes on: `put` drops the source.
public final class VernamEntropyHub {
    public static let shared = VernamEntropyHub()
    func put(_ new: PadSource) {}
}
