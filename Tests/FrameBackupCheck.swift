import Foundation

/// Round-trip the current, real frame layout through the independent archive format.
@main struct FrameBackupCheck {
    @MainActor static func main() throws {
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let external = root.appending(path: "Drive")
        let scratch = root.appending(path: "scratch")
        let local = root.appending(path: "restored")
        for folder in [external, scratch, local] { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
        let library = Library(directory: local)
        let frames = try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).compactMap { folder -> Frame? in
            guard let data = try? Data(contentsOf: folder.appending(path: "frame.json")) else { return nil }
            return try JSONDecoder().decode(Frame.self, from: data)
        }
        var checked = Set<String>(), catalog = [FrameBackup.Catalog]()
        for frame in frames {
            let prepared = try FrameBackup.prepare(frame: frame, library: source)
            let kind = frame.originalAvailable ? frame.input.rawValue : "unavailable original"
            guard checked.insert(kind).inserted else { continue }
            print("Testing \(kind), \(frame.id)")
            let (record, wrote) = try FrameBackup.backUp(prepared, to: external, existing: catalog, scratch: scratch)
            precondition(wrote)
            catalog.append(record)
            let (_, again) = try FrameBackup.backUp(prepared, to: external, existing: catalog, scratch: scratch)
            precondition(!again, "Unchanged frames should not be copied again.")
            let archive = external.appending(path: record.archive)
            let stage = local.appending(path: ".stage-\(UUID().uuidString)")
            let decoded = try FrameBackup.unpack(archive, to: stage, expected: record)
            precondition(decoded.id == frame.id && decoded.originalAvailable == frame.originalAvailable)
            let restored = try library.adoptBackup(decoded, staged: stage)
            precondition(restored.id == frame.id)
            let roundTrip = try FrameBackup.prepare(frame: restored, library: local)
            guard roundTrip.header.fingerprint == prepared.header.fingerprint || restored.state == .paused else { throw FilmError.message("Round-trip files changed for \(kind)") }
            let copyStage = local.appending(path: ".stage-\(UUID().uuidString)")
            let second = try FrameBackup.unpack(archive, to: copyStage, expected: record)
            let copy = try library.adoptBackup(second, staged: copyStage)
            precondition(copy.id != restored.id && copy.originalAvailable == restored.originalAvailable)
            print("Verified \(kind): \(prepared.header.entries.count) files, both restore modes")
        }
        let listed = try FrameBackup.list(external)
        precondition(listed.count == catalog.count && library.frames.count == 2 * catalog.count)
        if let record = catalog.first {
            let corrupted = scratch.appending(path: "corrupt.slframe")
            try manager.copyItem(at: external.appending(path: record.archive), to: corrupted)
            let file = try FileHandle(forUpdating: corrupted)
            let end = try file.seekToEnd()
            try file.truncate(atOffset: end - 1)
            try file.close()
            do { _ = try FrameBackup.unpack(corrupted, to: scratch.appending(path: "bad"), expected: record); preconditionFailure("Truncated archive accepted.") } catch {}
        }
        print("Passed: checked all \(frames.count) frame inventories, verified \(catalog.count) representative archives, incremental skip, catalog, selective restore, copy restore, and corrupt backup rejection.")
    }
}
