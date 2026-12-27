import AVFoundation
import AppKit
import Observation
import AppCore

/// One saved capture: a folder with the original media, metadata and editor state.
/// One way to show a clip saved from several displays: a single display, or all of them side by side.
struct ScreenVariant: Codable, Equatable, Identifiable {
    /// "display-<id>" for one display, "all" for side by side.
    var id: String
    var name: String
    /// File in the capture folder. For "all" it is built the first time it is picked.
    var file: String
    /// Clicks and keys placed for this picture.
    var events: [InputEvent]
    /// The display with the menu bar; its clip carries the sound and sets the height of "all".
    var isMain: Bool

    static let allID = "all"
}

struct Capture: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case screenshot
        case video
    }

    var id: UUID
    var kind: Kind
    var createdAt: Date
    var environment: EnvironmentSnapshot
    var duration: Double
    var events: [InputEvent]
    /// Clips saved from several displays: every display on its own, plus all side by side.
    /// `original.mp4` is always the selected one.
    var screens: [ScreenVariant]? = nil
    var selectedScreen: String? = nil

    var folder: URL {
        return AppPaths.captures.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    var mediaURL: URL {
        return folder.appendingPathComponent(kind == .screenshot ? "original.png" : "original.mp4")
    }

    var thumbnailURL: URL {
        return folder.appendingPathComponent("thumbnail.jpg")
    }

    /// The macOS crash report, for clips saved automatically after a crash.
    var crashReportURL: URL {
        return folder.appendingPathComponent("crash-report.ips")
    }

    /// The app's unified log for the clip's time span.
    var systemLogURL: URL {
        return folder.appendingPathComponent("system.log")
    }

    /// Editor state (annotations or video edits) as JSON.
    var projectURL: URL {
        return folder.appendingPathComponent("project.json")
    }

    var title: String {
        if !environment.appName.isEmpty { return environment.appName }
        if kind == .screenshot {
            return L("capture.title.screenshot")
        }
        return L("capture.title.clip")
    }

    var searchText: String {
        return [environment.appName, environment.url, environment.appBundleId, kind.rawValue].joined(separator: " ").lowercased()
    }
}

@MainActor
@Observable
final class CaptureStore {
    static let shared = CaptureStore()

    private(set) var captures: [Capture] = []
    /// Not observed: filling it while a view draws must not redraw the other thumbnails. The limit
    /// keeps a long history from holding every decoded thumbnail until quit.
    @ObservationIgnored private let thumbnailCache: NSCache<NSUUID, NSImage> = {
        let cache = NSCache<NSUUID, NSImage>()
        cache.countLimit = 300
        return cache
    }()
    /// Goes up when a thumbnail file changed, so the views showing thumbnails draw again.
    private(set) var thumbnailVersion = 0
    /// Captures whose system log was written after they were added (it takes a few seconds), so an
    /// editor already open shows its "System log" button.
    private(set) var systemLogsSaved: Set<UUID> = []

    func systemLogSaved(for id: UUID) {
        systemLogsSaved.insert(id)
    }

    /// Whether the capture has a system log; views that call it update when a late one arrives.
    func hasSystemLog(_ capture: Capture) -> Bool {
        _ = systemLogsSaved.contains(capture.id)
        return FileManager.default.fileExists(atPath: capture.systemLogURL.path)
    }

    /// Where the capture folders live; a temporary folder in self-tests.
    private let folder: URL

    init(folder: URL = AppPaths.captures) {
        self.folder = folder
        load()
    }

    func load() {
        var loaded: [Capture] = []
        let folders = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for captureFolder in folders {
            let metadata = captureFolder.appendingPathComponent("capture.json")
            // A folder without capture.json is not a capture (a leftover); a broken file is logged.
            if !FileManager.default.fileExists(atPath: metadata.path) { continue }
            do {
                let data = try Data(contentsOf: metadata)
                loaded.append(try decoder.decode(Capture.self, from: data))
            } catch {
                Log.error("captures: could not read \(metadata.path): \(error)")
            }
        }
        loaded.sort { first, second in first.createdAt > second.createdAt }
        captures = loaded
    }

