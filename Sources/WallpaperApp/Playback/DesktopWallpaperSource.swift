import AppKit
import ScreenCaptureKit
import WallpaperCore

/// Owns only committed wallpaper windows, never the temporary desktop preview layer.
@MainActor
final class DesktopWallpaperSource {
    private struct Record {
        let window: DesktopWindow
        var target: SystemWallpaperTarget?
    }
    private let captureImage: (NSWindow) async throws -> CGImage
    private var records: [String: Record] = [:]
    private var activeDisplays: [String: DesktopDisplayGeometry] = [:]
    private var captures: [ObjectIdentifier: [UUID: Task<CGImage, Error>]] = [:]
    var onChange: (([SystemWallpaperTarget]) -> Void)?

    init(capture: @escaping (NSWindow) async throws -> CGImage = { try await WallpaperSnapshot.capture(window: $0) }) {
        captureImage = capture
    }

    var targets: [SystemWallpaperTarget] {
        records.values.compactMap(\.target).filter(isCurrent).sorted { $0.displayID < $1.displayID }
    }

    func updateActiveDisplays(_ displays: [String: DesktopDisplayGeometry]) -> Set<String> {
        guard displays != activeDisplays else { return [] }
        let invalidated = Set(activeDisplays.keys.filter { activeDisplays[$0] != displays[$0] })
        for id in invalidated { records[id]?.target = nil }
        activeDisplays = displays
        // Revoke before playback reconciliation waits for other screens to finish transitioning.
        // Keep windows and captures owned until retire can wait for the real release barrier.
        onChange?(targets)
        return invalidated
    }

    func commit(window: DesktopWindow, displayID: String, item: MediaItem, fit: ContentFit,
                sourceVersion: Result<String, WallpaperError>) throws {
        guard activeDisplays[displayID] == window.displayGeometry else { return }
        guard let revision = window.committedWallpaperID else {
            throw WallpaperError("正式壁纸尚未完成显示，无法同步系统底图。")
        }
        let size = try pixelSize(of: window)
        let target = SystemWallpaperTarget(displayID: displayID, revision: revision,
            content: SystemWallpaperContent(item: item, fit: fit, width: size.width, height: size.height),
            sourceVersion: sourceVersion)
        records[displayID] = Record(window: window, target: target)
        onChange?(targets)
    }

    func isCurrent(_ target: SystemWallpaperTarget) -> Bool {
        guard let record = records[target.displayID], record.target == target else { return false }
        return activeDisplays[target.displayID] == record.window.displayGeometry
            && record.window.committedWallpaperID == target.revision
    }

    func capture(_ target: SystemWallpaperTarget) async throws -> CGImage {
        try Task.checkCancellation()
        guard isCurrent(target), let record = records[target.displayID] else { throw CancellationError() }
        let window = record.window
        let windowID = ObjectIdentifier(window)
        let requestID = UUID()
        // The OS capture must really return before retirement may release this window's surfaces.
        let operation = Task { @MainActor in
            guard self.isCurrent(target) else { throw CancellationError() }
            window.restoreDisplayGeometry()
            try window.validateSystemWallpaperFrame()
            return try await self.captureImage(window)
        }
        captures[windowID, default: [:]][requestID] = operation
        defer {
            captures[windowID]?.removeValue(forKey: requestID)
            if captures[windowID]?.isEmpty == true { captures.removeValue(forKey: windowID) }
        }
        let image: CGImage
        do { image = try await operation.value }
        catch let error as SCStreamError where error.code == .internalError {
            throw WallpaperError("macOS 无法截取壁纸窗口，请返回目标显示器的桌面后重试同步。",
                                 diagnostic: String(describing: error as NSError))
        }
        try Task.checkCancellation()
        guard isCurrent(target) else { throw CancellationError() }
        try window.validateSystemWallpaperFrame()
        return image
    }

    func retire(displayID: String) -> Task<Void, Never>? {
        guard let record = records.removeValue(forKey: displayID) else { return nil }
        onChange?(targets)
        let pending = Array(captures[ObjectIdentifier(record.window)]?.values ?? [:].values)
        guard !pending.isEmpty else { return nil }
        return Task { @MainActor in
            // Capture callers report errors; this barrier only owns the source's release order.
            for operation in pending { _ = await operation.result }
        }
    }

    private func pixelSize(of window: DesktopWindow) throws -> (width: Int, height: Int) {
        let size = window.displayGeometry.pixelSize
        guard let width = Int(exactly: size.width), width > 0,
              let height = Int(exactly: size.height), height > 0 else {
            throw WallpaperError("系统底图显示器尺寸无效。")
        }
        return (width, height)
    }
}
