import XCTest
@testable import audio_router

final class GatherMsgpackTests: XCTestCase {
    func testHandshakeRoundTrips() throws {
        let frame = GatherValue.map([
            "type": .string("Action"),
            "txnId": .string("abc"),
            "action": .string("loadSpaceUser"),
            "args": .array([
                .string("SpaceUser"),
                .null,
                .map([
                    "connectionTarget": .string("OfficeView"),
                    "clientPlatform": .string("Desktop"),
                ]),
            ]),
        ])
        let decoded = try GatherMsgpack.decode(try GatherMsgpack.encode(frame))
        XCTAssertEqual(decoded, frame)
    }

    func testTimestampInt64RoundTrips() throws {
        let value = GatherValue.int(1_700_000_000_000)
        XCTAssertEqual(try GatherMsgpack.decode(try GatherMsgpack.encode(value)), value)
    }

    func testUndefinedExtensionIsNotNull() throws {
        let decoded = try GatherMsgpack.decode(Data([0xc7, 0x00, 0x04]))
        XCTAssertEqual(decoded, .undefined)
        XCTAssertNotEqual(decoded, .null)
    }

    func testAvailabilityValueObject() throws {
        let inner = try GatherMsgpack.encode(.map([
            "k": .string("SpaceUserAvailability"),
            "v": .string("Busy"),
        ]))
        var wrapped = Data([0xc7, UInt8(inner.count), 0x00])
        wrapped.append(inner)
        let decoded = try GatherMsgpack.decode(wrapped)
        XCTAssertEqual(decoded, .map([
            "$type": .string("SpaceUserAvailability"),
            "value": .string("Busy"),
        ]))
    }

    func testTruncatedInputThrows() {
        XCTAssertThrowsError(try GatherMsgpack.decode(Data([0xa5, 0x61])))
    }
}

final class GatherOfficeTests: XCTestCase {
    private let uid = "uid-me"

    func testTwoPeopleInAClusterEngages() {
        let office = seeded()
        XCTAssertEqual(office.presence.clusterCount, 2)
        XCTAssertEqual(office.presence.occupancy, 2)
        XCTAssertEqual(office.presence.statusLine(space: "HQ"), "In a conversation · 2")
    }

    func testAloneOrAtTheDeskDoesNotEngage() {
        var office = GatherOffice(authUserId: uid)
        _ = office.ingest(dump([
            connection(spaceUser: "me"),
            user(id: "me", cluster: nil, availability: "Active"),
            user(id: "nearby", cluster: "other", availability: "Active"),
        ]))
        XCTAssertEqual(office.presence.occupancy, 0)
        XCTAssertEqual(office.presence.statusLine(space: "HQ"), "At your desk · HQ")

        _ = office.ingest(delta([replace("me", path: "/clusterId", data: .string("solo"))]))
        XCTAssertEqual(office.presence.clusterCount, 1)
        XCTAssertEqual(office.presence.occupancy, 1)
        XCTAssertTrue(office.presence.statusLine(space: "HQ").hasPrefix("Alone"))
    }

    func testBotsAndRecordingClientsDoNotCount() {
        var office = GatherOffice(authUserId: uid)
        _ = office.ingest(dump([
            connection(spaceUser: "me"),
            user(id: "me", cluster: "c", availability: "Active"),
            user(id: "bot", cluster: "c", availability: "Active", bot: true),
            user(id: "rec", cluster: "c", availability: "Active", kind: "RecordingClient"),
        ]))
        XCTAssertEqual(office.presence.clusterCount, 1)
        XCTAssertEqual(office.presence.occupancy, 1)
    }

    func testBusyAndFocusLeaveMusicUp() {
        for status in ["Busy", "Away", "Offline", "Focused", "FocusedCoworking"] {
            let office = seeded(availability: status)
            XCTAssertEqual(office.presence.clusterCount, 2, status)
            XCTAssertEqual(office.presence.occupancy, 0, status)
            XCTAssertTrue(office.presence.statusLine(space: "HQ").contains("music stays up"), status)
        }
    }

    func testLeavingTheClusterReleases() {
        var office = seeded()
        _ = office.ingest(delta([replace("me", path: "/clusterId", data: .undefined)]))
        XCTAssertEqual(office.presence.clusterCount, 0)
        XCTAssertEqual(office.presence.occupancy, 0)

        _ = office.ingest(delta([replace("me", path: "/clusterId", data: .string(""))]))
        XCTAssertEqual(office.presence.occupancy, 0)
    }

    func testDisconnectedPartnerDoesNotCount() {
        var office = seeded()
        _ = office.ingest(delta([replace("them", path: "/connected", data: .bool(false))]))
        XCTAssertEqual(office.presence.clusterCount, 1)
    }

    func testClosedGatherReportsNotInTheOffice() {
        var office = seeded()
        _ = office.ingest(delta([
            .map([
                "op": .string("deletemodel"),
                "model": .string("SpaceUser"),
                "id": .string("me"),
            ]),
        ]))
        XCTAssertFalse(office.presence.inOffice)
        XCTAssertEqual(office.presence.occupancy, 0)
        XCTAssertTrue(office.presence.statusLine(space: "HQ").hasPrefix("Not in the office"))
    }

