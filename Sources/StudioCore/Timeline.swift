import Foundation

/// Where a clip sits on the edited timeline.
public struct ClipSpan: Identifiable, Equatable {
    public let id: String
    public let file: String?
    /// Seconds on the edited timeline.
    public let start: Double
    public let length: Double
    /// Seconds into the clip's own video where it starts playing.
    public let sourceStart: Double

    public var end: Double { start + length }
}

public extension Project {
    /// The same project written as an edited timeline. A project that only has a trim becomes one clip,
    /// and its zooms and highlights move from recording time to timeline time. `shift` is how far they moved.
    func withClips() -> (project: Project, shift: Double) {
        guard clips.isEmpty else { return (self, 0) }
        var p = self
        let shift = max(trim.start, 0)
        p.clips = [Clip(start: shift, end: trim.end)]
        p.trim = Trim()
        for i in p.zooms.indices {
            p.zooms[i].start -= shift
            p.zooms[i].end -= shift
        }
        for i in p.highlights.indices {
            p.highlights[i].start -= shift
            p.highlights[i].end -= shift
        }
        return (p, shift)
    }

    /// Lays the clips end to end. `sourceDuration` gives the length of a video (nil for the screen
    /// recording) and is asked about clips that run to the end of theirs.
    func clipSpans(_ sourceDuration: (String?) -> Double?) -> [ClipSpan] {
        var at = 0.0
        return clips.map { clip in
            let end = clip.end ?? sourceDuration(clip.file) ?? clip.start
            let span = ClipSpan(
                id: clip.id, file: clip.file, start: at, length: max(end - clip.start, 0), sourceStart: clip.start
            )
            at = span.end
            return span
        }
    }

    /// Gives every clip an explicit end, which the editing functions below need.
    /// Returns false when a video's length is not known yet.
    mutating func resolveClips(_ sourceDuration: (String?) -> Double?) -> Bool {
        for i in clips.indices {
            guard let length = sourceDuration(clips[i].file) else {
                if clips[i].end == nil { return false }
                continue
            }
            clips[i].start = min(max(clips[i].start, 0), length)
            clips[i].end = min(max(clips[i].end ?? length, clips[i].start), length)
        }
        return true
    }

    private func spans() -> [ClipSpan] { clipSpans { _ in nil } }

    /// Replaces the clips, moving each zoom and highlight so it stays on the footage it was placed on.
    /// One whose footage is gone is removed.
    private mutating func setClips(_ new: [Clip]) {
        let old = spans()
        clips = new
        let now = spans()
        let total = now.last?.end ?? 0

        func moved(_ t: Double) -> Double? {
            guard let from = old.last(where: { t >= $0.start - 0.0005 }) ?? old.first else { return nil }
            let source = from.sourceStart + min(max(t - from.start, 0), from.length)
            func holds(_ s: ClipSpan) -> Bool {
                s.file == from.file && source >= s.sourceStart - 0.0005 && source < s.sourceStart + s.length - 0.0005
            }
            guard let to = now.first(where: { $0.id == from.id && holds($0) }) ?? now.first(where: holds) else { return nil }
            return to.start + source - to.sourceStart
        }
        zooms = zooms.compactMap { z in
            guard let start = moved(z.start) else { return nil }
            var z = z
            (z.start, z.end) = (start, min(start + z.end - z.start, total))
            return z.end - z.start > 0.05 ? z : nil
        }
        highlights = highlights.compactMap { h in
            guard let start = moved(h.start) else { return nil }
            var h = h
            (h.start, h.end) = (start, min(start + h.end - h.start, total))
            return h.end - h.start > 0.05 ? h : nil
        }
    }

    /// Cuts the clip under `time` in two. Does nothing within a tenth of a second of an existing cut.
    @discardableResult
    mutating func splitClip(at time: Double) -> Bool {
        guard let span = spans().first(where: { time > $0.start + 0.1 && time < $0.end - 0.1 }),
              let i = clips.firstIndex(where: { $0.id == span.id }) else { return false }
        let cut = span.sourceStart + time - span.start
        var new = clips
        new.insert(Clip(file: clips[i].file, start: cut, end: clips[i].end), at: i + 1)
        new[i].end = cut
        setClips(new)
        return true
    }

    /// Removes a clip and closes the gap. The last clip cannot be removed.
    mutating func removeClip(_ id: String) {
        guard clips.count > 1, clips.contains(where: { $0.id == id }) else { return }
        setClips(clips.filter { $0.id != id })
    }

    /// Moves a clip earlier (negative) or later in the order.
    mutating func moveClip(_ id: String, by places: Int) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        let j = min(max(i + places, 0), clips.count - 1)
        guard j != i else { return }
        var new = clips
        new.insert(new.remove(at: i), at: j)
        setClips(new)
    }

    /// Adds clips after the clip with the given id, or at the end.
    mutating func insertClips(_ added: [Clip], after id: String? = nil) {
        var new = clips
        let i = id.flatMap { id in clips.firstIndex { $0.id == id } }.map { $0 + 1 } ?? clips.count
        new.insert(contentsOf: added, at: i)
        setClips(new)
    }

    /// Removes everything before `time`, or everything after it.
    mutating func removeFootage(before: Bool, time: Double) {
        splitClip(at: time)
        let drop = spans().filter { (($0.start + $0.end) / 2 < time) == before }.map(\.id)
        guard drop.count < clips.count else { return }
        setClips(clips.filter { !drop.contains($0.id) })
    }
}
