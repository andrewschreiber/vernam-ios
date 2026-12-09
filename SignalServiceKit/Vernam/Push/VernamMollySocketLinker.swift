//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import VernamFfi

/// Creates the MollySocket linked device headlessly, from the primary (docs/integration/ios.md
/// 3.2, a port of Molly's `MollySocketRepository.createDevice`).
///
/// The primary asks Signal for a device verification code and then performs the secondary's
/// side of `PUT /v1/devices/link` itself, with a fresh password and prekeys signed by its own
/// identity keys. The new device has `fetchesMessages = true` and no APNs token. Nobody ever
/// decrypts as that device: MollySocket only watches its socket for "a message is waiting".
///
/// The prekeys are generated here and never stored in the primary's prekey stores
/// (`PreKeyTaskManager.createForRegistration` would persist them as the primary's own).
///
/// The core's `PushMachine` decides when to link and unlink (`PushAction.linkDevice`,
/// `.unlinkDevice`); `VernamPush` calls this and feeds the outcome back.
enum VernamMollySocketLinker {

    enum LinkError: Error, CustomStringConvertible {
        /// This install is a linked device: only the primary can create one.
        case notPrimary
        case failed(String)

        var description: String {
            switch self {
            case .notPrimary: return "not the primary device"
            case .failed(let why): return why
            }
        }
    }

    private struct LinkDeviceRequest: Encodable {
        var verificationCode: String
        var accountAttributes: Attributes
        var aciSignedPreKey: OWSRequestFactory.SignedPreKey
        var aciPqLastResortPreKey: OWSRequestFactory.KyberPreKey
        var pniSignedPreKey: OWSRequestFactory.SignedPreKey?
        var pniPqLastResortPreKey: OWSRequestFactory.KyberPreKey?
    }

    /// The same JSON as the `Signal` target's `DeviceAttributes` (internal there).
    private struct Attributes: Encodable {
        var fetchesMessages: Bool
        var registrationId: UInt32
        var pniRegistrationId: UInt32?
        var name: Data
        var capabilities: AccountAttributes.Capabilities
    }

    static func link() async throws -> MollySocketCredentials {
        let bridge = DependenciesBridge.shared
        let (isPrimary, localIdentifiers, aciKeyPair, pniKeyPair) = bridge.db.read { tx in
            (
                bridge.tsAccountManager.registrationState(tx: tx).isPrimaryDevice == true,
                bridge.tsAccountManager.localIdentifiers(tx: tx),
                bridge.identityManager.identityKeyPair(for: .aci, tx: tx),
                bridge.identityManager.identityKeyPair(for: .pni, tx: tx),
            )
        }
        guard isPrimary else { throw LinkError.notPrimary }
        guard let localIdentifiers, let aciKeyPair else {
            throw LinkError.failed("not registered")
        }
        let aci = localIdentifiers.aci
        // PNI keys only when the account has a PNI and its identity key (as Molly does).
        let pniIdentity = localIdentifiers.pni == nil ? nil : pniKeyPair

        let networkManager = SSKEnvironment.shared.networkManagerRef
        let code: String
        do {
            code = try await DeviceProvisioningServiceImpl(networkManager: networkManager)
                .requestDeviceProvisioningCode().verificationCode
        } catch is DeviceLimitExceededError {
            throw LinkError.failed("the account already has the maximum number of linked devices")
        }

        let password = Randomness.generateRandomBytes(18).base64EncodedString()
        let attributes = Attributes(
            fetchesMessages: true,
            registrationId: RegistrationIdGenerator.generate(),
            pniRegistrationId: pniIdentity == nil ? nil : RegistrationIdGenerator.generate(),
            name: try OWSDeviceNames.encryptDeviceName(
                plaintext: VernamPushConfig.mollySocketDeviceName,
                identityKeyPair: aciKeyPair.identityKeyPair,
            ),
            // Linked devices have no SVR backups.
            capabilities: AccountAttributes.Capabilities(hasSVRBackups: false),
        )
        let aciKeys = prekeys(signedBy: aciKeyPair.identityKeyPair.privateKey)
        let pniKeys = pniIdentity.map { prekeys(signedBy: $0.identityKeyPair.privateKey) }

        let body = LinkDeviceRequest(
            verificationCode: code,
            accountAttributes: attributes,
            aciSignedPreKey: OWSRequestFactory.SignedPreKey(aciKeys.signed),
            aciPqLastResortPreKey: OWSRequestFactory.KyberPreKey(aciKeys.kyber),
            pniSignedPreKey: pniKeys.map { OWSRequestFactory.SignedPreKey($0.signed) },
            pniPqLastResortPreKey: pniKeys.map { OWSRequestFactory.KyberPreKey($0.kyber) },
        )
        var urlComponents = URLComponents()
        urlComponents.percentEncodedPath = URLPathComponents(["v1", "devices", "link"]).percentEncoded
        var request = TSRequest(url: urlComponents.url!, method: "PUT", body: .encodable(body))
        request.auth = .registration((username: aci.serviceIdString, password: password))

        let statusCode: Int
        let responseData: Data?
        do {
            let response = try await networkManager.asyncRequest(request)
            statusCode = response.responseStatusCode
            responseData = response.responseBodyData
        } catch let error as OWSHTTPError where error.responseStatusCode != 0 {
            statusCode = error.responseStatusCode
            responseData = error.responseBodyData
        }
        switch statusCode {
        case 200:
            break
        case 409:
            throw LinkError.failed("Signal refused the device attributes (409)")
        case 411:
            throw LinkError.failed("the account already has the maximum number of linked devices")
        default:
            throw LinkError.failed("Signal answered HTTP \(statusCode)")
        }
        guard
            let responseData,
            let answer = try? JSONDecoder().decode(ProvisioningServiceResponses.VerifySecondaryDeviceResponse.self, from: responseData)
        else {
            throw LinkError.failed("unreadable answer from Signal")
        }
        Logger.info("Vernam push: linked the MollySocket device \(answer.deviceId)")

        // Learn about the new device now, so the next send includes it instead of failing once
        // with 409 mismatched devices.
        do {
            _ = try await bridge.deviceService.refreshDevices()
        } catch {
            Logger.warn("Vernam push: device list refresh failed: \(error)")
        }

        return MollySocketCredentials(
            aci: aci.serviceIdString,
            deviceId: UInt32(answer.deviceId.rawValue),
            password: password,
        )
    }

    /// Removes a MollySocket device this phone created (`DELETE /v1/devices/<id>`).
    static func unlink(_ device: MollySocketDevice) async throws {
        guard device.createdHere, let deviceId = DeviceId(validating: device.deviceId) else { return }
        try await DependenciesBridge.shared.deviceService.unlinkDevice(deviceId: deviceId)
        _ = try? await DependenciesBridge.shared.deviceService.refreshDevices()
    }

    /// A random-id signed prekey and last-resort Kyber prekey, signed by `identityKey`
    /// (`PreKeyTaskManager.generateKeysForProvisioning` without touching any store).
    private static func prekeys(signedBy identityKey: PrivateKey) -> (signed: SignedPreKeyRecord, kyber: KyberPreKeyRecord) {
        let signed = SignedPreKeyStoreImpl.generateSignedPreKey(keyId: PreKeyId.random(), signedBy: identityKey)
        let kyber = KyberPreKeyStoreImpl.generatePreKeyRecord(keyId: PreKeyId.random(), now: Date(), signedBy: identityKey)
        return (signed, kyber)
    }
}
