import XCTest

/// Structural guard: `PHAssetResource.assetResources(for:)` is a synchronous
/// PhotoKit fetch. Called per asset on the main actor it froze the phone's
/// launch deck for 5 s (the trim backfill walking every video) and the X's
/// delete commit before its system prompt (filenames for every pending photo).
/// These functions are @MainActor, so each per-asset read in them must sit
/// after a `DispatchQueue.global` hop in the same function body.
final class PhotoKitOffMainTests: XCTestCase {
    private static let guarded: [(file: String, signature: String)] = [
        ("TrimReplaceStore.swift", "static func candidates(store:"),
        ("MirrorQueueStore.swift", "static func gather("),
    ]
    private static let perAssetRead = try! NSRegularExpression(pattern: #"assetResources\(for|originalFilename\(for"#)

    func testPerAssetPhotoKitReadsInMainActorFunctionsHopOffMain() throws {
        let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Picnic")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: appDir, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
        var offenders: [String] = []
        for (name, signature) in Self.guarded {
            let file = try XCTUnwrap(files.first { $0.lastPathComponent == name }, "\(name) not found")
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            let start = try XCTUnwrap(lines.firstIndex { $0.contains(signature) }, "\(signature) not found in \(name)")
            let indent = lines[start].prefix { $0 == " " }
            let end = try XCTUnwrap(lines[(start + 1)...].firstIndex { $0 == indent + "}" }, "end of \(signature)")
            var hopped = false
            var reads = 0
            for i in start...end {
                let code = lines[i].components(separatedBy: "//").first ?? ""
                if code.contains("DispatchQueue.global") { hopped = true }
                if Self.perAssetRead.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil {
                    reads += 1
                    if !hopped { offenders.append("\(name):\(i + 1): \(lines[i].trimmingCharacters(in: .whitespaces))") }
                }
            }
            XCTAssertGreaterThan(reads, 0, "\(signature) in \(name) no longer reads per-asset resources; update this guard")
        }
        XCTAssertEqual(offenders, [], "per-asset PhotoKit read on the main actor; hop to DispatchQueue.global first")
    }
}
