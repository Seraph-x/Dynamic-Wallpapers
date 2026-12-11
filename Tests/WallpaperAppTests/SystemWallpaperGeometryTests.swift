import AppKit
import ScreenCaptureKit
import WallpaperCore
import XCTest
@testable import WallpaperApp

@MainActor
final class SystemWallpaperGeometryTests: XCTestCase {
    private final class RearrangedScreen: NSScreen {
        let reportedFrame: CGRect
        let reportedScale: CGFloat
        init(frame: CGRect, scale: CGFloat) {
            reportedFrame = frame
            reportedScale = scale
            super.init()
        }
        override var frame: CGRect { reportedFrame }
        override var backingScaleFactor: CGFloat { reportedScale }
    }

    func testDisplayRearrangementRevokesPendingCaptureWhileAnotherScreenIsTransitioning() async throws {
        try await checkRearrangement(restoreOriginalPosition: false)
    }

    func testReturningToOriginalArrangementDuringTransitionRepublishesAValidTarget() async throws {
        try await checkRearrangement(restoreOriginalPosition: true)
    }

    private func checkRearrangement(restoreOriginalPosition: Bool) async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var screens = ["A": screen, "B": screen]
        let started = expectation(description: "capture started on A")
        var pending: CheckedContinuation<CGImage, Error>?
        let source = DesktopWallpaperSource(capture: { _ in
            try await withCheckedThrowingContinuation { pending = $0; started.fulfill() }
        })
        let fixture = try DesktopPreviewFixture(systemWallpaperSource: source, screenProvider: { screens })
        defer { fixture.close() }
        fixture.library.displays.append(DisplayBinding(id: "B", source: fixture.library.displays[0].source))
        try await fixture.displayOriginal()
        let target = try XCTUnwrap(source.targets.first { $0.displayID == "A" })
        let capture = Task { try await source.capture(target) }
        await fulfillment(of: [started], timeout: 2)
        let windowB = try XCTUnwrap(fixture.coordinator.wallpaperWindow(on: "B"))
        let outgoing = try XCTUnwrap(fixture.factory.records.first { $0.surface.view.window === windowB }?.surface)
        outgoing.holdClose = true
        fixture.library.displays[1].source = .media(fixture.candidate.id, audio: AudioSettings())
        fixture.coordinator.reconcile(fixture.library)
        await fulfillment(of: [outgoing.closeStarted], timeout: 2)

