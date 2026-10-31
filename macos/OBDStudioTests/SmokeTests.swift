import Foundation
import OBDKit
import Testing

@testable import OBDStudio

private func core() -> DiagnosticCore { DiagnosticCore(log: { _ in }, state: { _ in }) }

@Suite struct ManifestTests {
    @Test func bundledManifestsLoadAndValidate() throws {
        for profile in DiagnosticProfile.allCases {
            let manifest = try ProfileManifests.manifest(for: profile)
            #expect(manifest.id == profile.slug)
        }
        #expect(try ProfileManifests.manifest(for: .vwMqb).writeServices.isEmpty)
    }

    @Test func mqbManifestRejectsWriteServices() throws {
        var manifest = try ProfileManifests.manifest(for: .vwMqb)
        manifest.writeServices = ["2E"]
        #expect(throws: AppError.self) { try ProfileManifests.validate(manifest, expected: .vwMqb) }
    }
}

@Suite struct ProtocolTests {
    @Test func udsPolicyBlocksWrites() throws {
        let request = UdsRequest(txId: 0x7E0, rxId: 0x7E8, payloadHex: "2EF1900000")
        let error = #expect(throws: AppError.self) { try request.validate() }
        #expect(error?.code == "SERVICE_BLOCKED")
        #expect(throws: Never.self) { try UdsRequest(txId: 0x7E0, rxId: 0x7E8, payloadHex: "22F187").validate() }
    }

    @Test func stnReplyDetectsAdapterErrors() {
        #expect(throws: AppError.self) { try StnReply.parse("NO DATA\r>", command: "0100") }
    }

    @Test func dtcListDecoding() {
        let list = ControlUnits.decodeDtcList("5902FF11223308")
        #expect(list?.count == 1)
        #expect(list?.first?.code == "P1122")
        #expect(list?.first?.confirmed == true)
        #expect(ControlUnits.decodeDtcList("5902FF")?.isEmpty == true)
        #expect(ControlUnits.decodeDtcList("5902FF112233") == nil)
    }

    @Test func probeDidValidation() throws {
        #expect(try ControlUnits.validateProbeDids([1, 2, 1]) == [1, 2])
        #expect(throws: AppError.self) { try ControlUnits.validateProbeDids([]) }
        #expect(throws: AppError.self) { try ControlUnits.validateProbeDids(Array(0..<17)) }
    }

    @Test func asciiIdentifier() {
        #expect(ControlUnits.decodeAsciiIdentifier("62F18930344C393036303237500000", did: 0xF189) == "04L906027P")
    }
}

@Suite struct VerificationTests {
    @Test func bundledMqbProfileNeverDecodesManufacturerValues() throws {
        let c = core()
        _ = try c.connectDemo(profile: .vwMqb)
        // Demo is simulated, so decoding is allowed — verify through the gate directly with a real (non-simulated) run.
        let manifest = try ProfileManifests.manifest(for: .vwMqb)
        var requested: [UInt16] = []
        let (verification, values) = try VerifiedLiveData.readMqbValues(group: .dpf, manifest: manifest, simulated: false) { did in
            requested.append(did)
            let text = did == 0xF187 ? "04L906027P" : "TEST-0001"
            let hex = text.utf8.map { String(format: "%02X", $0) }.joined()
            let request = try UdsRequest(txId: 0x7E0, rxId: 0x7E8, payloadHex: String(format: "22%04X", did)).validate()
            return try UdsResponse.parse(requestId: 1, request: request, reply: try StnReply.parse(String(format: "7E862%04X", did) + hex + "\r>", command: "STPX"))
        }
        #expect(requested == [0xF187, 0xF189])
        #expect(verification.status == .unverified)
        #expect(values.allSatisfy { $0.status == .unverified && $0.value == nil })
    }

