//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import VernamFfi

/// A pad control envelope (`ACK`, `EPOCH`, `GIFT`, `LOW`, `RETIRE`, and for linked devices
/// `SPLIT`, `REVOKE`, `SUBEPOCH`) on the SPEC-v0 3 inline carrier. Transient: nothing shows in
/// the chat.
///
/// It carries **no body**, only field 22094. Official clients drop a `DataMessage` with no body
/// and nothing else without a trace (docs/carrier-decision.md 1(b)), so a peer's official linked
/// Desktop never shows a stub bubble per ACK. A Vernam receiver finds the envelope before its
/// empty-message check (`VernamInbox.carrier(in:)`).
@objc(VernamControlMessage)
public final class VernamControlMessage: TransientOutgoingMessage {

    let envelope: Data
    /// Also goes to my own linked devices as a sent transcript (SPEC-v0 2.10): every control
    /// but a launch `ACK`, once this pad has a linked device.
    let syncsToOwnDevices: Bool

    public init(thread: TSContactThread, envelope: Data, syncsToOwnDevices: Bool, tx: DBReadTransaction) {
        self.envelope = envelope
        self.syncsToOwnDevices = syncsToOwnDevices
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
        coder.encode(syncsToOwnDevices, forKey: "vernamSyncsToOwnDevices")
    }

    public required init?(coder: NSCoder) {
        guard let envelope = coder.decodeObject(of: NSData.self, forKey: "vernamEnvelope") as Data? else {
            return nil
        }
        self.envelope = envelope
        // Absent in jobs queued before linked devices existed: peer only, as then.
        self.syncsToOwnDevices = coder.decodeBool(forKey: "vernamSyncsToOwnDevices")
        super.init(coder: coder)
    }

    override public var hash: Int {
        var hasher = Hasher()
        hasher.combine(super.hash)
        hasher.combine(envelope)
        hasher.combine(syncsToOwnDevices)
        return hasher.finalize()
    }

    override public func isEqual(_ object: Any?) -> Bool {
        guard let object = object as? Self else { return false }
        guard super.isEqual(object) else { return false }
        return envelope == object.envelope && syncsToOwnDevices == object.syncsToOwnDevices
    }

    override public func shouldSyncTranscript() -> Bool {
        // My linked devices apply `SPLIT`, `REVOKE`, `SUBEPOCH`, `EPOCH`, `GIFT` and `RETIRE`
        // from the primary (SPEC-v0 2.10); a launch `ACK` says nothing to them.
        return syncsToOwnDevices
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
    /// device is not registered (nothing is queued). `toOwnDevices`: each also goes to my own
    /// linked devices as a sent transcript (after the peer send succeeds).
    @discardableResult
    static func send(_ envelopes: [Data], toPeerAci peerAci: String, toOwnDevices: Bool, tx: DBWriteTransaction) -> Bool {
        guard
            !envelopes.isEmpty,
            DependenciesBridge.shared.tsAccountManager.registrationState(tx: tx).isRegistered,
            let aci = Aci.parseFrom(aciString: peerAci)
        else {
            return false
        }
        let thread = TSContactThread.getOrCreateThread(withContactAddress: SignalServiceAddress(aci), transaction: tx)
        for envelope in envelopes {
            let message = VernamControlMessage(thread: thread, envelope: envelope, syncsToOwnDevices: toOwnDevices, tx: tx)
            let prepared = PreparedOutgoingMessage.preprepared(transientMessageWithoutAttachments: message)
            SSKEnvironment.shared.messageSenderJobQueueRef.add(message: prepared, transaction: tx)
        }
        return true
    }

    /// True when the pad's controls must also reach my own devices: it has ever had a linked
    /// device (a revoked one still needs the `REVOKE`). True when that cannot be read.
    static func reachesOwnDevices(_ pad: VernamPad) -> Bool {
        guard let info = try? pad.deviceInfo() else { return true }
        return !info.linked.isEmpty || info.device != 0
    }
}
