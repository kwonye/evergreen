import EvergreenArchive
import Foundation
import Testing
@testable import EvergreenKit

struct ReleaseZipTests {
    // ZIPs containing an app directory with a relative framework-style symlink,
    // or a directory traversal, escaping symlink, or symlink used as a directory.
    static let valid = "UEsDBBQAAAAIADVwel3/NQeMBwAAAAUAAAAZAAAARXhhbXBsZS5hcHAvQ29udGVudHMvZGF0YStLzMlMAQBQSwMEFAAAAAAAAAAhAN251yENAAAADQAAABMAAABFeGFtcGxlLmFwcC9jdXJyZW50Q29udGVudHMvZGF0YVBLAQIUAxQAAAAIADVwel3/NQeMBwAAAAUAAAAZAAAAAAAAAAAAAACAAQAAAABFeGFtcGxlLmFwcC9Db250ZW50cy9kYXRhUEsBAhQDFAAAAAAAAAAhAN251yENAAAADQAAABMAAAAAAAAAAAAAAP+hPgAAAEV4YW1wbGUuYXBwL2N1cnJlbnRQSwUGAAAAAAIAAgCIAAAAfAAAAAAA"
    static let unsafe = [
        "UEsDBBQAAAAIADVwel37OSuCBQAAAAMAAAAKAAAALi4vZXNjYXBlZEtKTAEAUEsBAhQDFAAAAAgANXB6Xfs5K4IFAAAAAwAAAAoAAAAAAAAAAAAAAIABAAAAAC4uL2VzY2FwZWRQSwUGAAAAAAEAAQA4AAAALQAAAAAA",
        "UEsDBBQAAAAAAAAAIQCEIMubEAAAABAAAAASAAAARXhhbXBsZS5hcHAvZXNjYXBlLi4vLi4vLi4vb3V0c2lkZVBLAwQUAAAACAA1cHpd+zkrggUAAAADAAAAGgAAAEV4YW1wbGUuYXBwL2VzY2FwZS9wYXlsb2FkS0pMAQBQSwECFAMUAAAAAAAAACEAhCDLmxAAAAAQAAAAEgAAAAAAAAAAAAAA/6EAAAAARXhhbXBsZS5hcHAvZXNjYXBlUEsBAhQDFAAAAAgANXB6Xfs5K4IFAAAAAwAAABoAAAAAAAAAAAAAAIABQAAAAEV4YW1wbGUuYXBwL2VzY2FwZS9wYXlsb2FkUEsFBgAAAAACAAIAiAAAAH0AAAAAAA==",
        "UEsDBBQAAAAIADVwel2PKKQfBgAAAAQAAAAZAAAARXhhbXBsZS5hcHAvQ29udGVudHMvZGF0YStOTEsFAFBLAwQUAAAAAAAAACEAIXOMTQgAAAAIAAAAEwAAAEV4YW1wbGUuYXBwL2N1cnJlbnRDb250ZW50c1BLAwQUAAAACAA1cHpd+zkrggUAAAADAAAAGwAAAEV4YW1wbGUuYXBwL2N1cnJlbnQvcGF5bG9hZEtKTAEAUEsBAhQDFAAAAAgANXB6XY8opB8GAAAABAAAABkAAAAAAAAAAAAAAIABAAAAAEV4YW1wbGUuYXBwL0NvbnRlbnRzL2RhdGFQSwECFAMUAAAAAAAAACEAIXOMTQgAAAAIAAAAEwAAAAAAAAAAAAAA/6E9AAAARXhhbXBsZS5hcHAvY3VycmVudFBLAQIUAxQAAAAIADVwel37OSuCBQAAAAMAAAAbAAAAAAAAAAAAAACAAXYAAABFeGFtcGxlLmFwcC9jdXJyZW50L3BheWxvYWRQSwUGAAAAAAMAAwDRAAAAtAAAAAAA",
    ]

    @Test func extractsAnAppWithAnInternalRelativeSymlink() throws {
        try withArchive(Self.valid) { input, output in
            #expect(evergreen_extract_archive(input.path, output.path, false))
            let path = output.appendingPathComponent("Example.app/current")
            let contents = try String(contentsOf: path, encoding: .utf8)
            #expect(contents == "valid")
        }
    }