    @Test func exactMatchAuthorisesDecoding() throws {
        var manifest = try ProfileManifests.manifest(for: .vwMqb)
        manifest.variantMatchers[0].softwareVersions = ["TEST-0001"]
        let identity = EcuIdentity(partNumber: "04L906027P", softwareVersion: "TEST-0001")
        #expect(LiveDataVerification.forMqbEngine(manifest: manifest, group: .dpf, identity: identity, simulated: false).status == .matched)
        #expect(!LiveDataVerification.forMqbEngine(manifest: manifest, group: .engine, identity: identity, simulated: false).allowsMqbDecoding)
        let other = EcuIdentity(partNumber: "04L906027Q", softwareVersion: "TEST-0001")
        #expect(!LiveDataVerification.forMqbEngine(manifest: manifest, group: .dpf, identity: other, simulated: false).allowsMqbDecoding)
    }
}

@Suite struct DemoSessionTests {
    @Test func genericDemoReadsAllGroups() throws {
        let c = core()
        _ = try c.connectDemo(profile: .genericObd2)
        for group in LiveDataGroup.allCases {
            let snapshot = try c.readLiveData(group)
            #expect(snapshot.verification.status == .simulated)
            #expect(!snapshot.values.isEmpty)
        }
        let rpm = try c.readLiveData(.engine).values.first { $0.key == "engineRpm" }
        #expect(rpm?.value == 0)
    }

    @Test func mqbDemoDecodesDidsAndScans() throws {
        let c = core()
        _ = try c.connectDemo(profile: .vwMqb)
        let engine = try c.readLiveData(.engine)
        #expect(engine.values.contains { $0.key == "engineRpm" && $0.value == 800 })
        let scan = try c.scanControlUnits(.drivingModes)
        #expect(scan.units.count == 7)
        #expect(scan.units.allSatisfy { $0.status == .detected })
        let probe = try c.probeDids(area: .drivingModes, unitKey: "engine", dids: [0xF40C, 0x0001])
        #expect(probe.values.map(\.status) == [.readable, .unsupported])
    }

    @Test func profileMismatchIsRejected() throws {
        let c = core()
        _ = try c.connectDemo(profile: .genericObd2)
        let error = #expect(throws: AppError.self) { try c.scanControlUnits(.chassis) }
        #expect(error?.code == "PROFILE_MISMATCH")
        #expect(throws: AppError.self) { try c.sendUds(UdsRequest(txId: 0x7E0, rxId: 0x7E8, payloadHex: "22F187")) }
    }

    @Test func notConnectedIsReported() {
        let error = #expect(throws: AppError.self) { try core().readLiveData(.engine) }
        #expect(error?.code == "NOT_CONNECTED")
    }
}

@Suite struct ClearDtcTests {
    @Test func requiresExactPhraseAndGenericProfile() {
        #expect(throws: AppError.self) { try ClearDtcPolicy.validateRequest(confirmation: "smazat emisni dtc", profile: .genericObd2) }
        #expect(throws: AppError.self) { try ClearDtcPolicy.validateRequest(confirmation: "SMAZAT EMISNI DTC", profile: .vwMqb) }
        #expect(throws: Never.self) { try ClearDtcPolicy.validateRequest(confirmation: "SMAZAT EMISNI DTC", profile: .genericObd2) }
    }

    @Test func vehicleStateGuards() {
        #expect(throws: AppError.self) { try ClearDtcPolicy.validateVehicleState(voltage: 11.99, rpm: 0) }
        #expect(throws: AppError.self) { try ClearDtcPolicy.validateVehicleState(voltage: 12.6, rpm: 850) }
        #expect(throws: Never.self) { try ClearDtcPolicy.validateVehicleState(voltage: 12.5, rpm: 0) }
    }

    @Test func demoClearsWhenEngineOff() throws {
        let c = core()
        _ = try c.connectDemo(profile: .genericObd2)
        // Demo reports 800 rpm for PID 0C in MQB only; generic demo answers 0 rpm, so clearing is allowed.
        let result = try c.clearEmissionDtcs(confirmation: "SMAZAT EMISNI DTC")
        #expect(result.completed)
    }
}

@Suite struct CapabilityTests {
    @Test func writesAreNeverAvailableExceptClearDtcInGeneric() {
        for profile in DiagnosticProfile.allCases {
            for item in Capabilities.all(for: profile) where item.kind == .coding || item.kind == .service {
                if item.id == "clear-dtc", profile == .genericObd2 { continue }
                #expect(item.state != .available)
            }
        }
        #expect(Capabilities.codingCapabilities().count == 27)
    }
}
