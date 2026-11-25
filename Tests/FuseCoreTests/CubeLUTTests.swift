import Foundation
import XCTest
@testable import FuseCore

final class CubeLUTTests: XCTestCase {
    private let identity = """
    LUT_3D_SIZE 2
    0 0 0
    1 0 0
    0 1 0
    1 1 0
    0 0 1
    1 0 1
    0 1 1
    1 1 1
    """

    func testRedFastestTableInterpolationAndInputDomain() throws {
        let document = "\u{FEFF}TITLE \"Identity # example\" # description\nDOMAIN_MIN -1 0 0\nDOMAIN_MAX 1 0.5 1\n" + identity
        let lut = try CubeLUT.parse(Data(document.replacingOccurrences(of: "\n", with: "\r\n").utf8))
        XCTAssertEqual(lut.size, 2)
        XCTAssertEqual(lut.value(at: SIMD3(1, 0, 0)), SIMD3(1, 0, 0))
        XCTAssertEqual(lut.value(at: SIMD3(-1, 0.5, 0)), SIMD3(0, 1, 0))
        XCTAssertEqual(lut.value(at: SIMD3(-1, 0, 1)), SIMD3(0, 0, 1))
        XCTAssertEqual(lut.value(at: SIMD3(0, 0.125, 0.75)), SIMD3(0.5, 0.25, 0.75))
        XCTAssertEqual(lut.value(at: SIMD3(2, -2, 2)), SIMD3(1, 0, 1))
    }

    func testRejectsMalformedDimensionsDomainAndData() throws {
        func fails(_ text: String, _ expected: CubeLUT.ParseError) {
            XCTAssertThrowsError(try CubeLUT.parse(Data(text.utf8))) { XCTAssertEqual($0 as? CubeLUT.ParseError, expected) }
        }
        fails(identity.replacingOccurrences(of: "SIZE 2", with: "SIZE 66"), .unsupportedTable)
        fails("LUT_1D_SIZE 4\n" + identity, .unsupportedTable)
        fails("DOMAIN_MIN 0 1 0\n" + identity, .invalidDomain)
        fails("DOMAIN_MIN 0 0 0\nLUT_3D_INPUT_RANGE 0 1\n" + identity, .invalidLine(2))
        fails(identity.replacingOccurrences(of: "1 1 1", with: "NaN 1 1"), .invalidLine(9))
        fails(identity + "\n0 0 0", .incorrectSampleCount)
        fails(String(identity.dropLast(5)), .incorrectSampleCount)
        let resolve = try CubeLUT.parse(Data(("LUT_3D_INPUT_RANGE -0.25 0.75\n" + identity).utf8))
        XCTAssertEqual(resolve.value(at: SIMD3(repeating: 0.25)), SIMD3(repeating: 0.5))
    }

    func testImportKeepsVerifiedCopyAndRejectsTamperingAndInvalidIDs() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("look.cube")
        let original = Data(identity.utf8)
        try original.write(to: file, options: .atomic)
        let store = CubeLUTStore(directory: folder.appendingPathComponent("managed", isDirectory: true))
        let selection = try store.importFile(at: file)
        XCTAssertEqual(selection.name, "look")
        try FileManager.default.removeItem(at: file)
        let saved = try JSONDecoder().decode(CubeLUTSelection.self, from: JSONEncoder().encode(selection))
        XCTAssertEqual(try store.load(saved).size, 2)
        let managed = store.directory.appendingPathComponent(selection.id).appendingPathExtension("cube")
        try Data(("# changed\n" + identity).utf8).write(to: managed, options: .atomic)
        XCTAssertThrowsError(try store.load(saved))
        XCTAssertThrowsError(try store.load(.init(id: "../look", name: "look")))
        let symlink = folder.appendingPathComponent("symlink.cube")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: managed)
        XCTAssertThrowsError(try store.importFile(at: symlink))
    }
}
