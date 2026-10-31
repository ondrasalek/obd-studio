import Foundation
import OBDKit

// Port of obdapp's src-tauri/src/vehicle/{profile,manifest}.rs: the diagnostic profiles and their versioned JSON
// manifests (service lists, ECU variant matchers, data provenance), validated when loaded.

enum DiagnosticProfile: String, Codable, Sendable, CaseIterable, Identifiable {
    case genericObd2
    case vwMqb

    var id: String { rawValue }

    var slug: String {
        switch self {
        case .genericObd2: "generic-obd2"
        case .vwMqb: "vw-mqb"
        }
    }

    var displayName: String {
        switch self {
        case .genericObd2: "Standardní OBD-II · automatická detekce"
        case .vwMqb: "Volkswagen Group MQB · UDS 500 kbps"
        }
    }
}

enum ProfileManifestStatus: String, Codable, Sendable {
    case standard, experimental, verified

    var displayName: String {
        switch self {
        case .standard: "standard"
        case .experimental: "experimentální"
        case .verified: "ověřený"
        }
    }
}

struct ProfileTransport: Codable, Equatable, Sendable {
    var `protocol`: String
    var addressing: String
}

struct EcuVariantMatcher: Codable, Equatable, Sendable {
    var ecuAddress: String
    var partNumber: String
    /// Exact, evidence-backed versions only. An empty list never authorises decoding.
    var softwareVersions: [String]
    var signalGroups: [LiveDataGroup]
    var scope: String
}

enum ProfileDataSourceKind: String, Codable, Sendable { case standard, curated, odx }

struct ProfileDataSource: Codable, Equatable, Sendable {
    var kind: ProfileDataSourceKind
    var reference: String
}

struct ProfileManifest: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var id: String
    var version: String
    var displayName: String
    var diagnosticProfile: DiagnosticProfile
    var status: ProfileManifestStatus
    var transport: ProfileTransport
    var readServices: [String]
    var writeServices: [String]
    var variantMatchers: [EcuVariantMatcher]
    var dataSource: ProfileDataSource
}

enum ProfileManifests {
    static let currentSchemaVersion = 2

    private final class ResourceAnchor {}

    /// Loads and validates the bundled manifest of a profile. `data` overrides the bundle (for tests).
    static func manifest(for profile: DiagnosticProfile, data override: Data? = nil) throws -> ProfileManifest {
        let data: Data
        if let override {
            data = override
        } else {
            let bundle = Bundle(for: ResourceAnchor.self)
            guard let url = bundle.url(forResource: profile.slug, withExtension: "json", subdirectory: "profile_manifests"),
                let loaded = try? Data(contentsOf: url)
            else { throw AppError("PROFILE_MANIFEST_INVALID", "Vestavěný diagnostický profil nelze načíst: soubor \(profile.slug).json chybí.") }
            data = loaded
        }
        let manifest: ProfileManifest
        do { manifest = try JSONDecoder().decode(ProfileManifest.self, from: data) } catch {
            throw AppError("PROFILE_MANIFEST_INVALID", "Vestavěný diagnostický profil nelze načíst: \(error.localizedDescription)")
        }
        try validate(manifest, expected: profile)
        return manifest
    }

    static func validate(_ manifest: ProfileManifest, expected: DiagnosticProfile) throws {
        func fail(_ message: String) -> AppError { AppError("PROFILE_MANIFEST_INVALID", message) }

        if manifest.schemaVersion != currentSchemaVersion {
            throw fail("Profil \(manifest.id) používá schema \(manifest.schemaVersion), podporováno je schema \(currentSchemaVersion).")
        }
        if manifest.id != expected.slug || manifest.diagnosticProfile != expected {
            throw fail("Identita manifestu neodpovídá vybranému diagnostickému profilu.")
        }
        if manifest.version.trimmingCharacters(in: .whitespaces).isEmpty || manifest.displayName.trimmingCharacters(in: .whitespaces).isEmpty {
            throw fail("Manifest nemá verzi nebo zobrazovaný název.")
        }

        var services = Set<String>()
        for service in manifest.readServices + manifest.writeServices {
            if service.count != 2 || !service.allSatisfy({ $0.isASCII && $0.isHexDigit }) { throw fail("Služba \(service) není jednobajtový hex SID.") }
            if !services.insert(service.uppercased()).inserted { throw fail("Služba \(service) je v manifestu uvedena vícekrát.") }
        }

        if expected == .vwMqb, !manifest.writeServices.isEmpty { throw fail("Experimentální MQB manifest nesmí povolit zápisové služby.") }

        for matcher in manifest.variantMatchers {
            if matcher.ecuAddress.count != 2 || !matcher.ecuAddress.allSatisfy({ $0.isASCII && $0.isHexDigit })
                || matcher.partNumber.trimmingCharacters(in: .whitespaces).isEmpty || matcher.scope.trimmingCharacters(in: .whitespaces).isEmpty
            {
                throw fail("Manifest obsahuje neplatný ECU matcher.")
            }
            let badVersion = matcher.softwareVersions.contains { version in
                version.trimmingCharacters(in: .whitespaces).isEmpty || version != version.trimmingCharacters(in: .whitespaces)
                    || !version.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F } || version.contains("*") || version.contains("?")
            }
            if matcher.signalGroups.isEmpty || matcher.signalGroups.contains(where: { Signals.definitions(for: $0).isEmpty }) || badVersion {
                throw fail("ECU matcher musí určit skupiny signálů a přesné verze software bez wildcardů.")
            }
        }
    }
}
