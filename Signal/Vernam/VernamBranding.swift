//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Rebrand switches for UI that carried Signal's artwork.
enum VernamBranding {
    /// Signal's 10 alternate icons (`AppIcon-*.icon`), their previews and
    /// `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES` are removed, so the app cannot show them;
    /// `Scripts/vernam/check-rebrand.sh` fails if an upstream merge brings them back. With only
    /// the default icon left, Settings > Appearance hides the app icon row.
    /// TODO(vernam): Vernam's own alternate icons, then true.
    static let offersAlternateAppIcons = false
}
