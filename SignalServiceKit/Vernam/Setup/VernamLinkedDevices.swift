//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import VernamFfi

/// One linked device of this phone's pad (SPEC-v0 2.10). Plain values for the UI target.
public struct VernamLinkedDeviceRow: Sendable {
    /// The pad's device number (1, 2, ...; never reused). Not Signal's device id.
    public var device: UInt32
    /// The Signal linked device the share was given to, and its name then.
    public var signalDeviceId: UInt32?
    public var name: String?
    public var sharePercent: UInt8?
    /// Its copy left this phone (`sendDevice*` / `writeDeviceCourier` ran).
    public var exported: Bool
    public var revoked: Bool
}

/// What the pad screen's "Linked devices" section shows.
public struct VernamLinkedDevicesStatus: Sendable {
    /// 0 = this phone is the primary (the copy made with the peer). Only a primary assigns.
    public var thisDevice: UInt32
    public var retired: Bool
    public var rows: [VernamLinkedDeviceRow]

    public var isPrimary: Bool { thisDevice == 0 }
}

/// A Signal linked device (Settings > Linked devices) that can get a pad share.
public struct VernamSignalDevice: Sendable, Equatable {
    public var id: UInt32
    public var name: String
}

/// The primary side of linked devices (SPEC-v0 2.10, STATUS gap 5 item 4): give a Signal linked
/// device a share of this phone's pad, send it its copy, revoke it. Every call that touches the
/// FFI blocks: call it off the main thread.
///
/// The pad's device number and Signal's device id are different numbers. Which Signal device
/// got which pad device number is kept here, in Signal's `keyvalue` table (ids, names and the
/// share; no pad bytes, keys or state), so that unlinking a Signal device can offer to revoke
/// its shares.
public enum VernamLinkedDevices {
    /// The share a new linked device gets unless the user types another (1-90 %).
    public static let defaultSharePercent: UInt8 = 25
    public static let shareRange: ClosedRange<UInt8> = 1...90

    struct Record: Codable, Equatable {
        var signalDeviceId: UInt32
        var name: String
        var sharePercent: UInt8
    }

    static let records = NewKeyValueStore(collection: "VernamPadDevices")

    static func recordKey(padDirectory: String, device: UInt32) -> String {
        "\(padDirectory)|\(device)"
    }

    // MARK: Read

    /// The chat's linked devices, nil when the chat has no pad.
    public static func status(peerAci: String) throws -> VernamLinkedDevicesStatus? {
        guard let link = try VernamPadRegistry.link(forPeerAci: peerAci) else { return nil }
        let pad = try VernamPads.open(link)
        let info = try pad.deviceInfo()
        let stored: [UInt32: Record] = SSKEnvironment.shared.databaseStorageRef.read { tx in
            var out = [UInt32: Record]()
            for linked in info.linked {
                let key = recordKey(padDirectory: link.padDirectory, device: linked.device)
                out[linked.device] = try? records.fetchJSONAsValue(Record.self, forKey: key, tx: tx)
            }
            return out
        }
        let rows = info.linked.map { linked in
            let record = stored[linked.device]
            return VernamLinkedDeviceRow(
                device: linked.device,
                signalDeviceId: record?.signalDeviceId,
                name: record?.name,
                sharePercent: record?.sharePercent,
                exported: linked.exported,
                revoked: linked.revoked,
            )
        }
        let retired = try pad.info().retired
        return VernamLinkedDevicesStatus(thisDevice: info.device, retired: retired, rows: rows)
    }

    /// Signal's linked devices (not this phone), from Signal's device list.
    public static func signalDevices() -> [VernamSignalDevice] {
        SSKEnvironment.shared.databaseStorageRef.read { tx in
            DependenciesBridge.shared.deviceStore.fetchAll(tx: tx)
                .filter { !$0.deviceId.isPrimary }
                .map { VernamSignalDevice(id: $0.deviceId.uint32Value, name: $0.displayName) }
        }
    }

    /// The live (not revoked) pad device number given to `signalDeviceId` in this chat, if any.
    public static func liveDevice(peerAci: String, signalDeviceId: UInt32) throws -> UInt32? {
        try status(peerAci: peerAci)?.rows.first { !$0.revoked && $0.signalDeviceId == signalDeviceId }?.device
    }

    // MARK: Assign, flush, revoke

