//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

/// A pad control envelope (`ACK`, `EPOCH`, `GIFT`, `LOW`, `RETIRE`) on the SPEC-v0 3 inline
/// carrier. Transient: nothing shows in the chat.
///
/// It carries **no body**, only field 22094. Official clients drop a `DataMessage` with no body
/// and nothing else without a trace (docs/carrier-decision.md 1(b)), so a peer's official linked
/// Desktop never shows a stub bubble per ACK. A Vernam receiver finds the envelope before its
/// empty-message check (`VernamInbox.carrier(in:)`).
@objc(VernamControlMessage)
public final class VernamControlMessage: TransientOutgoingMessage {

    let envelope: Data

    public init(thread: TSContactThread, envelope: Data, tx: DBReadTransaction) {
        self.envelope = envelope
        super.init(
            outgoingMessageWith: TSOutgoingMessageBuilder.outgoingMessageBuilder(thread: thread),
            additionalRecipients: [],
            explicitRecipients: [],
            skippedRecipients: [],
            transaction: tx,
        )
    }

    override public class var supportsSecureCoding: Bool { true }

    override public func encode(with coder: NSCoder) {
        super.encode(with: coder)
        coder.encode(envelope, forKey: "vernamEnvelope")
    }

    public required init?(coder: NSCoder) {
        guard let envelope = coder.decodeObject(of: NSData.self, forKey: "vernamEnvelope") as Data? else {
            return nil
        }
        self.envelope = envelope
        super.init(coder: coder)
    }

    override public var hash: Int {
        var hasher = Hasher()
        hasher.combine(super.hash)
        hasher.combine(envelope)
        return hasher.finalize()
    }

    override public func isEqual(_ object: Any?) -> Bool {
        guard let object = object as? Self else { return false }
        guard super.isEqual(object) else { return false }
        return envelope == object.envelope
    }

    override public func shouldSyncTranscript() -> Bool {
        // My own linked devices cannot use my control envelopes (v0: one sending device).
        return false
    }

    override public var isUrgent: Bool { false }

    override public func buildDataMessage(_ thread: TSThread, transaction: DBReadTransaction) -> SSKProtoDataMessage? {
        guard let builder = self.dataMessageBuilder(with: thread, transaction: transaction) else {
            owsFailDebug("could not build protobuf")
            return nil
        }
        builder.setTimestamp(self.timestamp)
        do {
            let plain = try builder.buildSerializedData()
            return try SSKProtoDataMessage(serializedData: VernamCarrierWire.appendField(envelope, to: plain))
        } catch {
            owsFailDebug("could not build protobuf: \(error)")
            return nil
        }
    }

    /// Queues one transient message per envelope to `peerAci`, in order. False when this
    /// device is not registered (nothing is queued).
    @discardableResult
    static func send(_ envelopes: [Data], toPeerAci peerAci: String, tx: DBWriteTransaction) -> Bool {
        guard
            !envelopes.isEmpty,
            DependenciesBridge.shared.tsAccountManager.registrationState(tx: tx).isRegistered,
            let aci = Aci.parseFrom(aciString: peerAci)
        else {
            return false
        }
        let thread = TSContactThread.getOrCreateThread(withContactAddress: SignalServiceAddress(aci), transaction: tx)
        for envelope in envelopes {
            let message = VernamControlMessage(thread: thread, envelope: envelope, tx: tx)
            let prepared = PreparedOutgoingMessage.preprepared(transientMessageWithoutAttachments: message)
            SSKEnvironment.shared.messageSenderJobQueueRef.add(message: prepared, transaction: tx)
        }
        return true
    }
}