    /// Moves a media file into the store and writes metadata plus a thumbnail.
    func add(kind: Capture.Kind, mediaFile: URL, environment: EnvironmentSnapshot, events: [InputEvent] = [], duration: Double = 0) throws -> Capture {
        let capture = Capture(id: UUID(), kind: kind, createdAt: Date(), environment: environment, duration: duration, events: events)
        let files = FileManager.default
        do {
            try files.createDirectory(at: capture.folder, withIntermediateDirectories: true)
            try files.moveItem(at: mediaFile, to: capture.mediaURL)
            try save(capture)
        } catch {
            // A folder without its metadata never shows up in the list, it only takes space.
            try? files.moveItem(at: capture.mediaURL, to: mediaFile)
            if files.fileExists(atPath: mediaFile.path) {
                try? files.removeItem(at: capture.folder)
            }
            throw error
        }
        makeThumbnail(for: capture)
        captures.insert(capture, at: 0)
        return capture
    }

    /// Saves changed metadata and puts it in the list.
    func replace(_ capture: Capture) throws {
        try save(capture)
        for index in captures.indices where captures[index].id == capture.id {
            captures[index] = capture
        }
    }

    /// Shows the clip or screenshot from another display, or from all of them side by side (for clips
    /// built once, ~1 s per 10 s of video). Clip edits stay: every picture has the same timeline.
    /// Screenshot marks belong to each picture and come back when you switch back.
    /// True when both paths are names of one file on disk (hard links): same volume, same file number.
    static func isSameFile(_ first: URL, _ second: URL) -> Bool {
        let files = FileManager.default
        guard let firstAttributes = try? files.attributesOfItem(atPath: first.path),
              let secondAttributes = try? files.attributesOfItem(atPath: second.path) else { return false }
        guard let firstNumber = firstAttributes[.systemFileNumber] as? Int,
              let secondNumber = secondAttributes[.systemFileNumber] as? Int,
              let firstVolume = firstAttributes[.systemNumber] as? Int,
              let secondVolume = secondAttributes[.systemNumber] as? Int else { return false }
        return firstNumber == secondNumber && firstVolume == secondVolume
    }

