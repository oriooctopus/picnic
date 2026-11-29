import XCTest

/// Structural guard: every PhotoKit delete must go through MirrorQueueStore
/// (`deleteMirrored`, or the named `deleteWithoutMirror` escape hatch). Any
/// other file touching a delete API fails here.
final class NoUnmirroredDeleteTests: XCTestCase {
    private static let allowedFile = "MirrorQueueStore.swift"
    private static let forbidden = try! NSRegularExpression(
        pattern: #"PHAssetChangeRequest\s*\.\s*deleteAssets|\bdeleteAssets\s*\(|deleteInPhotoKit|deleteRequest"#
    )

    func testOnlyMirrorQueueStoreCallsPhotoKitDelete() throws {
        let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Picnic")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: appDir, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50, "source scan found no app sources under \(appDir.path)")
        var offenders: [String] = []
        for file in files where file.lastPathComponent != Self.allowedFile {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (i, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? ""
                if Self.forbidden.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil {
                    offenders.append("\(file.lastPathComponent):\(i + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertEqual(offenders, [], "PhotoKit delete outside \(Self.allowedFile); use MirrorQueueStore.deleteMirrored")
    }
}
