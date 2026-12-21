import Foundation

// Layer B: adversarial file operations. Every path is inside a temporary fixture,
// except that Trash places fixture items in the user's Trash, where the test
// removes exactly the items it created.
extension Qualification {
    private static func expect(_ problem: FileActions.Problem, _ operation: () throws -> Void) throws {
        do { try operation() } catch let error as FileActions.Problem {
            try require(error == problem, "expected \(problem), got \(error)")
            return
        }
        throw Failure("expected \(problem)")
    }

    mutating func files() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let manager = FileManager.default
        let root = fixture.root
        func text(_ path: String) throws -> String { try String(contentsOfFile: root.path + "/" + path, encoding: .utf8) }

        test("a source swapped inside the check window is detected and put back") {
            let file = try fixture.file("swap/file", text: "chosen")
            let target = try FileActions.target(file)
            try Self.expect(.changed) {
                try FileActions.rename(target, to: "renamed") {
                    try manager.moveItem(atPath: file.path, toPath: file.path + ".aside")
                    try Data("intruder".utf8).write(to: file)
                }
            }
            try require(try text("swap/file") == "intruder" && text("swap/file.aside") == "chosen")
            try require(!manager.fileExists(atPath: root.path + "/swap/renamed"))
        }
        test("a symlink substituted for the source is never followed") {
            let file = try fixture.file("link/file", text: "chosen")
            let other = try fixture.file("link/other", text: "other")
            let target = try FileActions.target(file)
            try Self.expect(.changed) {
                try FileActions.rename(target, to: "renamed") {
                    try manager.removeItem(at: file)
                    try manager.createSymbolicLink(at: file, withDestinationURL: other)
                }
            }
            try require(try manager.destinationOfSymbolicLink(atPath: file.path) == other.path && text("link/other") == "other")
        }
        test("a destination created inside the check window is never overwritten") {
            let target = try FileActions.target(fixture.file("race/file", text: "chosen"))
            try Self.expect(.exists("taken")) {
                try FileActions.rename(target, to: "taken") { _ = try fixture.file("race/taken", text: "keep") }
            }
            try require(try text("race/taken") == "keep" && text("race/file") == "chosen")
        }
        test("replacing the parent folder does not redirect the operation") {
            let target = try FileActions.target(fixture.file("parent/file", text: "chosen"))
            try FileActions.rename(target, to: "renamed") {
                try manager.moveItem(atPath: root.path + "/parent", toPath: root.path + "/parent-moved")
                _ = try fixture.file("parent/file", text: "decoy")
            }
            try require(try text("parent-moved/renamed") == "chosen" && text("parent/file") == "decoy")
            try Self.expect(.changed) { try FileActions.rename(target, to: "again") }
        }
        test("a source that disappears is reported and creates nothing") {
            let file = try fixture.file("gone/file")
            let target = try FileActions.target(file)
            try Self.expect(.changed) { try FileActions.rename(target, to: "renamed") { try manager.removeItem(at: file) } }
            try require(try manager.contentsOfDirectory(atPath: root.path + "/gone").isEmpty)
            try manager.removeItem(atPath: root.path + "/gone")
            try Self.expect(.system(ENOENT)) { try FileActions.rename(target, to: "renamed") }
        }
        test("permission changes fail without partial effects") {
            let target = try FileActions.target(fixture.file("locked/file", text: "chosen"))
            let folder = root.path + "/locked"
            defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
            try Self.expect(.system(EACCES)) {
                try FileActions.rename(target, to: "renamed") { try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder) }
            }
            try require(try text("locked/file") == "chosen")
        }
        test("case-only renames, same-name renames, and a folder into itself") {
            try FileActions.rename(FileActions.target(fixture.file("case/Name", text: "x")), to: "name")
            try require(try manager.contentsOfDirectory(atPath: root.path + "/case") == ["name"])
            let same = root.appendingPathComponent("case/name")
            try FileActions.rename(FileActions.target(same), to: "name")
            let folder = same.deletingLastPathComponent()
            try Self.expect(.system(EINVAL)) { try FileActions.move(FileActions.target(folder), into: folder) }
            try require(try text("case/name") == "x")
        }
        test("cross-volume moves are refused and leave both sides alone") {
            let image = root.path + "/volume.dmg", mount = root.path + "/mount"
            func hdiutil(_ arguments: [String]) throws -> Int32 {
                try Self.spawn("/usr/bin/hdiutil", arguments, timeout: 30) { _ in true }.status
            }
            guard try hdiutil(["create", "-size", "4m", "-fs", "HFS+", "-volname", "InvokeFixture", "-quiet", image]) == 0,
                  try hdiutil(["attach", image, "-nobrowse", "-mountpoint", mount, "-quiet"]) == 0 else { throw Skip(reason: "hdiutil unavailable") }
            defer { _ = try? hdiutil(["detach", mount, "-force", "-quiet"]) }
            let target = try FileActions.target(fixture.file("cross/file", text: "chosen"))
            try Self.expect(.crossVolume) { try FileActions.move(target, into: URL(fileURLWithPath: mount)) }
            try require(try text("cross/file") == "chosen" && !manager.fileExists(atPath: mount + "/file"))
            let inside = URL(fileURLWithPath: mount + "/inside")
            try Data("y".utf8).write(to: inside)
            try FileActions.rename(FileActions.target(inside), to: "renamed")
            try require(manager.fileExists(atPath: mount + "/renamed"), "exclusive rename on HFS+")
        }
        test("Trash moves the item itself, keeps its identity, and can put a wrong one back") {
            let bin = NSHomeDirectory() + "/.Trash/"
            let name = "invoke-fixture-\(UUID().uuidString)"
            // Removes only an item this test trashed, recognized by its unique name.
            defer { for item in [name, name + "-swap"] { _ = unlink(bin + item) } }
            let destination = try fixture.file("trash/destination", text: "keep")
            let link = root.appendingPathComponent("trash/" + name)
            try manager.createSymbolicLink(at: link, withDestinationURL: destination)
            let target = try FileActions.target(link)
            try FileActions.trash(target)
            try require(!manager.fileExists(atPath: link.path) && text("trash/destination") == "keep")
            var information = stat()
            try require(lstat(bin + name, &information) == 0 && information.st_ino == target.item.inode, "the link was not kept in Trash")

            let file = try fixture.file("trash/\(name)-swap", text: "chosen")
            let second = try FileActions.target(file)
            try Self.expect(.changed) {
                try FileActions.trash(second) {
                    try manager.moveItem(atPath: file.path, toPath: file.path + ".aside")
                    try Data("intruder".utf8).write(to: file)
                }
            }
            try require(try text("trash/\(name)-swap") == "intruder" && text("trash/\(name)-swap.aside") == "chosen")
        }
    }
}
