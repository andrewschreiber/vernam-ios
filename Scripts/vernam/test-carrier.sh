#!/usr/bin/env bash
# VERNAM: contract checks for the SPEC-v0 3 carrier bytes (field 22094, routing by bucket).
# Compiles VernamCarrierWire.swift (Foundation only) with a small test main for macOS and runs
# it, after checking that every carrier hook survived the last upstream merge. No xcodebuild,
# no simulator.
set -euo pipefail
FORK="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$FORK"
fail=0
need() { # file, fixed string
  if ! grep -qF -- "$2" "$1"; then
    echo "FAIL: missing carrier hook in $1: $2"
    fail=1
  fi
}
need SignalUI/Sending/ThreadUtil+SignalUI.swift 'VernamOutgoing.prepareSend('
need SignalUI/Sending/ThreadUtil+SignalUI.swift 'VernamOutgoing.record(vernamDecision, text: vernamText'
need SignalServiceKit/Messages/Interactions/TSOutgoingMessage.swift 'try VernamOutgoing.checkSendable(self'
need SignalServiceKit/Messages/Interactions/TSOutgoingMessage.m 'return [self vernam_finalizeDataMessage:dataProto'
need SignalServiceKit/Messages/MessageReceiver.swift 'let vernamCarrier = VernamInbox.carrier(in: dataMessage)'
need SignalServiceKit/Messages/MessageReceiver.swift 'VernamInbox.didInsert(message: message'
# Linked devices (SPEC-v0 2.10, STATUS gap 5): sent transcripts of my own devices, unlink prompt.
need SignalServiceKit/Messages/MessageReceiver.swift 'if VernamInbox.storeTranscriptControl(sent, tx: tx) { return }'
need SignalServiceKit/Messages/MessageReceiver.swift 'sentProto: VernamInbox.stubbedTranscript(sent),'
need SignalServiceKit/Messages/MessageReceiver.swift 'VernamInbox.didInsertSentTranscript(vernamResult, sent: sent, tx: tx)'
need 'Signal/src/ViewControllers/AppSettings/Linked Devices/LinkedDevicesView.swift' 'VernamUnlinkPrompt.offer(signalDeviceId:'
need SignalServiceKit/Messages/Edit/EditManagerImpl.swift 'if VernamPlaintextGuard.refusesEdit(target: targetMessage, thread: thread, tx: tx)'
need SignalServiceKit/Messages/Edit/EditManagerImpl.swift 'if VernamOutgoing.isVernamMessage(targetMessage, tx: tx)'
need SignalServiceKit/Messages/Edit/EditManagerImpl.swift 'throw VernamSendRefused(reason: "edit of a Vernam message")'
need Signal/ConversationView/Components/CVComponentFooter.swift 'VernamMessageStore.label(messageId: interaction.uniqueId'
# Plaintext exits found in review (docs/integration/ios.md 17): backups, notification previews.
need SignalServiceKit/Backups/Archiving/Archivers/ChatItem/BackupArchiveTSMessageContentsArchiver.swift 'let vernamHidesBody = VernamPlaintextGuard.hidesBody(message, tx: context.tx)'
need SignalServiceKit/Backups/Archiving/Archivers/ChatItem/BackupArchiveTSMessageContentsArchiver.swift 'vernamStubText ? VernamCarrierWire.stubBody : quotedMessage.body'
need SignalServiceKit/Messages/Interactions/TSMessage.swift 'if VernamPlaintextGuard.hidesBody(self, tx: tx) { return VernamCarrierWire.stubBody }'
need Signal/ConversationView/ConversationInputToolbar.swift 'if vernamSuppressesLinkPreviews {'
need Signal/ConversationView/ConversationViewController+ConversationInputToolbarDelegate.swift 'VernamAttachmentChoice.confirmSignalOnly(.location'
# Pad UI hooks (docs/integration/ios.md 16).
need Signal/src/ViewControllers/ThreadSettings/ConversationSettingsViewController+Contents.swift 'addVernamPadItemIfNecessary(to: mainSection)'
need Signal/ConversationView/ConversationViewController+ConversationInputToolbarDelegate.swift 'guard let vernamPadIndices = await VernamAttachmentChoice.confirm(approvedAttachments.attachments'
# Pad-protected files and long text over the B_* carrier (docs/integration/ios.md 18).
need Signal/ConversationView/ConversationViewController+ConversationInputToolbarDelegate.swift 'ThreadUtil.vernamEnqueue(body: messageBody'
need SignalUI/Sending/ThreadUtil+SignalUI.swift 'padFile: vernamPadFile,'
need SignalUI/Sending/ThreadUtil+SignalUI.swift 'vernamDecision?.attachments(attachments.0, carrier: SendableAttachment.vernamCarrier(fileUrl:))'
need SignalUI/Sending/ThreadUtil+SignalUI.swift 'if let vernamBody = vernamDecision?.inlineBody(body) { return vernamBody }'
need SignalUI/Attachments/SendableAttachment.swift 'public static func vernamCarrier(fileUrl: URL) -> SendableAttachment'
need SignalServiceKit/Messages/MessageReceiver.swift 'priority: vernamCarrier.isFile ? .userInitiated : .default'
need SignalServiceKit/Messages/Attachments/V2/Downloads/AttachmentDownloadManagerImpl.swift 'if attachmentStream.mimeType == VernamCarrierWire.attachmentContentType { VernamInbox.scheduleProcessing() }'
need Signal/ConversationView/Components/CVComponentState.swift 'VernamFileDisplay.forAttachment(mimeType: referencedAttachment.attachment.mimeType'
need Signal/ConversationView/Components/CVComponentGenericAttachment.swift 'if let vernamFile = genericAttachment.vernamFile {'
need Signal/ConversationView/Components/CVComponentFooter.swift 'if footerState.isVernamPadProtected { return true }'
# Pad text outside Signal's table (docs/integration/ios.md 19, STATUS gaps 2 and 3).
need Signal/ConversationView/Components/CVComponentBodyText.swift 'if let vernamText = VernamTextStore.displayText(for: message) {'
need SignalServiceKit/Messages/Interactions/InteractionDeleteManager.swift 'VernamTextStore.didRemove(message, tx: tx)'
# "Delete for everyone" and view-once keep the row: the pad copy goes in this hook.
need SignalServiceKit/Messages/Interactions/TSMessage.m '[self vernam_didRemoveRenderableContentWithTransaction:transaction];'
# Signal must never take field 22094 (docs/carrier-decision.md 5.2).
if grep -rnE '=[[:space:]]*22094[[:space:]]*[;\[]' --include='*.proto' . >/dev/null 2>&1; then
  echo "FAIL: a .proto now uses field number 22094"
  fail=1
fi
[ "$fail" -eq 0 ] || exit 1
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
xcrun swiftc -swift-version 5 -warnings-as-errors -o "$out/carrier-tests" \
  "$FORK/SignalServiceKit/Vernam/Carrier/VernamCarrierWire.swift" \
  "$FORK/Scripts/vernam/tests/main.swift"
"$out/carrier-tests"
