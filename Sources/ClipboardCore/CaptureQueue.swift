import Foundation
import os

/// Hands what the monitor reads from the pasteboard to the store. The pasteboard is read on the main thread, at the
/// copy, with its classification and source app; converting a TIFF to PNG and hashing take seconds for a large image,
/// so they run on a serial background queue, and the store gets each copy back on the main thread in the order they
/// were made, text included (a text copied after an image must not jump ahead of it). A copy that is over the limits
/// or cannot be converted is dropped there, and the next one goes on.
@MainActor
public final class CaptureQueue {
    private struct Capture: Sendable {
        let prepared: HistoryStore.PreparedContent
        let source: SourceApp
        let concealed: Bool
        /// For a copy made on another device: when to record it (see `add`).
        let heldUntil: TimeInterval?
    }

    private nonisolated static let logger = Logger(subsystem: Config.bundleID, category: "CaptureQueue")

    private let store: HistoryStore
    private let convertTIFF: @Sendable (Data) -> Data?
    private let worker = DispatchQueue(label: "\(Config.bundleID).capture", qos: .userInitiated)
    /// Copies prepared by the worker, in order, waiting for the main thread.
    private let ready = OSAllocatedUnfairLock<[Capture]>(initialState: [])
    /// Copies made on another device, waiting to see whether they come through the sync, each with its time.
    private var held: [(capture: Capture, until: TimeInterval)] = []

    /// `convertTIFF` returns PNG bytes, or nil when the TIFF cannot be read; it runs on the background queue.
    public init(store: HistoryStore, convertTIFF: @escaping @Sendable (Data) -> Data?) {
        self.store = store
        self.convertTIFF = convertTIFF
    }

    /// `heldUntil`: for a copy that Universal Clipboard handed over from another device, with sync between Macs on.
    /// If it was made on another Mac, that Mac records it with the app it came from and the sync brings it here;
    /// recorded here too it would be dated later, and the newer copy is the one every Mac keeps, under whatever
    /// this Mac names it after. So it waits: by `heldUntil` either the sync has brought it, or it came from a
    /// device that records nothing (an iPhone), and it is recorded (`deliverHeld`). A time of the clock that stands
    /// still while the Mac sleeps (`ProcessInfo.systemUptime`): a Mac that slept through the wait would record
    /// the copy as it woke, before the sync had read anything.
    public func add(
        _ capture: PasteboardCapture, source: SourceApp, concealed: Bool, heldUntil: TimeInterval? = nil
    ) {
        // Sizes known without converting are checked here, so a hopeless copy is not even queued.
        switch capture {
        case .image(.png(let data)) where data.count > Config.maxImageBytes,
             .image(.tiff(let data)) where data.count > Config.maxTIFFBytes:
            Self.logger.notice("Dropping image of \(data.count, privacy: .public) bytes, over the limit")
            return
        default:
            break
        }
        worker.async { [ready, convertTIFF] in
            guard let prepared = Self.prepare(capture, convertTIFF: convertTIFF) else {
                return
            }
            let capture = Capture(prepared: prepared, source: source, concealed: concealed, heldUntil: heldUntil)
            ready.withLock { $0.append(capture) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.deliver()
                }
            }
        }
    }

    /// Waits for every copy queued so far and adds it to the store (at quit, and in tests). The held ones stay
    /// held: see `deliverHeld`.
    public func flush() {
        worker.sync {}
        deliver()
    }

    /// Records the held copies whose time has come at `now`, on the clock of `add`. One the history has by then
    /// (the sync brought it, or it was there from before) only goes to the front, as what is copied again does,
    /// and keeps the app it has. At quit, with a `now` past them all, a copy still waiting is recorded rather than
    /// lost.
    public func deliverHeld(now: TimeInterval) {
        let due = held.filter { $0.until <= now }.map(\.capture)
        guard !due.isEmpty else {
            return
        }
        held.removeAll { $0.until <= now }
        for capture in due {
            if let known = store.items.first(where: { $0.contentHash == capture.prepared.hash }) {
                store.promote(id: known.id)
            } else {
                store.add(capture.prepared, source: capture.source, concealed: capture.concealed)
            }
        }
    }

    private nonisolated static func prepare(
        _ capture: PasteboardCapture, convertTIFF: (Data) -> Data?
    ) -> HistoryStore.PreparedContent? {
        switch capture {
        case .text(let text):
            return HistoryStore.prepare(.text(text))
        case .image(.png(let data)):
            return HistoryStore.prepare(.image(data))
        case .image(.tiff(let data)):
            guard let png = convertTIFF(data) else {
                logger.notice("Dropping an image that cannot be converted to PNG")
                return nil
            }
            return HistoryStore.prepare(.image(png))
        }
    }

    private func deliver() {
        let captures = ready.withLock { ready in
            let captures = ready
            ready = []
            return captures
        }
        for capture in captures {
            if let heldUntil = capture.heldUntil {
                held.append((capture, heldUntil))
            } else {
                store.add(capture.prepared, source: capture.source, concealed: capture.concealed)
            }
        }
    }
}
