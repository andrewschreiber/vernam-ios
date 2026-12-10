#!/usr/bin/env bash
# VERNAM: checks for the optical transfer sizing (VernamOpticalPlan, SPEC-v0 5.13) and the
# transfer-screen rules that SPEC-v0 5.12 and 5.14 set. Foundation only: no xcodebuild, no
# simulator.
set -euo pipefail
FORK="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$FORK"
fail=0
vc=Signal/Vernam/Pad/VernamTransferViewController.swift
session=SignalServiceKit/Vernam/Setup/VernamTransferSession.swift
# SPEC-v0 5.12: no "Wired" claim until a test on real devices.
if grep -q 'VERNAM_TRANSFER_LINK_WIRED\|VERNAM_TRANSFER_CABLE_CONNECTED' "$vc"; then
  echo "FAIL: the transfer screen shows a wired label (SPEC-v0 5.12 waits for a device test)"
  fail=1
fi
# SPEC-v0 5.14: every peer transfer passes the existing pad; ExistingPad has its own message.
if ! grep -qF 'PadSetup(dir: dir.path, myIdentity: parties.myIdentity, peerIdentity: parties.peerIdentity, existingPad: existing)' "$session"; then
  echo "FAIL: PadSetup no longer carries the existing pad"
  fail=1
fi
if ! grep -qF 'case .ExistingPad(let reason):' "$session"; then
  echo "FAIL: TransferError.ExistingPad has no message"
  fail=1
fi
[ "$fail" -eq 0 ] || exit 1
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
xcrun swiftc -swift-version 5 -warnings-as-errors -o "$out/transfer-tests" \
  "$FORK/SignalServiceKit/Vernam/Setup/VernamOpticalPlan.swift" \
  "$FORK/Scripts/vernam/tests/transfer/main.swift"
"$out/transfer-tests"