        let newFrame = screen.frame.offsetBy(dx: 30, dy: 0)
        screens["A"] = RearrangedScreen(frame: newFrame, scale: screen.backingScaleFactor)
        fixture.coordinator.reconcile(fixture.library)
        XCTAssertFalse(source.isCurrent(target))
        XCTAssertFalse(source.targets.contains { $0.displayID == "A" })
        if restoreOriginalPosition {
            screens["A"] = screen
            fixture.coordinator.reconcile(fixture.library)
            XCTAssertFalse(source.isCurrent(target))
        }
        try XCTUnwrap(pending).resume(returning: SystemWallpaperFiles.image())
        do { _ = try await capture.value; XCTFail("The previous display arrangement accepted a late capture") }
        catch { XCTAssertTrue(error is CancellationError) }
        outgoing.finishClose()
        try await fixture.wait { source.targets.contains { $0.displayID == "A" && $0.revision != target.revision } }
        XCTAssertEqual(fixture.coordinator.wallpaperWindow(on: "A")?.frame, screens["A"]?.frame)
    }

    func testPlaylistAdvanceCreatesTheNextRendererAtDisplaySizeAfterTiling() async throws {
        let fixture = try DesktopPreviewFixture()
        defer { fixture.close() }
        let playlist = Playlist(name: "Geometry", entries: [
            PlaylistEntry(mediaID: fixture.original.id), PlaylistEntry(mediaID: fixture.candidate.id)
        ], transition: 0)
        fixture.library.playlists = [playlist]
        fixture.library.displays[0].source = .playlist(playlist.id)
        try await fixture.displayOriginal()
        let window = try XCTUnwrap(fixture.coordinator.wallpaperWindow(on: "A"))
        let frame = fixture.screen.frame
        window.setFrame(CGRect(x: frame.midX, y: frame.minY, width: frame.width / 2, height: frame.height), display: true)
        fixture.coordinator.next()
        try await fixture.wait { fixture.commits.count == 2 }
        let next = try XCTUnwrap(fixture.factory.records.last)
        XCTAssertEqual(next.item.id, fixture.candidate.id)
        XCTAssertEqual(next.size, frame.size)
        XCTAssertEqual(window.frame, frame)
    }

    func testUnavailableCaptureKeepsSystemErrorDetailsAndExplainsRetry() async throws {
        let cause = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.internalError.rawValue)
        let source = DesktopWallpaperSource(capture: { _ in throw cause })
        let fixture = try DesktopPreviewFixture(systemWallpaperSource: source)
        defer { fixture.close() }
        try await fixture.displayOriginal()
        let target = try XCTUnwrap(source.targets.first)
        do {
            _ = try await source.capture(target)
            XCTFail("An unavailable window must fail capture")
        } catch {
            let failure = PresentedFailure(error, context: .systemWallpaper)
            XCTAssertEqual(failure.summary, "macOS 无法截取壁纸窗口，请返回目标显示器的桌面后重试同步。")
            XCTAssertTrue(try XCTUnwrap(failure.diagnostics).contains("\(cause.code)"))
        }
    }

    func testHalfWidthCommitReusesFullDisplayPoster() async throws {
        let files = try SystemWallpaperFiles()
        let source = DesktopWallpaperSource(capture: { _ in
            XCTFail("A full-display poster already exists for this wallpaper")
            throw WallpaperError("Unexpected capture")
        })
        let fixture = try DesktopPreviewFixture(systemWallpaperSource: source)
        let store = files.store
        var applied: URL?
        let sync = SystemWallpaperSync(store: store, capture: source.capture, isCurrent: source.isCurrent,
                                       apply: { url, _ in applied = url })
        source.onChange = { sync.updateTargets($0) }
        defer { sync.shutdown(); fixture.close() }
        addTeardownBlock { try files.remove() }
        fixture.library.media = [files.item]
        fixture.library.displays = [DisplayBinding(id: "A", source: .media(files.item.id, audio: AudioSettings()))]
        try await fixture.displayOriginal()
        let original = try XCTUnwrap(source.targets.first)
        let width = Int((fixture.screen.frame.width * fixture.screen.backingScaleFactor).rounded())
        let height = Int((fixture.screen.frame.height * fixture.screen.backingScaleFactor).rounded())
        let key = try await store.key(for: original.content)
        let poster = try await store.save(SystemWallpaperFiles.image(width: width, height: height), for: key)

        let window = try XCTUnwrap(fixture.coordinator.wallpaperWindow(on: "A"))
        let frame = fixture.screen.frame
        window.setFrame(CGRect(x: frame.midX, y: frame.minY, width: frame.width / 2, height: frame.height), display: true)
        try source.commit(window: window, displayID: "A", item: files.item, fit: original.content.fit,
                          sourceVersion: original.sourceVersion)
        sync.setEnabled(true)
        await sync.waitForPendingOperations()
        XCTAssertEqual(source.targets.first?.content.width, width)
        XCTAssertEqual(applied, poster)
        XCTAssertEqual(sync.states["A"], .synced(poster))
    }

    func testUncachedOffscreenWallpaperReturnsToItsDisplayBeforeRealCapture() async throws {
        let existing = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let fixture = try SystemWallpaperAppFixture(bound: true)
        addTeardownBlock { @MainActor in try await fixture.close() }
        try await fixture.wait { fixture.model.statuses.values.contains { $0.hasPrefix("正在播放") } }
        let window = try XCTUnwrap(NSApplication.shared.windows.compactMap { $0 as? DesktopWindow }
            .first { !existing.contains(ObjectIdentifier($0)) })
        let frame = fixture.screen.frame
        let right = try XCTUnwrap(NSScreen.screens.map { $0.frame.maxX }.max())
        window.setFrameOrigin(CGPoint(x: right + frame.width, y: frame.minY))
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(window.frame) })

        XCTAssertTrue(fixture.model.setSystemWallpaperSyncEnabled(true))
        let url = try await fixture.syncedImage()
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(image.pixelsWide, Int((frame.width * fixture.screen.backingScaleFactor).rounded()))
        XCTAssertEqual(image.pixelsHigh, Int((frame.height * fixture.screen.backingScaleFactor).rounded()))
        XCTAssertGreaterThan(try image.sRGBColor(atX: image.pixelsWide / 2, y: image.pixelsHigh / 2).redComponent, 0.9)
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenDisallowsTiling))
    }
}
