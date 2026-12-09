#!/usr/bin/env bash
# VERNAM: push contract checks (SPEC-v0 6). Cheap, no build. Run before a commit that touches
# push, registration or notifications.
#
# 1. The fork never sends an APNs token to Signal: no call of libsignal's gRPC
#    setPushToken(apns:) / clearPushToken() and no REST /v1/accounts/apn path, except the one
#    upstream call in SyncPushTokensJob.updatePushTokens, which sits behind
#    VernamPushConfig.neverUploadPushTokenToSignal.
# 2. Every hook that keeps it so is still in place.
# 3. The hosted-push consent text comes from the Rust core (hostedConsentText(), which embeds
#    deploy/hosted/CONSENT.md), no stale copy is bundled, and the SHA-256 the app pins
#    (VernamPushConfig.hostedConsentSha256) is the hash of CONSENT.md and of the core's own pin
#    (crates/vernam-push/tests/consent.rs). The vernam parts are skipped with a note when the
#    vernam repo is not next to the fork; VERNAM_DIR overrides.
set -euo pipefail

FORK="$(cd "$(dirname "$0")/../.." && pwd)"
VERNAM_DIR="${VERNAM_DIR:-$HOME/git/vernam}"
cd "$FORK"
fail=0

sources=(Signal SignalServiceKit SignalNSE SignalShareExtension SignalUI)

calls=$(grep -rnE '\.(setPushToken\(apns|clearPushToken\()|accounts/apn' "${sources[@]}" --include='*.swift' --include='*.m' --include='*.h' || true)
expected='Signal/Notifications/SyncPushTokensJob.swift:.*try await \$0\.setPushToken\(apns: pushToken\)'
# Comment lines (`//`, `///`, `*`) do not count.
unexpected=$(printf '%s\n' "$calls" | grep -vE "$expected" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|\*)' | grep -v '^$' || true)
if [ -n "$unexpected" ]; then
  echo "FAIL: push token upload to Signal outside the guarded call:"
  echo "$unexpected"
  fail=1
fi

need() { # file, fixed string
  if ! grep -qF -- "$2" "$1"; then
    echo "FAIL: missing hook in $1: $2"
    fail=1
  fi
}
need Signal/Notifications/SyncPushTokensJob.swift 'if VernamPushConfig.neverUploadPushTokenToSignal {'
need Signal/Registration/RegistrationCoodinatorShims.swift 'if VernamPushConfig.neverUploadPushTokenToSignal { return nil }'
need Signal/Provisioning/ProvisioningCoordinatorImpl.swift 'if VernamPushConfig.neverUploadPushTokenToSignal { return nil }'
need SignalServiceKit/Account/TSAccountManager/TSAccountManagerImpl.swift 'if VernamPushConfig.neverUploadPushTokenToSignal { return true }'
need SignalServiceKit/Vernam/Push/VernamPushConfig.swift 'public static var neverUploadPushTokenToSignal: Bool { true }'
need SignalNSE/NotificationService.swift 'VernamNotificationContent.visibleContent('
need SignalNSE/NotificationService.swift 'completeSilently(content: VernamNotificationContent.generic()'
need Signal/translations/en.lproj/Localizable.strings '"NEW_MESSAGE" = "New message";'

need Signal/Vernam/VernamHostedConsentViewController.swift 'guard let text = VernamPushConfig.pinnedHostedConsentText() else { return nil }'
need SignalServiceKit/Vernam/Push/VernamPushConfig.swift 'return VernamFfi.hostedConsentText()'
need SignalServiceKit/Vernam/Push/VernamPush.swift 'guard hostedConsentSha256() == VernamPushConfig.hostedConsentSha256 else {'
need VernamKit/Sources/VernamFfi/VernamFfi.swift 'public func hostedConsentText() -> String'
if [ -e Signal/Vernam/VernamHostedConsent.md ]; then
  echo "FAIL: Signal/Vernam/VernamHostedConsent.md is back: the app shows the core's hostedConsentText(), not a bundled copy"
  fail=1
fi

pinned=$(sed -nE 's/.*public static let hostedConsentSha256 = "([0-9a-f]{64})".*/\1/p' SignalServiceKit/Vernam/Push/VernamPushConfig.swift)
if [ -z "$pinned" ]; then
  echo "FAIL: no hostedConsentSha256 in SignalServiceKit/Vernam/Push/VernamPushConfig.swift"
  fail=1
fi
consent="$VERNAM_DIR/deploy/hosted/CONSENT.md"
if [ -f "$consent" ]; then
  actual=$(shasum -a 256 "$consent" | cut -d' ' -f1)
  if [ "$actual" != "$pinned" ]; then
    echo "FAIL: $consent has SHA-256 $actual; VernamPushConfig.hostedConsentSha256 pins $pinned (read the new text, then update the pin and run sync-ffi.sh --build)"
    fail=1
  fi
  core_pin=$(sed -nE 's/^const PINNED_SHA256: &str = "([0-9a-f]{64})";/\1/p' "$VERNAM_DIR/crates/vernam-push/tests/consent.rs" 2>/dev/null || true)
  if [ -n "$core_pin" ] && [ "$core_pin" != "$pinned" ]; then
    echo "FAIL: the core pins consent SHA-256 $core_pin; the app pins $pinned"
    fail=1
  fi
else
  echo "note: $consent not found; consent hash not checked against the core"
fi

if [ "$fail" = 0 ]; then echo "push contract: ok"; fi
exit "$fail"
