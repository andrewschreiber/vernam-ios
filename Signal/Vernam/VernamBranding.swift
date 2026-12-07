//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Rebrand switches for UI that still carries Signal's artwork.
enum VernamBranding {
    /// The 10 alternate icons in `Signal/AppIcons/AppIcon-*.icon` are Signal's logo. Picking one
    /// would show Signal's logo labelled "Vernam" on the home screen, so Settings > Appearance
    /// hides the app icon row until Vernam has its own set. TODO(vernam): new artwork, then true.
    static let offersAlternateAppIcons = false
}
