#!/usr/bin/env bash
# VERNAM: push contract checks (SPEC-v0 6). Cheap, no build. Run before a commit that touches
# push, registration or notifications.
#
# 1. The fork never sends an APNs token to Signal: no call of libsignal's gRPC
#    setPushToken(apns:) / clearPushToken() and no REST /v1/accounts/apn path, except the one
#    upstream call in SyncPushTokensJob.updatePushTokens, which sits behind
#    VernamPushConfig.neverUploadPushTokenToSignal.
# 2. Every hook that keeps it so is still in place.
# 3. No hosted MollySocket (Andrew, 2026-12-11): no hosted host, no consent screen, no
#    enableHosted. Vernam does not run one: it would hold every user's Signal linked-device
#    credentials. The push-gateway (push.vernam.chat) stays.
set -euo pipefail

FORK="$(cd "$(dirname "$0")/../.." && pwd)"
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

hosted=$(grep -rnE 'molly\.vernam\.chat|enableHosted|VernamHostedConsent|pinnedHostedConsentText|hostedConsentText\(\)' Signal SignalServiceKit SignalNSE SignalUI --include='*.swift' || true)
if [ -n "$hosted" ]; then
  echo "FAIL: hosted MollySocket code is back (Vernam runs no hosted MollySocket, 2026-12-11):"
  echo "$hosted"
  fail=1
fi
if [ -e Signal/Vernam/VernamHostedConsent.md ] || [ -e Signal/Vernam/VernamHostedConsentViewController.swift ]; then
  echo "FAIL: a hosted-push consent screen or text is back in Signal/Vernam/"
  fail=1
fi

if [ "$fail" = 0 ]; then echo "push contract: ok"; fi
exit "$fail"
