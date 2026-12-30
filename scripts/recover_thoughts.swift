import Darwin
import Foundation

// Run only on an offline copy. The app and journal format remain unchanged.
@main
struct RecoverThoughts {
    static func main() {
        guard CommandLine.arguments.count == 3, let owner = UUID(uuidString: CommandLine.arguments[2]) else {
            fputs("Usage: recover-thoughts SOURCE_DIRECTORY OWNER_UUID\n", stderr)
            exit(2)
        }
        do {
            let source = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath()
            var store = ThoughtStore(owner: owner, directory: source)
            guard try FileManager.default.contentsOfDirectory(atPath: store.journal.path).contains("0.json") else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            let records = try store.read()
            guard !records.isEmpty, source.path != "/" else { throw CocoaError(.fileReadCorruptFile) }

            // mkdir exclusively creates a private sibling. Never reuse a destination.
            let output = source.deletingLastPathComponent()
                .appendingPathComponent("thought-snapshot-" + UUID().uuidString, isDirectory: true)
            guard mkdir(output.path, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
            umask(0o077)
            let pending = output.appendingPathComponent(".partial")
            defer { try? FileManager.default.removeItem(at: pending) }
            try JSONEncoder().encode(records).write(to: pending, options: [.withoutOverwriting, .completeFileProtection])
            let decoded = try JSONDecoder().decode([ThoughtRecord].self, from: Data(contentsOf: pending))
            guard decoded == records else { throw CocoaError(.fileReadCorruptFile) }
            let snapshot = output.appendingPathComponent(store.file.lastPathComponent)
            try FileManager.default.moveItem(at: pending, to: snapshot)
            print(snapshot.path)
        } catch {
            fputs("Recovery failed. Check the offline copy, account UUID, nonempty history and directory permissions.\n", stderr)
            exit(1)
        }
    }
}
