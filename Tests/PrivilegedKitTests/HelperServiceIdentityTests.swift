#if !APPSTORE
import Foundation
import Security
import StorageKit
import Testing

@testable import PrivilegedKit

@Suite struct HelperServiceIdentityTests {
    @Test func requirementsUseExactIdentifiersAndRejectUnsignedOrDebugPeers() throws {
        let identity = try #require(HelperServiceIdentity(appID: "com.example.Cleaner", teamID: "AB12CD34EF"))
        #expect(identity.serviceID == "com.example.Cleaner.helper")
        #expect(identity.plistName == "com.example.Cleaner.helper.plist")
        for helper in [true, false] {
            let text = identity.requirement(helper: helper)
            #expect(text.contains("anchor apple generic"))
            #expect(text.contains("certificate leaf[subject.OU] = \"AB12CD34EF\""))
            #expect(text.contains("!entitlement[\"com.apple.security.get-task-allow\"] exists"))
            var requirement: SecRequirement?
            #expect(SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess)
            #expect(requirement != nil)
        }
    }

    /// An older copy of the app isn't served by a newer service; the tool
    /// itself, a bare program, is never asked for a build.
    @Test func theAppMustBeAtLeastTheBuildThatCarriesTheService() throws {
        var identity = try #require(HelperServiceIdentity(appID: "com.example.Cleaner", teamID: "AB12CD34EF"))
        #expect(!identity.requirement(helper: false).contains("CFBundleVersion"))
        identity.minimumAppBuild = HelperServiceIdentity.build("49.2")
        let app = identity.requirement(helper: false)
        #expect(app.hasSuffix(" and info[CFBundleVersion] >= \"49.2\""))
        #expect(!identity.requirement(helper: true).contains("CFBundleVersion"))
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(app as CFString, [], &requirement) == errSecSuccess && requirement != nil)
        // Only digits in dotted groups name a build: nothing else reaches the requirement.
        for text in ["", "49\" or true", "49.a", "49..2", ".49", "49.", "4 9", String(repeating: "9", count: 33)] {
            #expect(HelperServiceIdentity.build(text) == nil, "\(text)")
        }
        #expect(HelperServiceIdentity.build(nil) == nil && HelperServiceIdentity.build("49") == "49")
    }

    @Test func identityValuesCannotInjectARequirement() {
        for id in ["", "com.example.\" or true", "com.example/Other", "com.example\nOther"] {
            #expect(HelperServiceIdentity(appID: id, teamID: "AB12CD34EF") == nil)
        }
        for team in ["", "AB12CD34EF\"", "ab12cd34ef", "SHORT"] {
            #expect(HelperServiceIdentity(appID: "com.example.Cleaner", teamID: team) == nil)
        }
    }

    /// Without the service macOS would ask anyone but an administrator for an
    /// administrator's password, so only an administrator at the console is served.
    @Test func onlyTheActiveNonSystemAdministratorIsAccepted() {
        let administrator: (uid_t) -> Bool = { _ in true }
        #expect(HelperServiceIdentity.acceptsUser(501, consoleUID: 501, isAdministrator: administrator))
        #expect(!HelperServiceIdentity.acceptsUser(501, consoleUID: 501, isAdministrator: { _ in false }))
        #expect(!HelperServiceIdentity.acceptsUser(501, consoleUID: 502, isAdministrator: administrator))
        #expect(!HelperServiceIdentity.acceptsUser(500, consoleUID: 500, isAdministrator: administrator))
        #expect(!HelperServiceIdentity.acceptsUser(0, consoleUID: 0, isAdministrator: administrator))
        #expect(!HelperServiceIdentity.acceptsUser(501, consoleUID: nil, isAdministrator: administrator))
        // The membership is asked for the connecting user, not someone else.
        #expect(HelperServiceIdentity.acceptsUser(502, consoleUID: 502, isAdministrator: { $0 == 502 }))
        #expect(!HelperServiceIdentity.acceptsUser(501, consoleUID: 501, isAdministrator: { $0 == 502 }))
    }

    @Test func aUserWithNoAccountIsNoAdministrator() {
        #expect(!HelperServiceIdentity.isAdministrator(2_000_000_123))
    }

    /// A request from an updated app lets an old service end, so launchd starts
    /// the bundled copy; anything unreadable keeps the plain refusal.
    @Test func onlyARequestNamingAnotherVersionIsFromAnotherVersion() {
        func encoded(_ json: String) -> String { Data(json.utf8).base64EncodedString() }
        let current = PrivilegedTool.argument(for: .init(request: .removeSystem(paths: [], keep: [])))
        #expect(!HelperServiceIdentity.isFromAnotherVersion(current))
        let old = PrivilegedTool.argument(for: .init(version: "0", request: .removeSystem(paths: [], keep: [])))
        #expect(HelperServiceIdentity.isFromAnotherVersion(old))
        let newer = encoded(#"{"version":"999","request":{"somethingNew":{"detail":1}}}"#)
        #expect(!HelperServiceIdentity.acceptsRequest(newer, uid: 501))
        #expect(HelperServiceIdentity.isFromAnotherVersion(newer))
        #expect(!HelperServiceIdentity.isFromAnotherVersion("garbage"))
        #expect(!HelperServiceIdentity.isFromAnotherVersion(String(repeating: "A", count: 1_048_577)))
        let oversized = encoded(#"{"version":"0","pad":""# + String(repeating: "A", count: 1_048_576) + #""}"#)
        #expect(!HelperServiceIdentity.isFromAnotherVersion(oversized))
        #expect(!HelperServiceIdentity.isFromAnotherVersion(encoded(#"{"request":{}}"#)))
        #expect(!HelperServiceIdentity.isFromAnotherVersion(encoded(#"{"version":999}"#)))
    }

    @Test func appMovesAreBoundToTheAuthenticatedUser() {
        let identity = Trasher.Identity(type: 0, device: 0, inode: 0)
        let request = ApplicationTrash.Request(path: "/Applications/Synthetic.app", bundleID: "com.example.Synthetic",
            identity: identity, parentIdentity: identity, uid: 501, trashName: "Synthetic.app")
        for restoring in [true, false] {
            let argument = PrivilegedTool.argument(for: .init(request: .applicationTrash(request, restoring: restoring)))
            #expect(HelperServiceIdentity.acceptsRequest(argument, uid: 501))
            #expect(!HelperServiceIdentity.acceptsRequest(argument, uid: 502))
        }
    }

    @Test func malformedOversizedAndOldRequestsAreRefusedBeforeExecution() {
        #expect(!HelperServiceIdentity.acceptsRequest("garbage", uid: 501))
        #expect(!HelperServiceIdentity.acceptsRequest(String(repeating: "A", count: 1_048_577), uid: 501))
        let old = PrivilegedTool.argument(for: .init(version: "0", request: .removeSystem(paths: [], keep: [])))
        #expect(!HelperServiceIdentity.acceptsRequest(old, uid: 501))
        let current = PrivilegedTool.argument(for: .init(request: .removeSystem(paths: [], keep: [])))
        #expect(HelperServiceIdentity.acceptsRequest(current, uid: 501))
    }
}
#endif
