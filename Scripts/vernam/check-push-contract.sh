#!/usr/bin/env bash
# VERNAM: push contract checks (SPEC-v0 6). Cheap, no build. Run before a commit that touches
# push, registration or notifications.
#
# 1. The fork never sends an APNs token to Signal: no call of libsignal's gRPC
#    setPushToken(apns:) / clearPushToken() and no REST /v1/accounts/apn path, except the one
#    upstream call in SyncPushTokensJob.updatePushTokens, which sits behind
#    VernamPushConfig.neverUploadPushTokenToSignal.
# 2. Every hook that keeps it so is still in place.
# 3. The bundled hosted-push consent text is byte-identical to deploy/hosted/CONSENT.md
#    (skipped with a note when the vernam repo is not next to the fork; VERNAM_DIR overrides).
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

consent="$VERNAM_DIR/deploy/hosted/CONSENT.md"
if [ -f "$consent" ]; then
  if ! cmp -s "$consent" Signal/Vernam/VernamHostedConsent.md; then
    echo "FAIL: Signal/Vernam/VernamHostedConsent.md differs from $consent (copy it over: the app must show it verbatim)"
    fail=1
  fi
else
  echo "note: $consent not found; consent copy not checked"
fi

if [ "$fail" = 0 ]; then echo "push contract: ok"; fi
exit "$fail"
