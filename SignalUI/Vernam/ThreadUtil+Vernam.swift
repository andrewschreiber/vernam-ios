//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import SignalServiceKit

extension ThreadUtil {

    /// Sends files in a chat with a pad after the per-file choice (SPEC-v0 2.9). Hook:
    /// `ConversationViewController.tryToSendAttachments` (`// VERNAM:`), only when at least one
    /// file is chosen as "Pad".
    ///
    /// The carrier is one attachment per message (docs/carrier-decision.md 3), so each "Pad" file
    /// is its own message, sealed once into a `B_*` envelope. The "Signal only" files go together
    /// in one more message, labelled "Signal only". The caption goes last, as a pad text of its
    /// own, so it is never sent through Signal only next to a pad file. A quoted reply goes with
    /// the first message (its quote text is the stub in a pad chat).
    public class func vernamEnqueue(
        body: MessageBody?,
        attachments: [SendableAttachment],
        padIndices: Set<Int>,
        thread: TSThread,
        quotedReplyDraft: DraftQuotedReplyModel?,
        persistenceCompletionHandler: PersistenceCompletion?,
    ) {
        var quote = quotedReplyDraft
        var signalOnly = [SendableAttachment]()
        for (index, attachment) in attachments.enumerated() {
            guard padIndices.contains(index) else {
                signalOnly.append(attachment)
                continue
            }
            let request = VernamPadFileRequest(
                dataSource: attachment.dataSource,
                contentType: attachment.mimeType,
                fileName: attachment.sourceFilename?.rawValue ?? attachment.defaultFilename,
            )
            enqueueMessage(
                body: nil,
                thread: thread,
                quotedReplyDraft: quote,
                vernamPadFile: request,
                persistenceCompletionHandler: persistenceCompletionHandler,
            )
            quote = nil
        }
        if !signalOnly.isEmpty {
            enqueueMessage(
                body: nil,
                attachments: (signalOnly, isViewOnce: false),
                thread: thread,
                quotedReplyDraft: quote,
                persistenceCompletionHandler: persistenceCompletionHandler,
            )
            quote = nil
        }
        if let body, !body.text.isEmpty {
            enqueueMessage(
                body: body,
                thread: thread,
                quotedReplyDraft: quote,
                persistenceCompletionHandler: persistenceCompletionHandler,
            )
        }
    }
}
