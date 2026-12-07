//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Vernam's own UI strings (`VERNAM_*` keys) are in `en.lproj/Localizable.strings` only. A
/// bundle has no per-key fallback: in any other locale, `NSLocalizedString` returns the key
/// itself. `OWSLocalizedString` asks here then (a `// VERNAM:` hook), so every locale shows the
/// English text until Vernam has translations. Signal's translation pull cannot remove this.
public enum VernamLocalization {
    private static let englishBundle: Bundle? = Bundle.main.app
        .url(forResource: "en", withExtension: "lproj")
        .flatMap { Bundle(url: $0) }

    /// The English text of `key`, or the key when even English has none.
    public static func english(_ key: String, tableName: String?) -> String {
        englishBundle?.localizedString(forKey: key, value: key, table: tableName) ?? key
    }
}