    func testIdentityViaUserAccountWhenConnectionIsMissing() {
        var office = GatherOffice(authUserId: uid)
        _ = office.ingest(dump([
            add("UserAccount", [
                "id": .string("acct"),
                "firebaseAuthId": .string(uid),
            ]),
            user(id: "me", cluster: "c", availability: "Active", account: "acct"),
            user(id: "them", cluster: "c", availability: "Active"),
        ]))
        XCTAssertEqual(office.presence.occupancy, 2)
    }

    func testDifferentClusterIsNotAConversation() {
        var office = GatherOffice(authUserId: uid)
        _ = office.ingest(dump([
            connection(spaceUser: "me"),
            user(id: "me", cluster: "mine", availability: "Active"),
            user(id: "them", cluster: "theirs", availability: "Active"),
        ]))
        XCTAssertEqual(office.presence.clusterCount, 1)
    }

    private func seeded(availability: String = "Active") -> GatherOffice {
        var office = GatherOffice(authUserId: uid)
        _ = office.ingest(dump([
            connection(spaceUser: "me"),
            add("Space", ["id": .string("space"), "name": .string("HQ")]),
            user(id: "me", cluster: "c", availability: availability),
            user(id: "them", cluster: "c", availability: "Active"),
        ]))
        return office
    }

    private func connection(spaceUser: String) -> GatherValue {
        add("Connection", [
            "id": .string("conn"),
            "authUserId": .string(uid),
            "spaceUserId": .string(spaceUser),
        ])
    }

    private func user(id: String, cluster: String?, availability: String, bot: Bool = false, kind: String? = nil, account: String? = nil) -> GatherValue {
        var data: [String: GatherValue] = [
            "id": .string(id),
            "connected": .bool(true),
            "isBot": .bool(bot),
            "userSetAvailability": .map([
                "$type": .string("SpaceUserAvailability"),
                "value": .string(availability),
            ]),
        ]
        if let cluster { data["clusterId"] = .string(cluster) }
        if let kind { data["type"] = .string(kind) }
        if let account { data["userAccountId"] = .string(account) }
        return add("SpaceUser", data)
    }

    private func add(_ model: String, _ data: [String: GatherValue]) -> GatherValue {
        .map([
            "op": .string("addmodel"),
            "model": .string(model),
            "data": .map(data),
        ])
    }

    private func replace(_ id: String, path: String, data: GatherValue) -> GatherValue {
        .map([
            "op": .string("replace"),
            "model": .string("SpaceUser"),
            "id": .string(id),
            "path": .string(path),
            "data": data,
        ])
    }

    private func dump(_ patches: [GatherValue]) -> GatherValue {
        .map(["type": .string("FullStateChunk"), "fullStatePatches": .array(patches)])
    }

    private func delta(_ patches: [GatherValue]) -> GatherValue {
        .map(["type": .string("DeltaState"), "patches": .array(patches)])
    }
}

final class GatherSessionTests: XCTestCase {
    func testPreferredSpaceUsesTheSavedOffice() {
        let older = GatherSpace(id: "old", name: "Old", lastVisited: Date(timeIntervalSince1970: 10))
        let newer = GatherSpace(id: "new", name: "New", lastVisited: Date(timeIntervalSince1970: 20))
        XCTAssertEqual(GatherSession.preferredSpace(in: [older, newer], savedID: "old")?.id, "old")
        XCTAssertEqual(GatherSession.preferredSpace(in: [older, newer], savedID: "")?.id, "new")
        XCTAssertEqual(GatherSession.preferredSpace(in: [older, newer], savedID: "missing")?.id, "new")
    }

    func testRefreshTokenScanReadsBlinkStringsNewestLastInTheFile() {
        let older = String(repeating: "a", count: 120)
        let newer = String(repeating: "b", count: 180)
        var data = Data("refreshToken".utf8)
        data.append(blink(older))
        data.append(Data("refreshToken".utf8))
        data.append(blink(newer))
        XCTAssertEqual(GatherSession.refreshTokens(in: data), [older, newer])
    }

    func testParseSpacesReadsTheRecentSpacesMap() throws {
        let json = """
        {"space-1":{"id":"space-1","name":"Example Office","lastVisited":"2026-09-01T15:04:05Z"}}
        """.data(using: .utf8)!
        let spaces = GatherSession.parseSpaces(json)
        XCTAssertEqual(spaces.count, 1)
        XCTAssertEqual(spaces[0].name, "Example Office")
        XCTAssertNotNil(spaces[0].lastVisited)
    }

    func testGatherBundleIsNotAGenericCommunicationsApp() {
        XCTAssertTrue(ProcessDetector.isGatherApp("com.gather.GatherV2"))
        XCTAssertTrue(ProcessDetector.isGatherApp("com.gather.GatherV2.helper"))
        XCTAssertFalse(ProcessDetector.isCommunicationsApp("com.gather.GatherV2"))
        XCTAssertFalse(ProcessDetector.isGatherApp("com.hnc.Discord"))
    }

    private func blink(_ text: String) -> Data {
        var out = Data([0x22])
        var length = text.utf8.count
        repeat {
            var byte = UInt8(length & 0x7f)
            length >>= 7
            if length != 0 { byte |= 0x80 }
            out.append(byte)
        } while length != 0
        out.append(contentsOf: text.utf8)
        return out
    }
}
