import XCTest
@testable import ZipVaneCore

/// The containment check is the last line of defence against zip-slip, so it
/// must reject escapes without rejecting legitimate entries. A real-device bug
/// (every subdirectory entry reported as "越界路径") came from comparing a
/// symlink-resolved parent with an unresolved child, so both spellings of the
/// iOS container path are covered here.
final class PathSanitizerTests: XCTestCase {

    func testPrivateVarAliasIsTreatedAsSameLocation() {
        let parent = URL(fileURLWithPath: "/private/var/mobile/Containers/Data/Application/ABC/tmp/ZipVanePreview/1")
        let child = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/ABC/tmp/ZipVanePreview/1/视频/空间站地球.mp4")
        XCTAssertTrue(PathSanitizer.isContained(child, in: parent))
    }

    func testPrivateVarAliasWorksInReverse() {
        let parent = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/ABC/tmp/ZipVanePreview/1")
        let child = URL(fileURLWithPath: "/private/var/mobile/Containers/Data/Application/ABC/tmp/ZipVanePreview/1/图片/蓝色弹珠.jpg")
        XCTAssertTrue(PathSanitizer.isContained(child, in: parent))
    }

    func testChildEqualsParentIsContained() {
        let url = URL(fileURLWithPath: "/var/mobile/tmp/ABC")
        XCTAssertTrue(PathSanitizer.isContained(url, in: url))
    }

    func testSiblingSharingPrefixIsRejected() {
        let parent = URL(fileURLWithPath: "/var/mobile/tmp/ABC")
        let child = URL(fileURLWithPath: "/var/mobile/tmp/ABCD/escaped.txt")
        XCTAssertFalse(PathSanitizer.isContained(child, in: parent))
    }

    func testParentTraversalIsRejected() {
        let parent = URL(fileURLWithPath: "/var/mobile/tmp/ABC")
        let child = URL(fileURLWithPath: "/var/mobile/tmp/ABC/../../etc/passwd")
        XCTAssertFalse(PathSanitizer.isContained(child, in: parent))
    }

    func testSanitizeRejectsTraversalAndAbsolutePaths() {
        XCTAssertNil(PathSanitizer.sanitize("../evil.txt"))
        XCTAssertNil(PathSanitizer.sanitize("a/../../evil.txt"))
        XCTAssertEqual(PathSanitizer.sanitize("/etc/passwd"), "etc/passwd")
        XCTAssertEqual(PathSanitizer.sanitize("视频/空间站地球.mp4"), "视频/空间站地球.mp4")
    }

    func testSanitizeRewritesIllegalCharacters() {
        XCTAssertEqual(PathSanitizer.sanitize("weird:name.txt"), "weird_name.txt")
        XCTAssertEqual(PathSanitizer.sanitize("dir\\nested.txt"), "dir/nested.txt")
    }
}
