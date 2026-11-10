import Foundation

/// What auto-pause needs to know about the local user, folded out of Gather's
/// space roster. `clusterCount` includes self. `occupancy` is the number auto-pause
/// compares against 2: a Busy / Away / Focus status reports 0 so music stays up
/// even if the avatar is still standing in a bubble.
struct GatherPresence: Equatable, Sendable {
    var inOffice = false
    var clusterCount = 0
    var availability: String?
    var spaceName: String?

    /// Headcount that should duck or pause. Suppressed statuses report 0.
    var occupancy: Int {
        if Self.suppressesMusic(availability) { return 0 }
        return clusterCount
    }

    static func suppressesMusic(_ availability: String?) -> Bool {
        switch availability {
        case "Busy", "Away", "Offline", "Focused", "FocusedCoworking":
            return true
        default:
            return false
        }
    }

    func statusLine(space fallback: String) -> String {
        let space = spaceName ?? fallback
        if !inOffice { return "Not in the office · \(space)" }
        if Self.suppressesMusic(availability), clusterCount >= 2 {
            return "\(Self.suppressLabel(availability)) — music stays up"
        }
        if let availability, Self.suppressesMusic(availability), availability == "Busy" || availability == "Away" || availability == "Offline" {
            return "\(Self.suppressLabel(availability)) · \(space)"
        }
        switch clusterCount {
        case 2...: return "In a conversation · \(clusterCount)"
        case 1: return "Alone · \(space)"
        default: return "At your desk · \(space)"
        }
    }

    private static func suppressLabel(_ availability: String?) -> String {
        switch availability {
        case "Busy": return "Busy"
        case "Away", "Offline": return "Away"
        default: return "Focus"
        }
    }
}

private struct GatherMember: Equatable {
    var clusterId: String?
    var connected = true
    var isBot = false
    var kind: String?
    var availability: String?
    var userAccountId: String?
}

/// Folds Gather game-socket frames into "how many people are in my conversation."
///
/// The server publishes that as `SpaceUser.clusterId`: everyone in the same bubble
/// (a desk conversation, a locked chat, a meeting) shares one id, and it clears when
/// you walk away. People merely nearby do not. Bots and recording clients are not
/// people. This type never sends frames.
struct GatherOffice: Equatable {
    var authUserId: String

    init(authUserId: String) {
        self.authUserId = authUserId
    }

    private(set) var selfId: String?
    private(set) var spaceName: String?
    private var myUserAccountId: String?
    private var members: [String: GatherMember] = [:]

    var presence: GatherPresence {
        var p = GatherPresence(spaceName: spaceName)
        guard let selfId, let me = members[selfId] else { return p }
        p.availability = me.availability
        p.inOffice = me.connected
        guard me.connected, let cluster = me.clusterId, !cluster.isEmpty else { return p }
        var count = 0
        for member in members.values {
            guard member.connected, member.clusterId == cluster else { continue }
            if member.isBot || member.kind == "RecordingClient" { continue }
            count += 1
        }
        p.clusterCount = count
        return p
    }

    /// Applies one decoded frame. Returns whether `presence` changed.
    mutating func ingest(_ frame: GatherValue) -> Bool {
        guard let root = frame.map else { return false }
        if root["type"]?.string == "Heartbeat" { return false }
        let before = presence
        applyList(root["fullStatePatches"])
        applyList(root["patches"])
        identifySelf()
        return presence != before
    }

    private mutating func applyList(_ value: GatherValue?) {
        guard let patches = value?.array else { return }
        for patch in patches { apply(patch) }
    }

    private mutating func apply(_ patch: GatherValue) {
        guard let fields = patch.map, let op = fields["op"]?.string, let model = fields["model"]?.string else { return }
        switch model {
        case "SpaceUser":
            applyUser(op: op, fields: fields)
        case "Connection":
            guard op == "addmodel", let data = fields["data"]?.map,
                  data["authUserId"]?.string == authUserId,
                  let spaceUserId = data["spaceUserId"]?.string, !spaceUserId.isEmpty,
                  selfId == nil else { return }
            selfId = spaceUserId
        case "UserAccount":
            guard op == "addmodel", let data = fields["data"]?.map,
                  data["firebaseAuthId"]?.string == authUserId,
                  let id = data["id"]?.string else { return }
            myUserAccountId = id
        case "Space":
            guard op == "addmodel", let name = fields["data"]?.map?["name"]?.string, !name.isEmpty else { return }
            spaceName = name
        default:
            break
        }
    }

    private mutating func applyUser(op: String, fields: [String: GatherValue]) {
        switch op {
        case "addmodel":
            guard let data = fields["data"]?.map, let id = data["id"]?.string else { return }
            var member = members[id] ?? GatherMember()
            merge(&member, data)
            members[id] = member
        case "deletemodel":
            guard let id = fields["id"]?.string else { return }
            var member = members[id] ?? GatherMember()
            member.connected = false
            members[id] = member
        case "replace":
            guard let id = fields["id"]?.string, let path = fields["path"]?.string else { return }
            let segments = path.split(separator: "/").map(String.init).filter { !$0.isEmpty }
            guard let field = segments.first else { return }
            var member = members[id] ?? GatherMember()
            let data = fields["data"] ?? .null
            switch field {
            case "clusterId":
                member.clusterId = Self.clusterString(data)
            case "connected":
                if case .bool(let b) = data { member.connected = b }
            case "isBot":
                if case .bool(let b) = data { member.isBot = b }
            case "type":
                member.kind = Self.nonEmptyString(data)
            case "userAccountId":
                member.userAccountId = Self.nonEmptyString(data)
            case "userSetAvailability":
                if segments.count >= 2, segments[1] == "value" {
                    member.availability = Self.nonEmptyString(data)
                } else {
                    member.availability = Self.availabilityString(data)
                }
            default:
                return
            }
            members[id] = member
        default:
            break
        }
    }

    private mutating func merge(_ member: inout GatherMember, _ data: [String: GatherValue]) {
        if let id = data["userAccountId"] { member.userAccountId = Self.nonEmptyString(id) }
        if let value = data["clusterId"] { member.clusterId = Self.clusterString(value) }
        if case .bool(let b) = data["connected"] { member.connected = b }
        if case .bool(let b) = data["isBot"] { member.isBot = b }
        if let kind = data["type"] { member.kind = Self.nonEmptyString(kind) }
        if let availability = data["userSetAvailability"] {
            member.availability = Self.availabilityString(availability)
        }
    }

    private mutating func identifySelf() {
        guard selfId == nil, let myUserAccountId else { return }
        for (id, member) in members where member.userAccountId == myUserAccountId {
            selfId = id
            return
        }
    }

    private static func clusterString(_ value: GatherValue) -> String? {
        guard case .string(let s) = value, !s.isEmpty else { return nil }
        return s
    }

    private static func nonEmptyString(_ value: GatherValue) -> String? {
        guard case .string(let s) = value, !s.isEmpty else { return nil }
        return s
    }

    /// Availability arrives as a value object (`$type` + `value`) or, on a
    /// `/userSetAvailability/value` patch, as the bare string.
    private static func availabilityString(_ value: GatherValue) -> String? {
        switch value {
        case .string(let s):
            return s.isEmpty ? nil : s
        case .map(let map):
            return nonEmptyString(map["value"] ?? .null)
        default:
            return nil
        }
    }
}
