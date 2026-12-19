import Testing
import Foundation
@testable import HearthKit

@Suite("ProjectRegistry")
struct ProjectRegistryTests {
    private func makeProjectDir(_ files: [String: String]) throws -> URL {
        let dir = try makeTempDir("project")
        for (name, contents) in files {
            try contents.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        return dir
    }

    @Test("discovers process-compose.yaml and its override")
    func discoversWithOverride() throws {
        let dir = try makeProjectDir(["process-compose.yaml": "processes: {}", "process-compose.override.yaml": "processes: {}"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(ProjectRegistry.discoverConfigFiles(in: dir) == ["process-compose.yaml", "process-compose.override.yaml"])
    }

    @Test("ignores a Docker compose.yaml but takes one that declares processes")
    func composeYamlDisambiguation() throws {
        let docker = try makeProjectDir(["compose.yaml": "services:\n  web: {}"])
        defer { try? FileManager.default.removeItem(at: docker) }
        #expect(ProjectRegistry.discoverConfigFiles(in: docker).isEmpty)
        let pc = try makeProjectDir(["compose.yaml": "version: \"0.5\"\nprocesses:\n  web: {}"])
        defer { try? FileManager.default.removeItem(at: pc) }
        #expect(ProjectRegistry.discoverConfigFiles(in: pc) == ["compose.yaml"])
    }

    @Test("registers, resolves, re-registers in place, persists, unregisters")
    func lifecycle() async throws {
        let dir = try makeProjectDir(["process-compose.yml": "processes: {}"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileManager.default.temporaryDirectory.appendingPathComponent("registry-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: store) }

        let registry = try ProjectRegistry(storeURL: store)
        let entry = try await registry.register(directory: dir)
        #expect(entry.configFiles == ["process-compose.yml"])
        #expect(entry.configFilePaths == [dir.standardizedFileURL.appendingPathComponent("process-compose.yml").path])

        let again = try await registry.register(directory: dir, namespaces: ["jobs"])
        #expect(again.id == entry.id)
        #expect(await registry.all().count == 1)

        let context = try #require(await registry.resolve(id: entry.id))
        #expect(context.namespaces == ["jobs"])

        let reloaded = try ProjectRegistry(storeURL: store)
        #expect(await reloaded.entry(id: entry.id)?.name == dir.lastPathComponent)

        try FileManager.default.removeItem(at: dir)
        #expect(await reloaded.resolve(id: entry.id) == nil)
        #expect(await reloaded.entry(id: entry.id)?.isOrphaned == true)

        try await reloaded.unregister(id: entry.id)
        #expect(await reloaded.all().isEmpty)
    }

    @Test("refreshAll forgets projects whose folder was deleted")
    func prunesDeletedFolders() async throws {
        let kept = try makeProjectDir(["process-compose.yml": "processes: {}\n"])
        defer { try? FileManager.default.removeItem(at: kept) }
        let deleted = try makeProjectDir(["process-compose.yml": "processes: {}\n"])
        let store = FileManager.default.temporaryDirectory.appendingPathComponent("registry-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: store) }

        let registry = try ProjectRegistry(storeURL: store)
        let keptEntry = try await registry.register(directory: kept)
        try await registry.register(directory: deleted)
        try FileManager.default.removeItem(at: deleted)

        #expect(await registry.refreshAll().map(\.id) == [keptEntry.id])
        #expect(try await ProjectRegistry(storeURL: store).all().map(\.id) == [keptEntry.id])
    }

    @Test("refuses a folder with no config file")
    func noConfig() async throws {
        let dir = try makeProjectDir([:])
        defer { try? FileManager.default.removeItem(at: dir) }
        let registry = try ProjectRegistry(storeURL: FileManager.default.temporaryDirectory.appendingPathComponent("r-\(UUID().uuidString).json"))
        await #expect(throws: ProjectRegistryError.self) { try await registry.register(directory: dir) }
    }

    @Test("adopting a discovered server keeps its files relative to its working directory")
    func adoption() throws {
        let invocation = try #require(ServerInvocation.parse(
            pid: 1,
            argv: ["process-compose", "up", "-f", "pc.yaml", "-f", "../shared/base.yaml", "-e", ".env"],
            environment: [:],
            workingDirectory: "/work/app",
            temporaryDirectory: "/tmp"
        ))
        let adoption = try #require(HearthStore.adoption(for: invocation))
        #expect(adoption.directory.path == "/work/app")
        #expect(adoption.configFiles == ["pc.yaml", "../shared/base.yaml"])
        #expect(adoption.envFiles == [".env"])

        let bare = try #require(ServerInvocation.parse(pid: 1, argv: ["process-compose"], environment: [:], workingDirectory: "/work/app", temporaryDirectory: "/tmp"))
        #expect(HearthStore.adoption(for: bare)?.configFiles == nil)
        #expect(HearthStore.relativePath(of: "/work/app", to: "/work/app") == ".")
    }

    @Test("a server whose socket file was deleted is stopped by pid")
    func orphanedServer() throws {
        let socket = try #require(ServerInvocation.parse(
            pid: 4242,
            argv: ["process-compose", "-U", "-u", "/gone/.stack/pc.sock", "up"],
            environment: [:],
            workingDirectory: "/gone",
            temporaryDirectory: "/tmp"
        ))
        #expect(HearthStore.orphanedPID(of: socket, fileExists: { _ in false }) == 4242)
        #expect(HearthStore.orphanedPID(of: socket, fileExists: { _ in true }) == nil)

        let tcp = try #require(ServerInvocation.parse(pid: 4242, argv: ["process-compose", "up"], environment: [:], workingDirectory: "/gone", temporaryDirectory: "/tmp"))
        #expect(HearthStore.orphanedPID(of: tcp, fileExists: { _ in false }) == nil)
    }
}
