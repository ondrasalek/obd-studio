import Foundation
import OBDKit

// Port of obdapp's src-tauri/src/vehicle/{verification,verified_live_data}.rs: manufacturer-specific DID decoding is
// authorised only by an exact match of ECU part number, software version and signal group in the profile manifest.

struct EcuIdentity: Equatable, Sendable {
    var partNumber: String?
    var softwareVersion: String?
}

enum VerificationStatus: String, Sendable { case standard, matched, unverified, simulated }

struct LiveDataVerification: Equatable, Sendable {
    var status: VerificationStatus
    var detail: String
    var profileId: String
    var profileVersion: String
    var source: String
    var identity: EcuIdentity?

    static func standard(manifest: ProfileManifest, simulated: Bool) -> LiveDataVerification {
        LiveDataVerification(
            status: simulated ? .simulated : .standard,
            detail: simulated
                ? "Simulované OBD-II odpovědi; nejde o měření skutečného vozidla."
                : "Standardní OBD-II PID; podporu a použitelnost určuje odpověď ECU.",
            profileId: manifest.id, profileVersion: manifest.version, source: manifest.dataSource.reference, identity: nil)
    }

    static func forMqbEngine(manifest: ProfileManifest, group: LiveDataGroup, identity: EcuIdentity, simulated: Bool) -> LiveDataVerification {
        let status: VerificationStatus
        let detail: String
        if simulated {
            status = .simulated
            detail = "Simulovaná data pro vývoj rozhraní. Neověřují kompatibilitu skutečné ECU ani stav vozidla."
        } else if identity.partNumber == nil || identity.softwareVersion == nil {
            status = .unverified
            detail = "Nepodařilo se získat úplnou identitu motorové ECU (F187/F189). Výrobce-specifické hodnoty nebyly vyžádány ani dekódovány."
        } else if manifest.variantMatchers.contains(where: { matcher in
            matcher.ecuAddress == "01" && matcher.signalGroups.contains(group) && identity.partNumber == matcher.partNumber
                && identity.softwareVersion.map { matcher.softwareVersions.contains($0) } == true
        }) {
            status = .matched
            detail = "Číslo dílu, verze software a skupina signálů odpovídají datovému profilu. Shoda definice není potvrzení bezvadnosti vozidla."
        } else {
            status = .unverified
            detail =
                "Pro tuto kombinaci čísla dílu, verze software a skupiny signálů není doložený dekodér. Výrobce-specifické hodnoty nebyly vyžádány ani dekódovány. Standardní hodnoty lze číst v univerzálním OBD-II profilu."
        }
        return LiveDataVerification(
            status: status, detail: detail, profileId: manifest.id, profileVersion: manifest.version, source: manifest.dataSource.reference,
            identity: identity)
    }

    var allowsMqbDecoding: Bool { status == .matched || status == .simulated }
}

enum VerifiedLiveData {
    /// Identity is read afresh for every group. `readDid` is invoked for signal DIDs only after the exact variant gate
    /// passes; a lost serial connection propagates instead of turning into a compatibility result.
    static func readMqbValues(
        group: LiveDataGroup, manifest: ProfileManifest, simulated: Bool, readDid: (UInt16) throws -> UdsResponse
    ) throws -> (LiveDataVerification, [LiveDataValue]) {
        func readIdentity(_ did: UInt16) throws -> String? {
            do {
                let response = try readDid(did)
                guard response.negativeResponse == nil else { return nil }
                guard let value = ControlUnits.decodeAsciiIdentifier(response.payloadHex, did: did) else { return nil }
                return value.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F } ? value : nil
            } catch let error as AppError where error.code == "SERIAL_ERROR" {
                throw error
            } catch { return nil }
        }
        let identity = EcuIdentity(partNumber: try readIdentity(0xF187), softwareVersion: try readIdentity(0xF189))
        let verification = LiveDataVerification.forMqbEngine(manifest: manifest, group: group, identity: identity, simulated: simulated)
        let definitions = Signals.definitions(for: group)
        guard verification.allowsMqbDecoding else {
            return (verification, definitions.map { $0.unavailable(.unverified, detail: verification.detail) })
        }

        var values: [LiveDataValue] = []
        for definition in definitions {
            do {
                let response = try readDid(definition.did)
                if let negative = response.negativeResponse {
                    let status: LiveDataStatus = ["11", "12", "31"].contains(negative.code) ? .unsupported : .error
                    values.append(definition.unavailable(status, detail: negative.description, rawResponse: response.payloadHex))
                } else {
                    do { values.append(try definition.available(payloadHex: response.payloadHex)) } catch let error as AppError {
                        values.append(definition.unavailable(.error, detail: error.message, rawResponse: response.payloadHex))
                    }
                }
            } catch let error as AppError {
                if error.code == "SERIAL_ERROR" { throw error }
                values.append(definition.unavailable(.error, detail: error.message))
            }
        }
        return (verification, values)
    }
}
