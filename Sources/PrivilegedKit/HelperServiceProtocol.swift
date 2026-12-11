#if !APPSTORE
import Darwin.membership
import Foundation
import Security

/// Only the existing, versioned JSON contract crosses the privileged boundary.
@objc public protocol HelperServiceProtocol {
    func perform(_ argument: String, reply: @escaping (String) -> Void)
    func status(reply: @escaping (String) -> Void)
}

public struct HelperServiceIdentity: Sendable, Equatable {
    public let appID: String
    public let teamID: String
    /// The app's build that carries this service: an older copy of the app
    /// isn't served, since what was fixed in between is fixed in the app too.
    /// Nil where the bundle names no build, as in a development build.
    public var minimumAppBuild: String?
    public var serviceID: String { appID + ".helper" }
    public var plistName: String { serviceID + ".plist" }

    public init?(appID: String, teamID: String) {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard !appID.isEmpty, appID.utf8.count <= 255, appID.unicodeScalars.allSatisfy(allowed.contains),
              teamID.count == 10, teamID.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else { return nil }
        self.appID = appID; self.teamID = teamID
    }

    /// Require Developer ID, the same signing team, the exact code identifier,
    /// and no debugger entitlement. XPC checks the running peer on every message.
    public func requirement(helper: Bool) -> String {
        "anchor apple generic and identifier \"\(helper ? serviceID : appID)\""
            + " and certificate leaf[subject.OU] = \"\(teamID)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and !entitlement[\"com.apple.security.get-task-allow\"] exists"
            // The tool is a bare program without a build number of its own.
            + (helper ? "" : minimumAppBuild.map { " and info[CFBundleVersion] >= \"\($0)\"" } ?? "")
    }

    /// A build number as the app bundle carries it: digits in dotted groups,
    /// compared number by number. Anything else names no build.
    public static func build(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.utf8.count <= 32,
              text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } })
        else { return nil }
        return text
    }

    /// Ad-hoc, test and App Store signatures cannot register this root service.
    public static func current(helper: Bool) -> Self? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any],
              let identifier = values[kSecCodeInfoIdentifier as String] as? String,
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              !helper || identifier.hasSuffix(".helper"),
              var identity = Self(appID: helper ? String(identifier.dropLast(".helper".count)) : identifier, teamID: team)
        else { return nil }
        // The tool lies in the app's bundle, so the bundle's build is the app's.
        identity.minimumAppBuild = build(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(identity.requirement(helper: helper) as CFString, [], &requirement) == errSecSuccess,
              SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else { return nil }
        return identity
    }

    /// The user at the console, and an administrator of this Mac: without the
    /// service, macOS would ask anyone else for an administrator's password.
    public static func acceptsUser(_ uid: uid_t, consoleUID: uid_t?,
                                   isAdministrator: (uid_t) -> Bool = HelperServiceIdentity.isAdministrator) -> Bool {
        uid >= 501 && consoleUID == uid && isAdministrator(uid)
    }

    /// A member of the admin group (gid 80), as the system's membership
    /// service answers it, so nested groups and directory accounts count.
    /// Any failure of the lookup answers no.
    public static func isAdministrator(_ uid: uid_t) -> Bool {
        var user = [UInt8](repeating: 0, count: 16), group = [UInt8](repeating: 0, count: 16)
        guard mbr_uid_to_uuid(uid, &user) == 0, mbr_gid_to_uuid(80, &group) == 0 else { return false }
        var member: Int32 = 0
        return mbr_check_membership(&user, &group, &member) == 0 && member != 0
    }

    public static func acceptsRequest(_ argument: String, uid: uid_t) -> Bool {
        guard argument.utf8.count <= 1_048_576, let data = Data(base64Encoded: argument),
              let envelope = try? JSONDecoder().decode(PrivilegedEnvelope.self, from: data),
              envelope.version == PrivilegedTool.version else { return false }
        if case .applicationTrash(let request, _) = envelope.request { return request.uid == uid }
        return true
    }

    /// Whether `argument` names a version other than this tool's. Only the
    /// version is read, since a newer request may not decode here at all;
    /// anything that doesn't read, or names no version, answers no.
    public static func isFromAnotherVersion(_ argument: String) -> Bool {
        struct Versioned: Decodable { let version: String }
        guard argument.utf8.count <= 1_048_576, let data = Data(base64Encoded: argument),
              let envelope = try? JSONDecoder().decode(Versioned.self, from: data) else { return false }
        return envelope.version != PrivilegedTool.version
    }
}
#endif