    func selectScreen(_ id: String, of capture: Capture, framesPerSecond: Int) async throws -> Capture {
        guard let screens = capture.screens, let variant = screens.first(where: { item in item.id == id }) else { return capture }
        let files = FileManager.default
        let file = capture.folder.appendingPathComponent(variant.file)
        // 1. Make sure the picture exists before anything is touched.
        if !files.fileExists(atPath: file.path) && variant.id == ScreenVariant.allID {
            if capture.kind == .screenshot {
                // Picked before the background build finished.
                await Task.detached(priority: .userInitiated) {
                    CaptureStore.buildSideBySideScreenshot(capture)
                }.value
            } else {
                var parts: [URL] = []
                var mainIndex = 0
                for item in screens where item.id != ScreenVariant.allID {
                    if item.isMain {
                        mainIndex = parts.count
                    }
                    parts.append(capture.folder.appendingPathComponent(item.file))
                }
                let temporary = AppPaths.temporary.appendingPathComponent("all-\(UUID().uuidString).mp4")
                try await ClipComposer.sideBySide(files: parts, mainIndex: mainIndex, framesPerSecond: framesPerSecond, to: temporary)
                try files.moveItem(at: temporary, to: file)
            }
        }
        guard files.fileExists(atPath: file.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: file.path])
        }

        // 2. original.* becomes a second name for the chosen file. It is swapped in one step, so a
        // failure leaves the old picture in place.
        // Already showing this display (original.* is another name of the same file): nothing to swap.
        // Swapping a file with itself made FileManager fail with "Invalid argument".
        if !CaptureStore.isSameFile(file, capture.mediaURL) {
            let staged = capture.folder.appendingPathComponent("staged-\(UUID().uuidString).\(capture.mediaURL.pathExtension)")
            do {
                try files.linkItem(at: file, to: staged)
            } catch {
                try files.copyItem(at: file, to: staged)
            }
            // rename() puts the new name in place in one step and replaces the old one.
            if rename(staged.path, capture.mediaURL.path) != 0 {
                let code = errno
                try? files.removeItem(at: staged)
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: capture.mediaURL.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)])
            }
            // Gone after the rename; left behind only if both names were already one file.
            try? files.removeItem(at: staged)
        }

        // 3. Only now the marks follow: they are drawn on a picture, so every display keeps its
        // own. The current ones are parked under the display's name, the chosen one's come back.
        if capture.kind == .screenshot {
            let combined = capture.folder.appendingPathComponent("base.png")
            if let current = capture.selectedScreen {
                parkFile(capture.projectURL, as: capture.folder.appendingPathComponent("edit-\(current).json"))
                parkFile(combined, as: capture.folder.appendingPathComponent("base-\(current).png"))
            }
            parkFile(capture.folder.appendingPathComponent("edit-\(id).json"), as: capture.projectURL)
            parkFile(capture.folder.appendingPathComponent("base-\(id).png"), as: combined)
        }
        var updated = capture
        updated.selectedScreen = id
        updated.events = variant.events
        if capture.kind == .video {
            let duration = try? await AVURLAsset(url: capture.mediaURL).load(.duration)
            if let seconds = duration?.seconds, seconds > 0 {
                updated.duration = seconds
            }
        }
        try replace(updated)
        makeThumbnail(for: updated)
        return updated
    }

    /// Stitches the displays of a screenshot into screen-all.png, left to right. Does nothing when it
    /// is already there.
    nonisolated static func buildSideBySideScreenshot(_ capture: Capture) {
        guard let screens = capture.screens else { return }
        let target = capture.folder.appendingPathComponent("screen-all.png")
        if FileManager.default.fileExists(atPath: target.path) { return }
        var images: [CGImage] = []
        for screen in screens where screen.id != ScreenVariant.allID {
            if let image = ImageFiles.load(capture.folder.appendingPathComponent(screen.file)) {
                images.append(image)
            }
        }
        guard let stitched = ScreenshotCapture.stitchHorizontally(images) else { return }
        let temporary = AppPaths.temporary.appendingPathComponent("all-\(UUID().uuidString).png")
        ImageFiles.write(stitched, to: temporary, type: "public.png")
        do {
            try FileManager.default.moveItem(at: temporary, to: target)
        } catch {
            Log.error("captures: could not save \(target.path): \(error)")
        }
    }

    /// Moves `file` to `target` when it exists, replacing whatever is there.
    private func parkFile(_ file: URL, as target: URL) {
        let files = FileManager.default
        guard files.fileExists(atPath: file.path) else { return }
        do {
            if files.fileExists(atPath: target.path) {
                try files.removeItem(at: target)
            }
            try files.moveItem(at: file, to: target)
        } catch {
            Log.error("captures: could not move \(file.path) to \(target.path): \(error)")
        }
    }

    func save(_ capture: Capture) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        let data = try encoder.encode(capture)
        try data.write(to: capture.folder.appendingPathComponent("capture.json"))
    }

    // MARK: Storage limits

    /// Bytes used by every capture folder, measured off the main thread.
    func measureSizes() async -> [UUID: Int64] {
        var folders: [(id: UUID, folder: URL)] = []
        for capture in captures {
            folders.append((id: capture.id, folder: capture.folder))
        }
        let task = Task.detached(priority: .utility) { () -> [UUID: Int64] in
            var sizes: [UUID: Int64] = [:]
            for entry in folders {
                sizes[entry.id] = CaptureStore.folderSize(entry.folder)
            }
            return sizes
        }
        return await task.value
    }

    nonisolated static func folderSize(_ folder: URL) -> Int64 {
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: Set(keys))
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
        }
        return total
    }

    /// Applies Settings → Storage. Captures open in an editor are never deleted.
    /// Returns how many captures were deleted.
    @discardableResult
    func cleanUp(maxAgeDays: Int, maxGB: Int, crashClipDays: Int = 0) async -> Int {
        if maxAgeDays <= 0 && maxGB <= 0 && crashClipDays <= 0 { return 0 }
        // Sizes only matter for the size limit; measuring walks every capture folder.
        var sizes: [UUID: Int64] = [:]
        if maxGB > 0 {
            sizes = await measureSizes()
        }
        var items: [StoragePolicy.Item] = []
        for capture in captures {
            let isCrashClip = FileManager.default.fileExists(atPath: capture.crashReportURL.path)
            items.append(StoragePolicy.Item(id: capture.id, createdAt: capture.createdAt, bytes: sizes[capture.id] ?? 0, isCrashClip: isCrashClip))
        }
        var protected: Set<UUID> = []
        for capture in captures where WindowManager.shared.isOpen(id: "screenshot:\(capture.id)") || WindowManager.shared.isOpen(id: "video:\(capture.id)") {
            protected.insert(capture.id)
        }
        let maxBytes = Int64(maxGB) * 1_000_000_000
        let doomed = StoragePolicy.itemsToDelete(items, now: Date(), maxAgeDays: maxAgeDays, maxBytes: maxBytes, protected: protected, crashClipMaxAgeDays: crashClipDays)
        for id in doomed {
            if let capture = captures.first(where: { item in item.id == id }) {
                delete(capture)
            }
        }
        if !doomed.isEmpty {
            Log.info("storage clean-up deleted \(doomed.count) captures")
        }
        return doomed.count
    }

    func delete(_ capture: Capture) {
        try? FileManager.default.removeItem(at: capture.folder)
        thumbnailCache.removeObject(forKey: capture.id as NSUUID)
        captures.removeAll { item in item.id == capture.id }
    }

    func thumbnail(for capture: Capture) -> NSImage? {
        // Read so the calling view draws again after forgetThumbnail.
        _ = thumbnailVersion
        let key = capture.id as NSUUID
        if let cached = thumbnailCache.object(forKey: key) { return cached }
        if let image = NSImage(contentsOf: capture.thumbnailURL) {
            thumbnailCache.setObject(image, forKey: key)
            return image
        }
        return nil
    }

    func forgetThumbnail(_ id: UUID) {
        thumbnailCache.removeObject(forKey: id as NSUUID)
        thumbnailVersion += 1
    }

    /// Refreshes the thumbnail from an edited render.
    func updateThumbnail(for capture: Capture, image: FrozenImage) async {
        let target = capture.thumbnailURL
        await Task.detached(priority: .utility) {
            HeavyWork.ran("screenshot thumbnail")
            CaptureStore.writeThumbnail(image.image, to: target)
        }.value
        forgetThumbnail(capture.id)
    }

    private func makeThumbnail(for capture: Capture) {
        let source = capture.mediaURL
        let target = capture.thumbnailURL
        let id = capture.id
        if capture.kind == .screenshot {
            // ImageIO scales while decoding, and off the main thread: a 4K screenshot no longer
            // holds up the editor.
            Task.detached(priority: .utility) {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 480,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ]
                guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) else { return }
                ImageFiles.write(thumbnail, to: target, type: "public.jpeg")
                await MainActor.run {
                    CaptureStore.shared.forgetThumbnail(id)
                }
            }
            return
        }
        // Decoding a frame of the clip is slow too.
        let duration = capture.duration
        Task.detached(priority: .utility) {
            CaptureStore.writeClipThumbnail(of: source, duration: duration, to: target)
            await MainActor.run {
                CaptureStore.shared.forgetThumbnail(id)
            }
        }
    }

    nonisolated private static func writeClipThumbnail(of media: URL, duration: Double, to target: URL) {
        HeavyWork.ran("clip thumbnail")
        let asset = AVURLAsset(url: media)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let time = CMTime(seconds: max(0, duration - 0.5), preferredTimescale: 600)
        if let image = try? generator.copyCGImage(at: time, actualTime: nil) {
            writeThumbnail(image, to: target)
        }
    }

    nonisolated private static func writeThumbnail(_ image: CGImage, to url: URL) {
        let maxSide = 480.0
        let scale = min(1, maxSide / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return }
        ImageFiles.write(scaled, to: url, type: "public.jpeg")
    }
}

enum ImageFiles {
    @discardableResult
    static func write(_ image: CGImage, to url: URL, type: String) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else { return false }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    static func load(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// `write` off the main thread, for a picture big enough to hold it up (a long scrolling screenshot).
    @discardableResult
    static func writeInBackground(_ image: CGImage, to url: URL, type: String) async -> Bool {
        let frozen = FrozenImage(image: image)
        return await Task.detached(priority: .userInitiated) {
            HeavyWork.ran("writing a picture")
            return ImageFiles.write(frozen.image, to: url, type: type)
        }.value
    }

    static func pngData(_ image: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])
    }
}

/// An image handed to a background task; CGImage is immutable.
struct FrozenImage: @unchecked Sendable {
    let image: CGImage
}