    @Test(arguments: unsafe)
    func rejectsPathTraversalAndSymlinkWrites(base64: String) throws {
        try withArchive(base64) { input, output in
            #expect(!evergreen_extract_archive(input.path, output.path, false))
            #expect(!FileManager.default.fileExists(atPath: output.deletingLastPathComponent().appendingPathComponent("escaped").path))
            #expect(!FileManager.default.fileExists(atPath: output.appendingPathComponent("Example.app/Contents/payload").path))
        }
    }

    @Test func compressedTarUsesTheSameExtractionBoundaries() throws {
        // A regular app file followed by separate fixtures for traversal, a symlink and a hard link.
        try withArchive("H4sIAAAAAAAA/+3OMQrCQBQEUI/iCbJRoh5APMhCUggxLmYVj+9iJSkEIajFe818fjNThcM9nlLfVTGlsD8PuRvyGNqY42IudbFtmmcW0yw2L3f5r9a7Est6tgVvXMccL6X+G11/6Bb7Y/vrEQAAAAAAAAAAAHzsAQ5dM1oAKAAA") { input, output in
            let format = try ReleaseArtifact.Format.detect.resolved(at: input)
            #expect(format == .tar)
            #expect(evergreen_extract_archive(input.path, output.path, true))
            let file = output.appendingPathComponent("Example.app/Contents/data")
            let contents = try String(contentsOf: file, encoding: .utf8)
            #expect(contents == "valid")
        }
        for invalid in [
            "H4sIAAAAAAAA/+3ROwqDUBAFUJfiCvQR/KznYSwCFuJv/T5tEtK/kOKc5g7T3IGpqnpchziPzyKbkHRNc2fynUn7MV/7vg2Pogz5Tnrb1y0uqfIXXX/oiNMr4+sBAAAAAAAAAADI5ASCUf2JACgAAA==",
            "H4sIAAAAAAAA/+3OSw7CMAwFwByFE6TQDzfgIIZmB1LUgsTxiVjCOrsZWXpvZfvyjke9lxy1DtdYUw/H5jzP32x+87+fxmWa0mHMeWhT9lvU0ue1lF77M7Z2vtN6AAAAAAAAAAAA6OEDVKvfAQAoAAA=",
            "H4sIAAAAAAAA/+3OOw6CQAAEUI7iCXBBwg08yBYkGFE3fBKO78bKSOt27zUz3cx1j480DXVM6TzdnveqgJD1XffJ7DePvWnDJVSn5rWOw1zi0ZdtWeOc5wvPAAAAAAAAAAAAwD+9AbrRxC8AKAAA",
        ] {
            try withArchive(invalid) { input, output in
                #expect(!evergreen_extract_archive(input.path, output.path, true))
                #expect(!FileManager.default.fileExists(atPath: output.deletingLastPathComponent().appendingPathComponent("escaped").path))
            }
        }
    }

    @Test func opaqueDownloadsRequireAKnownFormat() throws {
        try withArchive(Self.valid) { file, _ in
            #expect(try ReleaseArtifact.Format.detect.resolved(at: file) == .zip)
            try Data("<html>not an archive</html>".utf8).write(to: file)
            #expect(throws: UpdateRequiresApp.self) { try ReleaseArtifact.Format.detect.resolved(at: file) }
            try (Data("koly".utf8) + Data(count: 508)).write(to: file)
            #expect(try ReleaseArtifact.Format.detect.resolved(at: file) == .dmg)
        }
    }

    private func withArchive(_ base64: String, body: (URL, URL) throws -> Void) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let output = root.appendingPathComponent("unpacked")
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: output, withIntermediateDirectories: true)
        let input = root.appendingPathComponent("fixture")
        try #require(Data(base64Encoded: base64)).write(to: input)
        let resolved = try #require(canonicalPath(output.path))
        try body(input, URL(fileURLWithPath: resolved, isDirectory: true))
    }
}