    /// Gives `signal` a share of this phone's text, bulk and control pad: `addDevice` (one state
    /// write with the queued `SPLIT`s), then the `SPLIT`s go to the peer and to my own devices.
    /// Returns the new pad device number; then send the copy (`VernamTransferSession`).
    public static func assign(peerAci: String, to signal: VernamSignalDevice, sharePercent: UInt8) throws -> UInt32 {
        guard shareRange.contains(sharePercent) else {
            throw VernamPadServiceError.pad(OWSLocalizedString("VERNAM_DEVICES_ERROR_SHARE", comment: "Error when the pad share for a linked device is not between 1 and 90 percent."))
        }
        let (link, pad) = try openPrimary(peerAci: peerAci)
        let device: UInt32
        do {
            device = try pad.addDevice(sharePercent: sharePercent)
        } catch let error as PadError {
            throw padFailure(error)
        }
        let record = Record(signalDeviceId: signal.id, name: signal.name, sharePercent: sharePercent)
        SSKEnvironment.shared.databaseStorageRef.write { tx in
            records.writeValueAsJSON(record, forKey: recordKey(padDirectory: link.padDirectory, device: device), tx: tx)
        }
        try flush(link: link, pad: pad)
        return device
    }

    /// Unlinks pad device `device`: `revokeDevice` (reclaim = 0 for a copy that left this
    /// phone, reclaim = 1 from the start for one that never did), then the `REVOKE`s go to the
    /// peer and to my own devices.
    /// Envelopes already delivered to this phone are opened first ("what the primary has
    /// seen"), on the inbox queue.
    public static func revoke(peerAci: String, device: UInt32) throws {
        try VernamInbox.afterOpeningDelivered {
            let (link, pad) = try openPrimary(peerAci: peerAci)
            let envelopes: [Data]
            do {
                envelopes = try pad.revokeDevice(device: device)
            } catch let error as PadError {
                throw padFailure(error)
            }
            try send(envelopes, link: link)
        }
    }

    /// A copy that failed: its device number is never used again (SPEC-v0 2.10, "once per
    /// device number"). Revokes it and gives the same Signal device a new number with the same
    /// share. Returns the new number.
    public static func reassignAfterFailedCopy(peerAci: String, failedDevice: UInt32) throws -> UInt32 {
        let row = try status(peerAci: peerAci)?.rows.first { $0.device == failedDevice }
        if row?.revoked == false {
            try revoke(peerAci: peerAci, device: failedDevice)
        }
        guard let id = row?.signalDeviceId, let name = row?.name else {
            throw VernamPadServiceError.pad(OWSLocalizedString("VERNAM_DEVICES_ERROR_NO_RECORD", comment: "Error when a pad copy is retried for a linked device this phone has no record of."))
        }
        return try assign(peerAci: peerAci, to: VernamSignalDevice(id: id, name: name), sharePercent: row?.sharePercent ?? defaultSharePercent)
    }

    /// Sends every queued control now (`SPLIT`, `REVOKE`, ...), to the peer and my own devices.
    static func flush(link: VernamPadLink, pad: VernamPad) throws {
        let envelopes: [Data]
        do {
            envelopes = try pad.takePendingControls()
        } catch let error as PadError {
            throw padFailure(error)
        }
        try send(envelopes, link: link)
    }

    private static func send(_ envelopes: [Data], link: VernamPadLink) throws {
        guard !envelopes.isEmpty else { return }
        let queued = SSKEnvironment.shared.databaseStorageRef.write { tx in
            VernamControlMessage.send(envelopes, toPeerAci: link.peerAci, toOwnDevices: true, tx: tx)
        }
        guard queued else {
            throw VernamPadServiceError.pad(OWSLocalizedString("VERNAM_PAD_ERROR_NOT_REGISTERED", comment: "Error when pad notices cannot be sent because the account is not registered."))
        }
    }

    private static func openPrimary(peerAci: String) throws -> (VernamPadLink, VernamPad) {
        guard let link = try VernamPadRegistry.link(forPeerAci: peerAci) else { throw VernamPadServiceError.noPad }
        let pad = try VernamPads.open(link)
        guard try pad.deviceInfo().device == 0 else {
            throw VernamPadServiceError.pad(OWSLocalizedString("VERNAM_DEVICES_ERROR_NOT_PRIMARY", comment: "Error when a device that is not the pad's primary tries to manage linked devices."))
        }
        return (link, pad)
    }

    private static func padFailure(_ error: PadError) -> VernamPadServiceError {
        .pad(String.nonPluralLocalizedStringWithFormat(OWSLocalizedString("VERNAM_PAD_ERROR_NOT_READABLE_FORMAT", comment: "Error when the pad cannot be read. Embeds a short reason in English."), VernamPads.sendReason(for: error)))
    }

    // MARK: Signal unlink

    /// One live pad share of a Signal linked device.
    public struct Share: Sendable {
        public var peerAci: String
        public var device: UInt32
    }

    /// The live pad shares given to Signal device `signalDeviceId`, in every chat. Called after
    /// Signal unlinked that device, to offer revoking them.
    public static func liveShares(signalDeviceId: UInt32) -> [Share] {
        guard let links = try? VernamPadRegistry.links() else { return [] }
        var out = [Share]()
        for link in links {
            guard let rows = try? status(peerAci: link.peerAci)?.rows else { continue }
            for row in rows where !row.revoked && row.signalDeviceId == signalDeviceId {
                out.append(Share(peerAci: link.peerAci, device: row.device))
            }
        }
        return out
    }
}
