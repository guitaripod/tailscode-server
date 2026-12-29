import Foundation
import Testing

@testable import tailscode_server

/// A 3D model is made ready once by the Blender on the machine and handed out from then on.
@Suite("3D models made ready for a chat")
struct ModelViewsTests {
    private struct Room {
        let folder: URL
        let views: ModelViews
        var runs: Int { ((try? String(contentsOf: folder.appendingPathComponent("runs"), encoding: .utf8)) ?? "").count }

        func file(_ name: String, _ text: String = "model") throws -> String {
            let path = folder.appendingPathComponent(name)
            try Data(text.utf8).write(to: path)
            return path.path
        }

        func made() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("models").path).sorted()
        }
    }

    /// A stand-in for Blender: a script told what to do with the folder it is handed, which counts
    /// its own runs.
    private func room(_ work: String?) throws -> Room {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("models-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let program = folder.appendingPathComponent("blender")
        if let work {
            let script = """
                #!/bin/sh
                printf x >> '\(folder.path)/runs'
                while [ "$1" != "--" ]; do shift; done
                source=$2; room=$3; home=$4
                \(work)
                """
            try Data(script.utf8).write(to: program)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        }
        let command = work == nil ? nil : [program.path]
        return Room(
            folder: folder,
            views: ModelViews(directory: folder.appendingPathComponent("models"), blender: { command }))
    }

    private static let works = """
        sleep 0.2; cat "$source" > "$room/model.usdz"; echo glb > "$room/model.glb"; echo jpg > "$room/still.jpg"
        echo "{\\"still\\":\\"still.jpg\\",\\"usdz\\":5,\\"glb\\":4,\\"parts\\":2,\\"names\\":{\\"root/Lid_A\\":\\"Lid A\\"},\\"later\\":1}" > "$room/info.json"
        """

    @Test("one model asked for by many is made ready once, for both kinds of viewer")
    func once() async throws {
        let room = try room(Self.works)
        defer { try? FileManager.default.removeItem(at: room.folder) }
        let path = try room.file("pot.blend")
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<6 { group.addTask { try await room.views.made(of: path, home: nil, format: .usdz).model } }
            for try await model in group { #expect(try String(contentsOfFile: model, encoding: .utf8) == "model") }
        }
        let other = try await room.views.made(of: path, home: nil, format: .glb)
        #expect(other.model.hasSuffix(".glb") && other.still?.hasSuffix(".jpg") == true)
        #expect(other.info.parts == 2 && other.info.names?["root/Lid_A"] == "Lid A")
        #expect(room.runs == 1)
        #expect(try room.made().count == 4 && room.made().allSatisfy { !$0.contains(".part") })
    }

    @Test("a model that changed is made ready again, and one kept twice with the same bytes is not")
    func changes() async throws {
        let room = try room(Self.works)
        defer { try? FileManager.default.removeItem(at: room.folder) }
        let path = try room.file("pot.blend")
        _ = try await room.views.made(of: path, home: nil, format: .usdz)
        _ = try room.file("pot.blend", "a longer model")
        let later = try await room.views.made(of: path, home: nil, format: .usdz)
        #expect(try String(contentsOfFile: later.model, encoding: .utf8) == "a longer model")
        #expect(room.runs == 2)
        let first = try await room.views.made(of: room.file("kept-1.blend", "same"), home: "/a", format: .usdz)
        let second = try await room.views.made(of: room.file("kept-2.blend", "same"), home: "/a", format: .usdz)
        #expect(first.model == second.model && room.runs == 3)
    }

    @Test("a set that lost one of its parts is made again rather than handed out in pieces")
    func missingPart() async throws {
        let room = try room(Self.works)
        defer { try? FileManager.default.removeItem(at: room.folder) }
        let path = try room.file("pot.blend")
        let made = try await room.views.made(of: path, home: nil, format: .usdz)
        try FileManager.default.removeItem(atPath: try #require(made.still))
        let again = try await room.views.made(of: path, home: nil, format: .usdz)
        #expect(room.runs == 2)
        #expect(again.still.map(FileManager.default.fileExists(atPath:)) == true)
    }

    @Test("a failure is said, held, and tried over only when it is asked for")
    func failures() async throws {
        for (work, failure) in [("exit 4", ModelViews.Failure.empty), ("exit 1", .unreadable)] {
            let room = try room(work)
            defer { try? FileManager.default.removeItem(at: room.folder) }
            let path = try room.file("pot.blend")
            for _ in 0..<2 {
                await #expect(throws: failure) { _ = try await room.views.made(of: path, home: nil, format: .usdz) }
            }
            #expect(room.runs == 1)
            await #expect(throws: failure) {
                _ = try await room.views.made(of: path, home: nil, format: .usdz, again: true)
            }
            #expect(room.runs == 2)
            #expect(try room.made().isEmpty)
        }
    }

    @Test("without Blender a viewer's own format is shown as it is, and nothing else")
    func noBlender() async throws {
        let room = try room(nil)
        defer { try? FileManager.default.removeItem(at: room.folder) }
        let own = try room.file("pot.usdz")
        let made = try await room.views.made(of: own, home: nil, format: .usdz)
        #expect(made.model == own && made.still == nil)
        await #expect(throws: ModelViews.Failure.noBlender) {
            _ = try await room.views.made(of: own, home: nil, format: .glb)
        }
        await #expect(throws: ModelViews.Failure.noBlender) {
            _ = try await room.views.made(of: room.file("pot.blend"), home: nil, format: .usdz)
        }
        let broken = try self.room("exit 1")
        defer { try? FileManager.default.removeItem(at: broken.folder) }
        let shown = try await broken.views.made(of: broken.file("pot.glb"), home: nil, format: .glb)
        #expect(shown.model.hasSuffix("pot.glb"))
    }

    @Test("the real Blender leaves a picture, both copies and each object's own name")
    func real() async throws {
        guard let command = Blender.command() else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("two parts.blend").path
        let build = """
            import bpy
            bpy.ops.wm.read_factory_settings(use_empty=True)
            bpy.ops.mesh.primitive_cube_add(); bpy.context.object.name = 'Tea Box'
            bpy.ops.mesh.primitive_torus_add(location=(0, 0, 2)); bpy.context.object.name = 'Käsi'
            bpy.ops.wm.save_as_mainfile(filepath=r'\(path)')
            """
        let built = await CommandRunner.run(
            command[0], Array(command.dropFirst()) + ["-b", "--factory-startup", "--python-expr", build],
            directory: nil, timeout: 60)
        try #require(FileManager.default.fileExists(atPath: path), "\(built.output)")
        let views = ModelViews(directory: folder.appendingPathComponent("models"))
        let made = try await views.made(of: path, home: nil, format: .usdz)
        #expect(Set((made.info.names ?? [:]).values) == ["Tea Box", "Käsi"])
        #expect(made.info.parts == 2 && made.info.clear == true && made.info.camera != nil)
        let still = try #require(made.still.flatMap(FileManager.default.contents(atPath:)))
        #expect(still.count > 10_000 && still.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        let glb = try await views.made(of: path, home: nil, format: .glb)
        #expect(FileManager.default.contents(atPath: glb.model)?.starts(with: Array("glTF".utf8)) == true)
    }
}
