//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Vernam's custom URL scheme (`Signal-Info.plist` `CFBundleURLTypes`).
///
/// Signal registers `sgnl`. If Vernam claimed it too, iOS would pick one of the two apps in no
/// defined order for `sgnl://linkdevice`, `sgnl://signal.group/...` or a proxy link, and device
/// linking could reach the wrong account. So Vernam registers `vernam` only, and `UrlOpener`
/// rewrites `vernam://x` to `sgnl://x` before Signal's parsers (which check for `sgnl`) run.
///
/// Unchanged on purpose: in-app QR scans (an official Desktop's `sgnl://linkdevice` code, device
/// transfer) parse `sgnl` directly and never go through the system, and `https://signal.group`
/// / `signal.me` links stay Signal's (associated domains are stripped from the entitlements).
/// Links that other apps build with `sgnl://` (Signal's own web pages, a Stripe iDEAL return)
/// open Signal, not Vernam.
enum VernamUrlScheme {
    static let scheme = "vernam"

    static func asSgnl(_ url: URL) -> URL {
        guard
            url.scheme?.lowercased() == scheme,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            return url
        }
        components.scheme = UrlOpener.Constants.sgnlPrefix
        return components.url ?? url
    }
}
