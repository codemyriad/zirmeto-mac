// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import Testing
@testable import ZirmetoLibrary

struct LibraryLocationTests {
    @Test func regrantRepairsOnlyTheChosenBookmark() throws {
        let fixture = try Fixture(), config = fixture.root.appendingPathComponent("location.json")
        let primary = fixture.root.appendingPathComponent("Current"), old = fixture.root.appendingPathComponent("Old")
        for root in [primary,old] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false) }
        let broken = Data("invalid bookmark".utf8)
        let saved = LibraryLocation(primary:primary,previous:[old],bookmarks:[primary.path:broken,old.path:broken],
            pendingMoves:[LibraryPendingMove(source:old,folderName:"Recording-00000000-0000-4000-8000-000000000001")])
        try saved.write(file:config)
        let loaded = try LibraryLocation.read(file:config)
        #expect(throws:(any Error).self) { _ = try LibraryAccess(loaded,tolerateMissingPrevious:true) }
        let repaired = try #require(try loaded.regranting(primary,primaryUnavailable:true) { Data("fresh:\($0.lastPathComponent)".utf8) })
        try repaired.write(file:config)
        let restored = try LibraryLocation.read(file:config)
        #expect(restored.previousPaths == saved.previousPaths)
        #expect(restored.pendingMoves == saved.pendingMoves)
        #expect(restored.bookmarks[primary.path] == Data("fresh:Current".utf8))
        #expect(restored.bookmarks[old.path] == broken)
        var accessible = restored; accessible.bookmarks.removeValue(forKey:primary.path)
        let lease = try LibraryAccess(accessible,tolerateMissingPrevious:true)
        #expect(lease.roots[0].path == LibraryLocation.canonical(primary).path)
        #expect(lease.unresolvedPreviousPaths == [old.path])
        let both = try #require(try restored.regranting(old,primaryUnavailable:false) { Data("fresh:\($0.lastPathComponent)".utf8) })
        #expect(both.bookmarks[primary.path] == restored.bookmarks[primary.path])
        #expect(both.bookmarks[old.path] == Data("fresh:Old".utf8))
        #expect(both.pendingMoves == saved.pendingMoves)
        var bothAccessible = both; bothAccessible.bookmarks = [:]
        #expect(try LibraryAccess(bothAccessible).unresolvedPreviousPaths.isEmpty)
    }

    @Test func recordingAccessRejectsMissingRelocatedRootWithoutRecreatingIt() throws {
        let fixture = try Fixture(), config = fixture.root.appendingPathComponent("AppData/location.json")
        let destination = fixture.root.appendingPathComponent("Offline/Library")
        try LibraryLocation(primary:destination).write(file:config)
        #expect(throws:(any Error).self) { try LibraryRouting.withRecordingAccess(file:config,defaultRoot:fixture.root) { _,_ in Issue.record("Missing destination must not be admitted") } }
        #expect(!FileManager.default.fileExists(atPath:destination.deletingLastPathComponent().path))
    }
    @Test func recordingAccessFollowsRenamedBookmarkAndFailsDuringMovePublication() throws {
        let fixture = try Fixture(), config = fixture.root.appendingPathComponent("AppData/location.json")
        let old = fixture.root.appendingPathComponent("Old"), moved = fixture.root.appendingPathComponent("Renamed")
        try FileManager.default.createDirectory(at:old,withIntermediateDirectories:false)
        let bookmark = try old.bookmarkData(options:.withSecurityScope,includingResourceValuesForKeys:nil,relativeTo:nil)
        try LibraryLocation(primary:old,bookmarks:[old.path:bookmark]).write(file:config)
        try FileManager.default.moveItem(at:old,to:moved)
        try LibraryRouting.withRecordingAccess(file:config,defaultRoot:fixture.root) { destination,lease in
            #expect(destination.resolvingSymlinksInPath().path == moved.resolvingSymlinksInPath().path)
            #expect(lease.roots.first == destination)
            #expect(!FileManager.default.fileExists(atPath:old.path))
        }
        _ = try LibraryRouting.withLock(file:config,exclusive:true) {
            #expect(throws:(any Error).self) { try LibraryRouting.withRecordingAccess(file:config,defaultRoot:fixture.root) { _,_ in Issue.record("Move publication must block creation") } }
        }
    }
    @Test func firstRunRecordingAccessAllowsOnlyTheUnconfiguredDefaultToBeCreated() throws {
        let fixture = try Fixture(), config = fixture.root.appendingPathComponent("AppData/location.json")
        let first = fixture.root.appendingPathComponent("NewDefault")
        try LibraryRouting.withRecordingAccess(file:config,defaultRoot:first) { destination,_ in
            #expect(destination.resolvingSymlinksInPath().path == first.resolvingSymlinksInPath().path)
            #expect(!FileManager.default.fileExists(atPath:destination.path))
        }
        #expect(!FileManager.default.fileExists(atPath:first.path))
    }
    @Test func appAndHostReadTheSamePrivateLocationAndRetainFailedRoots() throws {
        let fixture = try Fixture(), config = fixture.root.appendingPathComponent("AppData/location.json")
        let original = try LibraryLocation.read(file:config,defaultRoot:fixture.root)
        #expect(original.primary.path == fixture.root.path && !FileManager.default.fileExists(atPath:config.path))
        let chosen = fixture.root.appendingPathComponent("Elsewhere")
        let updated = LibraryLocation(primary:chosen,previous:[fixture.root,fixture.root],bookmarks:[:])
        try updated.write(file:config)
        #expect(try LibraryLocation.read(file:config) == updated)
        #expect(updated.previousPaths == [fixture.root.path])
        var info = stat(); #expect(lstat(config.path,&info) == 0 && info.st_mode & 0o777 == 0o600)
        let access = try LibraryAccess(updated)
        #expect(access.roots.map { $0.resolvingSymlinksInPath().path } == [chosen,fixture.root].map { $0.resolvingSymlinksInPath().path })
        // A broken pointer must fail closed, never silently create a second
        // Library under the old default path.
        try Data("broken".utf8).write(to:config)
        #expect(throws:(any Error).self) { try LibraryLocation.read(file:config,defaultRoot:fixture.root) }
    }
    @Test func pendingAndFailedMovesSurviveRelaunchWithoutConfusingRetrySelection() throws {
        let fixture = try Fixture(), config = fixture.root.appendingPathComponent("AppData/location.json")
        let old = fixture.root.appendingPathComponent("Old"), new = fixture.root.appendingPathComponent("New")
        let pending = LibraryPendingMove(source:old,folderName:"Recording-00000000-0000-4000-8000-000000000001")
        let failed = LibraryPendingMove(source:old,folderName:"Received-00000000-0000-4000-8000-000000000002",phase:.failed)
        let value = LibraryLocation(primary:new,previous:[old],pendingMoves:[pending,failed])
        try value.write(file:config)
        let reloaded = try LibraryLocation.read(file:config)
        #expect(reloaded.pendingMoves.filter { $0.phase == .pending } == [pending])
        #expect(reloaded.pendingMoves.filter { $0.phase == .failed } == [failed])
        var bad = value; bad.pendingMoves.append(pending)
        #expect(throws:(any Error).self) { try bad.write(file:config) }
        bad = value; bad.pendingMoves = [.init(source:old,folderName:"../escape")]
        #expect(throws:(any Error).self) { try bad.write(file:config) }
        var legacy = try JSONSerialization.jsonObject(with:JSONEncoder().encode(value)) as! [String:Any]
        legacy.removeValue(forKey:"pendingMoves")
        try JSONSerialization.data(withJSONObject:legacy).write(to:config)
        #expect(try LibraryLocation.read(file:config).pendingMoves.isEmpty)
    }
    @Test func startReadsTheDestinationAtCreationAndRoutingDoesNotLockExistingCaptures() throws {
        let fixture = try Fixture(), config = fixture.root.appendingPathComponent("AppData/location.json")
        let first = fixture.root.appendingPathComponent("First"), second = fixture.root.appendingPathComponent("Second")
        try FileManager.default.createDirectory(at:first,withIntermediateDirectories:true)
        try FileManager.default.createDirectory(at:second,withIntermediateDirectories:true)
        try LibraryLocation(primary:first).write(file:config)
        try LibraryRouting.withLock(file:config,exclusive:true) {
            try LibraryLocation(primary:second).write(file:config)
            #expect(throws:(any Error).self) { try LibraryRouting.withLock(file:config,exclusive:false,wait:false) {} }
        }
        let destination = try LibraryRouting.withLock(file:config,exclusive:false) { try LibraryRouting.recordingDestination(file:config) }
        #expect(destination.resolvingSymlinksInPath() == second.resolvingSymlinksInPath())
        // A GUI bookmark is deliberately not resolved by an unsandboxed host.
        try LibraryLocation(primary:second,bookmarks:[second.path:Data("not a host bookmark".utf8)]).write(file:config)
        #expect(try LibraryRouting.recordingDestination(file:config).resolvingSymlinksInPath() == second.resolvingSymlinksInPath())
    }
    @Test func mergedSnapshotsPreferThePublishedCopyWithoutDuplicateFolderKeys() throws {
        let fixture = try Fixture(), other = fixture.root.appendingPathComponent("../Moved-" + UUID().uuidString).standardizedFileURL
        defer { try? FileManager.default.removeItem(at:other) }
        let old = try LibraryScanner(root:fixture.root).scan()
        _ = try LibraryMove.meetings(from:fixture.root,to:other)
        let current = try LibraryScanner(root:other).scan()
        let result = LibraryScan.merging([current,old])
        #expect(result.meetings.count == 1)
        #expect(result.meetings.first?.folder.deletingLastPathComponent().resolvingSymlinksInPath().path == other.resolvingSymlinksInPath().path)
        #expect(result.meetings.first?.id == old.meetings.first?.id)
    }
    @Test func locationSymlinkAndUnsupportedVersionsAreNotFollowed() throws {
        let fixture = try Fixture(), config = fixture.root.appendingPathComponent("location.json")
        let target = fixture.root.appendingPathComponent("target")
        try Data("keep".utf8).write(to:target)
        try FileManager.default.createSymbolicLink(at:config,withDestinationURL:target)
        #expect(throws:(any Error).self) { try LibraryLocation.read(file:config) }
        try LibraryLocation(primary:fixture.root).write(file:config)
        #expect(try Data(contentsOf:target) == Data("keep".utf8))
        var json = try JSONSerialization.jsonObject(with:Data(contentsOf:config)) as! [String:Any]
        json["version"] = 2; try JSONSerialization.data(withJSONObject:json).write(to:config)
        #expect(throws:(any Error).self) { try LibraryLocation.read(file:config) }
    }
    @Test func aFailedMoveCollisionKeepsBothMeetingsVisibleWithoutChangingTheirUUIDs() throws {
        let fixture = try Fixture(), other = fixture.root.appendingPathComponent("../Collision-" + UUID().uuidString).standardizedFileURL
        defer { try? FileManager.default.removeItem(at:other) }
        try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:fixture.folder,to:other.appendingPathComponent(fixture.folder.lastPathComponent))
        let report = try LibraryMove.meetings(from:fixture.root,to:other)
        #expect(report.failed == [fixture.folder.lastPathComponent])
        let current = try LibraryScanner(root:other).scan(), old = try LibraryScanner(root:fixture.root).scan()
        let combined = LibraryScan.merging([current,old],retaining:[LibraryLocation.canonical(fixture.folder)])
        #expect(combined.meetings.count == 2)
        #expect(Set(combined.meetings.map(\.libraryKey)).count == 2)
        #expect(Set(combined.meetings.map(\.id)).count == 1)
        #expect(Set(combined.meetings.map { $0.folder.deletingLastPathComponent().path }).count == 2)
    }
    @Test func refreshPlanSkipsUnrelatedPreviousRootsAndResolvesSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RefreshPlan-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let realPrimary = root.appendingPathComponent("real-primary")
        let linkPrimary = root.appendingPathComponent("link-primary")
        let stalledNetworkPrevious = root.appendingPathComponent("stalled-network-previous")
        let meeting = linkPrimary.appendingPathComponent("Recording-00000000-0000-0000-0000-000000000001")
        try FileManager.default.createDirectory(at: realPrimary, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkPrimary, withDestinationURL: realPrimary)
        try FileManager.default.createDirectory(at: meeting, withIntermediateDirectories: true)

        var canonicalized: [URL] = []
        let canonicalize: (URL) -> URL = { url in
            canonicalized.append(url)
            return LibraryLocation.canonical(url)
        }

        // Full refresh selects all roots without resolving any path via realpath.
        let full = LibraryRefreshPlan.selectTargets(
            target: realPrimary,
            primaryRoot: realPrimary,
            roots: [realPrimary, stalledNetworkPrevious],
            canonicalize: canonicalize
        )
        #expect(full == [
            LibraryRefreshTarget(root: realPrimary, affected: nil),
            LibraryRefreshTarget(root: stalledNetworkPrevious, affected: nil),
        ])
        #expect(canonicalized.isEmpty)

        // Targeted refresh of a symlinked local meeting resolves to primaryRoot and never touches stalledNetworkPrevious.
        let targeted = LibraryRefreshPlan.selectTargets(
            target: meeting,
            primaryRoot: realPrimary,
            roots: [realPrimary, stalledNetworkPrevious],
            canonicalize: canonicalize
        )
        #expect(targeted == [
            LibraryRefreshTarget(root: realPrimary, affected: realPrimary.appendingPathComponent(meeting.lastPathComponent)),
        ])
        #expect(!canonicalized.contains(stalledNetworkPrevious))

        // Targeted refresh of a meeting under a previous root selects that previous root.
        let prevMeeting = stalledNetworkPrevious.appendingPathComponent("Recording-00000000-0000-0000-0000-000000000002")
        let previousTargeted = LibraryRefreshPlan.selectTargets(
            target: prevMeeting,
            primaryRoot: realPrimary,
            roots: [realPrimary, stalledNetworkPrevious]
        )
        #expect(previousTargeted == [
            LibraryRefreshTarget(root: stalledNetworkPrevious, affected: prevMeeting),
        ])
    }
}

extension LibraryLocationTests {
    @Test func desktopDefaultsAndSavedOverride() throws {
        let fixture = try Fixture(), home = fixture.root
        let old = home.appendingPathComponent("Music/Cassini",isDirectory:true)
        let new = home.appendingPathComponent("Music/Zirmeto",isDirectory:true)
        let config = home.appendingPathComponent("pointer")
        func read() throws -> LibraryLocation {
            try LibraryLocation.read(file:config,defaultRoot:LibraryLocation.preferredRoot(home:home))
        }
        #expect(try read().primary == new)
        try FileManager.default.createDirectory(at:new,withIntermediateDirectories:true)
        #expect(try read().primary == new)
        try FileManager.default.createDirectory(at:old,withIntermediateDirectories:true)
        #expect(try read().primary == old)
        #expect(try read().otherFolders(home:home) == [new])
        let offline = home.appendingPathComponent("offline",isDirectory:true)
        try LibraryLocation(primary:offline).write(file:config)
        #expect(try read().primary == offline)
        #expect(try read().otherFolders(home:home) == [old,new])
        try FileManager.default.removeItem(at:new)
        try FileManager.default.removeItem(at:config)
        #expect(try read().primary == old)
    }
}
