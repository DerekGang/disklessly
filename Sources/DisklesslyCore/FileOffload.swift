import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The small file left where an offloaded file or folder was: `Name.ext.disklessly`.
/// It holds everything `disklessly fetch` needs, so it still works after the local registry is gone.
public struct FilePlaceholder: Codable, Equatable {
    public enum Kind: String, Codable { case file, folder }

    public static let schemaV1 = "file/1"
    public static let fileExtension = "disklessly"
    /// Uniform type exported by Disklessly.app for the placeholder.
    public static let typeIdentifier = "io.github.s546126.disklessly.placeholder"
    /// Finder tag added to the placeholder.
    public static let finderTag = "Disklessly"

    public var schema: String
    public var id: String
    public var kind: Kind
    /// The original name (`Movie.mov`, `Old Project`), restored next to the placeholder.
    public var name: String
    /// Logical bytes of the original (a folder: sum of its files).
    public var size: UInt64
    /// Object in the repo: `files/objects/<sha256>.bin` or `.tar.zst`.
    public var object: String
    /// `none` for a file stored as is, `tar+zstd` for a folder.
    public var codec: String
    /// SHA-256 and size of the repo object.
    public var sha256: String
    public var storedSize: UInt64
    public var repoId: String?
    public var originalPath: String
    public var createdAt: Date
    public var modifiedAt: Date?
    public var posixPermissions: Int?
    public var device: String?

    public init(id: String, kind: Kind, name: String, size: UInt64, object: String, codec: String, sha256: String, storedSize: UInt64, repoId: String?, originalPath: String, createdAt: Date, modifiedAt: Date? = nil, posixPermissions: Int? = nil, device: String? = nil) {
        self.schema = Self.schemaV1
        self.id = id; self.kind = kind; self.name = name; self.size = size; self.object = object; self.codec = codec
        self.sha256 = sha256; self.storedSize = storedSize; self.repoId = repoId; self.originalPath = originalPath
        self.createdAt = createdAt; self.modifiedAt = modifiedAt; self.posixPermissions = posixPermissions; self.device = device
    }

    public static func objectPath(sha256: String, kind: Kind) -> String {
        "files/objects/\(sha256.lowercased()).\(kind == .folder ? "tar.zst" : "bin")"
    }

    public static func chunkedObjectPath(sha256: String) -> String {
        ChunkedObjectManifest.manifestPath(sha256: sha256)
    }

    public var isChunked: Bool {
        codec.hasSuffix("+chunks") || object.hasSuffix(".chunks.json")
    }

    /// `/a/Movie.mov` -> `/a/Movie.mov.disklessly`.
    public static func placeholderURL(for original: URL) -> URL {
        original.deletingLastPathComponent().appendingPathComponent(original.lastPathComponent + "." + fileExtension)
    }

    public func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> FilePlaceholder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let placeholder: FilePlaceholder
        do { placeholder = try decoder.decode(FilePlaceholder.self, from: data) }
        catch { throw DisklesslyError.usage("not a Disklessly placeholder (\(error.localizedDescription))") }
        try placeholder.validate()
        return placeholder
    }

    public static func read(_ url: URL) throws -> FilePlaceholder {
        guard url.pathExtension == fileExtension else { throw DisklesslyError.usage("\(url.path) is not a .\(fileExtension) placeholder") }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size < 1 << 20 else { throw DisklesslyError.usage("\(url.path) is not a Disklessly placeholder") }
        return try decode(Data(contentsOf: url))
    }

    public func validate() throws {
        guard schema == Self.schemaV1 else { throw DisklesslyError.unsupported("placeholder schema \(schema) is newer than this Disklessly; update it") }
        guard FileOffloadPolicy.isPlainName(id) else { throw DisklesslyError.integrity("placeholder has an unsafe id: \(id)") }
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        guard sha256.count == 64, sha256.unicodeScalars.allSatisfy(hex.contains) else { throw DisklesslyError.integrity("placeholder has a malformed sha256") }
        guard FileOffloadPolicy.isPlainName(name) else { throw DisklesslyError.integrity("placeholder has an unsafe name: \(name)") }
        if isChunked {
            guard object == Self.chunkedObjectPath(sha256: sha256) else { throw DisklesslyError.integrity("placeholder names an unexpected repo object: \(object)") }
            guard codec == (kind == .folder ? "tar+zstd+chunks" : "none+chunks") else { throw DisklesslyError.unsupported("placeholder codec \(codec) is not supported") }
        } else {
            guard object == Self.objectPath(sha256: sha256, kind: kind) else { throw DisklesslyError.integrity("placeholder names an unexpected repo object: \(object)") }
            guard codec == (kind == .folder ? "tar+zstd" : "none") else { throw DisklesslyError.unsupported("placeholder codec \(codec) is not supported") }
        }
    }
}

/// Which paths may be offloaded, and which the large-file scan never lists.
public enum FileOffloadPolicy {
    /// Package-manager stores, build output and tool folders. A folder with one of these names is skipped whole.
    public static let skippedFolderNames: Set<String> = [
        "node_modules", "bower_components", ".git", ".hg", ".svn", "Pods", "Carthage", "DerivedData", ".build",
        "__pycache__", ".venv", "venv", ".tox", ".gradle", ".m2", ".cargo", ".rustup", "target", ".npm", ".pnpm-store",
        ".yarn", ".cache", "site-packages", "vendor", ".terraform", ".next", ".nuxt",
    ]
    /// Bundles that belong to an app's live library or are a VM disk. They are never offloaded as a whole.
    public static let skippedExtensions: Set<String> = [
        "app", "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "photolibrary", "aplibrary", "migratedphotolibrary",
        "vmwarevm", "pvm", "utm", "vbox", "vdi", "vmdk", "qcow2", "hdd", "hds", "sparsebundle", "sparseimage",
        "icloud", "download", "crdownload", "part", "partial", FilePlaceholder.fileExtension,
    ]
    /// Names that are a running VM's disk even without one of the extensions above.
    public static let skippedFileNames: Set<String> = ["Docker.raw", "Docker.qcow2", "data.img", "disk.img", ".DS_Store"]
    /// Folders under the home folder that are never scanned or offloaded. `Library` holds app data
    /// (Apple `container` images, Docker, caches) that only its own app can manage.
    public static let skippedHomeChildren: Set<String> = ["Library", "Applications", ".Trash", "Public"]

    /// A single path component that is safe to recreate next to the placeholder.
    public static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    /// Why `path` may not be offloaded, or nil. `path` is absolute and standardized.
    /// `protected` holds Disklessly's own repo, cache and state folders.
    public static func refusal(path: String, home: String, protected: [String], isDirectory: Bool, isSymlink: Bool) -> String? {
        let p = (path as NSString).standardizingPath
        let h = (home as NSString).standardizingPath
        func inside(_ root: String) -> Bool {
            let r = (root as NSString).standardizingPath
            return !r.isEmpty && (p == r || p.hasPrefix(r.hasSuffix("/") ? r : r + "/"))
        }
        if isSymlink { return "is a symbolic link; offload what it points to instead" }
        if p.hasSuffix("." + FilePlaceholder.fileExtension) { return "is already a Disklessly placeholder" }
        guard p.hasPrefix(h + "/") else { return "is outside your home folder" }
        let rest = p.dropFirst(h.count + 1).split(separator: "/").map(String.init)
        guard let top = rest.first else { return "is your home folder" }
        if skippedHomeChildren.contains(top) { return "is inside ~/\(top), which apps manage themselves" }
        if rest.count == 1, ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"].contains(top) {
            return "is a standard folder; offload what is inside it instead"
        }
        for component in rest.dropLast() {
            if (component as NSString).pathExtension.lowercased() == "app" { return "is inside an app bundle" }
        }
        if let last = rest.last {
            let ext = (last as NSString).pathExtension.lowercased()
            if ext == "app" { return "is an app; use `disklessly pack` for apps" }
            if skippedExtensions.contains(ext) { return "is a .\(ext) item that its app or VM manages" }
        }
        if protected.contains(where: { inside($0) || (($0 as NSString).standardizingPath).hasPrefix(p + "/") }) {
            return "holds Disklessly's own repo, cache or state"
        }
        _ = isDirectory
        return nil
    }

    /// Why `path` may not be moved to the Trash from the dashboard/CLI, or nil.
    /// Keeps all offload safeguards, while allowing direct removal of app caches under
    /// `~/Library/Caches/<item>` (excluding system/Apple and Disklessly caches) and
    /// explicit rebuildable tool caches such as DerivedData or pnpm store.
    public static func trashRefusal(path: String, home: String, protected: [String], isDirectory: Bool, isSymlink: Bool, extraAllowedRelativePaths: [String] = []) -> String? {
        let p = (path as NSString).standardizingPath
        let h = (home as NSString).standardizingPath
        func inside(_ root: String) -> Bool {
            let r = (root as NSString).standardizingPath
            return !r.isEmpty && (p == r || p.hasPrefix(r.hasSuffix("/") ? r : r + "/"))
        }
        if isSymlink { return "is a symbolic link; delete what it points to instead" }
        if p.hasSuffix("." + FilePlaceholder.fileExtension) { return "is already a Disklessly placeholder" }
        guard p.hasPrefix(h + "/") else { return "is outside your home folder" }
        let rest = p.dropFirst(h.count + 1).split(separator: "/").map(String.init)
        guard let top = rest.first else { return "is your home folder" }
        if protected.contains(where: { inside($0) || (($0 as NSString).standardizingPath).hasPrefix(p + "/") }) {
            return "holds Disklessly's own repo, cache or state"
        }
        if top == "Library" {
            let rel = rest.joined(separator: "/")
            let isProtectedCache = rest.count >= 3 && rest[1] == "Caches" && (rest[2] == "Disklessly" || rest[2] == "256isenough")
            if isProtectedCache {
                return "holds Disklessly's own repo, cache or state"
            }
            if rest.count >= 3 && rest[1] == "Caches" {
                let cacheChild = rest[2]
                let criticalCaches: Set<String> = ["CloudKit", "FamilyCircle", "GeoServices", "PassKit", "Disklessly", "256isenough"]
                if cacheChild.hasPrefix("com.apple.") || criticalCaches.contains(cacheChild) {
                    return "is a system or Disklessly cache"
                }
            } else {
                let allowedExtra = extraAllowedRelativePaths.contains { extra in
                    let normExtra = extra.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    return !normExtra.isEmpty && (rel == normExtra || rel.hasPrefix(normExtra + "/"))
                }
                if !allowedExtra {
                    return "is inside ~/Library, which apps manage themselves"
                }
            }
        } else if skippedHomeChildren.contains(top) {
            return "is inside ~/\(top), which apps manage themselves"
        }
        if rest.count == 1, ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"].contains(top) {
            return "is a standard folder; delete what is inside it instead"
        }
        for component in rest.dropLast() {
            if (component as NSString).pathExtension.lowercased() == "app" { return "is inside an app bundle" }
        }
        if let last = rest.last {
            let ext = (last as NSString).pathExtension.lowercased()
            if ext == "app" { return "is an app; use `disklessly pack` for apps" }
            if skippedExtensions.contains(ext) { return "is a .\(ext) item that its app or VM manages" }
        }
        _ = isDirectory
        return nil
    }

    /// The scan skips this folder and everything below it.
    public static func skipsFolder(name: String) -> Bool {
        skippedFolderNames.contains(name) || skippedExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// The scan never lists this file.
    public static func skipsFile(name: String) -> Bool {
        if skippedFileNames.contains(name) { return true }
        if name.hasPrefix(".") && name.hasSuffix(".icloud") { return true }
        return skippedExtensions.contains((name as NSString).pathExtension.lowercased())
    }
}

/// Offloaded files this Mac knows about: `<stateDir>/files/offloaded.json`.
/// The placeholder is the source of truth; this list counts toward the free limit and lists them.
public struct OffloadedFileRecord: Codable, Equatable {
    public var id: String
    public var placeholderPath: String
    public var name: String
    public var kind: FilePlaceholder.Kind
    public var size: UInt64
    public var object: String
    public var createdAt: Date
    /// When bounded discovery could not prove either where a moved placeholder went
    /// or that it was deleted, do not repeat the same home scan on every status call.
    public var discoveryDeferredUntil: Date?
    /// True when the deferred attempt stopped on an incomplete scan. A later link-count
    /// transition can still force a fresh attempt when the previous scan was complete.
    public var discoveryIncomplete: Bool?
    public init(id: String, placeholderPath: String, name: String, kind: FilePlaceholder.Kind, size: UInt64, object: String, createdAt: Date, discoveryDeferredUntil: Date? = nil, discoveryIncomplete: Bool? = nil) {
        self.id = id; self.placeholderPath = placeholderPath; self.name = name; self.kind = kind; self.size = size; self.object = object; self.createdAt = createdAt
        self.discoveryDeferredUntil = discoveryDeferredUntil
        self.discoveryIncomplete = discoveryIncomplete
    }
}

public enum OffloadedFileRegistry {
    public static func url(stateDir: String) -> URL {
        URL(fileURLWithPath: stateDir).appendingPathComponent("files/offloaded.json")
    }

    /// A private hard link to the placeholder inode. It is not another user-visible
    /// copy: the link count tells us whether the visible placeholder still has a
    /// directory entry, even after it was moved outside the bounded discovery roots.
    static func ledgerURL(stateDir: String, id: String) -> URL {
        URL(fileURLWithPath: stateDir).appendingPathComponent("files/links").appendingPathComponent("\(id).\(FilePlaceholder.fileExtension)")
    }

    private static let discoveryRetryDelay: TimeInterval = 5 * 60

    public static func load(stateDir: String) -> [OffloadedFileRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url(stateDir: stateDir)),
              let records = try? decoder.decode([OffloadedFileRecord].self, from: data) else { return [] }
        return records
    }

    /// Records whose placeholder is still on disk. A placeholder's stable id is its
    /// identity. The private hard link in `files/links` is an additional cheap proof:
    /// moving a placeholder to any same-volume home directory leaves its link count at
    /// two, while deleting the visible name leaves only the private link. A moved
    /// placeholder therefore keeps its record even when it is outside the bounded
    /// discovery roots. Discovery is still used to learn the new path; when it cannot
    /// prove an answer, the record is kept and the next attempt is deferred.
    ///
    /// `roots` are home roots, not arbitrary filesystem roots. Discovery is deliberately
    /// bounded to the standard home folders and the top-level roots of known records;
    /// status and license checks must not walk the whole home tree.
    public static func live(stateDir: String, roots: [String] = []) -> [OffloadedFileRecord] {
        let records = load(stateDir: stateDir)
        guard !records.isEmpty else { return [] }

        let now = Date()
        let inspections = records.map { inspectPlaceholder($0.placeholderPath, id: $0.id) }
        let ledgers = records.indices.map { index -> LedgerInspection in
            guard case .absent = inspections[index] else { return .unused }
            return inspectLedger(stateDir: stateDir, id: records[index].id)
        }
        var needsDiscovery = false
        for index in records.indices {
            switch inspections[index] {
            case .live(let path):
                _ = ensureLedgerLink(stateDir: stateDir, id: records[index].id, placeholderPath: path, verifySource: false)
            case .unavailable:
                break
            case .absent:
                switch ledgers[index] {
                case .linked(let linkCount):
                    let deferred = records[index].discoveryDeferredUntil.map { $0 > now } ?? false
                    let incomplete = records[index].discoveryIncomplete == true
                    if !deferred || (linkCount == 1 && !incomplete) { needsDiscovery = true }
                case .absent:
                    let deferred = records[index].discoveryDeferredUntil.map { $0 > now } ?? false
                    let incomplete = records[index].discoveryIncomplete == true
                    if !deferred || !incomplete { needsDiscovery = true }
                case .unavailable:
                    let deferred = records[index].discoveryDeferredUntil.map { $0 > now } ?? false
                    if !deferred { needsDiscovery = true }
                case .unused:
                    needsDiscovery = true
                }
            }
        }
        if !needsDiscovery {
            return records
        }

        let search = managedDiscoveryRoots(records: records, roots: roots)
        let coveredRoots = search.roots + search.absentRoots
        let candidates = placeholderPathsByID(roots: search.roots)
        let complete = search.complete && candidates.complete
        var moves: [String: String] = [:]
        var deferred: [String: Date] = [:]
        var incomplete: [String: Bool] = [:]
        var missingIDs = Set<String>()
        var seenIDs = Set<String>()
        var live: [OffloadedFileRecord] = []
        for (index, var record) in records.enumerated() {
            guard seenIDs.insert(record.id).inserted else { continue }
            switch inspections[index] {
            case .live(let path):
                record.placeholderPath = path
                record.discoveryDeferredUntil = nil
                record.discoveryIncomplete = nil
                live.append(record)
            case .unavailable:
                // A permission, read or malformed-placeholder error is not proof of
                // deletion. Keep the record and err on the side of counting it.
                live.append(record)
            case .absent:
                guard let moved = candidates.pathsByID[record.id]?.sorted().first(where: { $0 != record.placeholderPath }) else {
                    switch ledgers[index] {
                    case .linked(let linkCount) where linkCount > 1:
                        // The visible name is on the same volume but outside the
                        // bounded roots. The hard link proves it still exists.
                        record.discoveryDeferredUntil = now.addingTimeInterval(discoveryRetryDelay)
                        record.discoveryIncomplete = false
                        deferred[record.id] = record.discoveryDeferredUntil
                        incomplete[record.id] = false
                        live.append(record)
                    case .linked:
                        // Only the private ledger hard link remains on this volume
                        // (nlink <= 1), so the original inode has no visible links
                        // left anywhere. Once bounded discovery completes without
                        // errors and finds no copy, prune regardless of whether the
                        // original path is inside a scanned root.
                        if complete {
                            missingIDs.insert(record.id)
                        } else {
                            record.discoveryDeferredUntil = now.addingTimeInterval(discoveryRetryDelay)
                            record.discoveryIncomplete = true
                            deferred[record.id] = record.discoveryDeferredUntil
                            incomplete[record.id] = true
                            live.append(record)
                        }
                    case .absent:
                        // A legacy record created before link fences existed has no
                        // cheap proof of deletion. Only a complete, covered scan may
                        // prune it.
                        if complete, isCovered(record.placeholderPath, by: coveredRoots) {
                            missingIDs.insert(record.id)
                        } else {
                            record.discoveryDeferredUntil = now.addingTimeInterval(discoveryRetryDelay)
                            record.discoveryIncomplete = true
                            deferred[record.id] = record.discoveryDeferredUntil
                            incomplete[record.id] = true
                            live.append(record)
                        }
                    case .unavailable:
                        // A read error is not a deletion. Retry later.
                        record.discoveryDeferredUntil = now.addingTimeInterval(discoveryRetryDelay)
                        record.discoveryIncomplete = true
                        deferred[record.id] = record.discoveryDeferredUntil
                        incomplete[record.id] = true
                        live.append(record)
                    case .unused:
                        // This branch is only reachable when inspectPlaceholder
                        // said absent, so ledger inspection should have run.
                        record.discoveryDeferredUntil = now.addingTimeInterval(discoveryRetryDelay)
                        record.discoveryIncomplete = true
                        deferred[record.id] = record.discoveryDeferredUntil
                        incomplete[record.id] = true
                        live.append(record)
                    }
                    continue
                }
                record.placeholderPath = moved
                record.discoveryDeferredUntil = nil
                record.discoveryIncomplete = nil
                moves[record.id] = moved
                _ = ensureLedgerLink(stateDir: stateDir, id: record.id, placeholderPath: moved, verifySource: false)
                live.append(record)
            }
        }

        let liveIDs = Set(live.map(\.id))
        let staleIDs = missingIDs.subtracting(liveIDs)
        if !moves.isEmpty || !staleIDs.isEmpty || !deferred.isEmpty {
            let wrote = (try? update(stateDir: stateDir) { records in
                records.removeAll { staleIDs.contains($0.id) }
                for index in records.indices {
                    if let moved = moves[records[index].id] {
                        records[index].placeholderPath = moved
                        records[index].discoveryDeferredUntil = nil
                        records[index].discoveryIncomplete = nil
                    } else if let until = deferred[records[index].id] {
                        records[index].discoveryDeferredUntil = until
                        records[index].discoveryIncomplete = incomplete[records[index].id]
                    }
                }
            }) != nil
            if wrote {
                for id in staleIDs { removeLedgerLink(stateDir: stateDir, id: id) }
            }
        }
        return live
    }

    private enum PlaceholderInspection {
        case live(String)
        case absent
        case unavailable
    }

    private static func inspectPlaceholder(_ path: String, id: String) -> PlaceholderInspection {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return .absent }
            return .unavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return .absent }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        do {
            let placeholder = try FilePlaceholder.read(url)
            return placeholder.id == id ? .live(url.path) : .absent
        } catch {
            return .unavailable
        }
    }

    private enum LedgerInspection {
        case linked(UInt64)
        case absent
        case unavailable
        case unused
    }

    private static func inspectLedger(stateDir: String, id: String) -> LedgerInspection {
        guard FileOffloadPolicy.isPlainName(id) else { return .unavailable }
        let path = ledgerURL(stateDir: stateDir, id: id).path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return .absent }
            return .unavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return .unavailable }
        do {
            let placeholder = try FilePlaceholder.read(URL(fileURLWithPath: path))
            guard placeholder.id == id else { return .unavailable }
            return .linked(UInt64(info.st_nlink))
        } catch {
            return .unavailable
        }
    }

    @discardableResult
    private static func ensureLedgerLink(stateDir: String, id: String, placeholderPath: String, verifySource: Bool = true) -> Bool {
        guard FileOffloadPolicy.isPlainName(id) else { return false }
        let source = URL(fileURLWithPath: placeholderPath).standardizedFileURL
        let ledger = ledgerURL(stateDir: stateDir, id: id)

        var sourceInfo = stat()
        guard lstat(source.path, &sourceInfo) == 0, sourceInfo.st_mode & S_IFMT == S_IFREG else { return false }
        if verifySource {
            do {
                let placeholder = try FilePlaceholder.read(source)
                guard placeholder.id == id else { return false }
            } catch {
                return false
            }
        }

        var ledgerInfo = stat()
        let ledgerExists: Bool
        if lstat(ledger.path, &ledgerInfo) == 0 {
            guard ledgerInfo.st_mode & S_IFMT == S_IFREG else { return false }
            if ledgerInfo.st_dev == sourceInfo.st_dev, ledgerInfo.st_ino == sourceInfo.st_ino {
                return true
            }
            ledgerExists = true
        } else {
            guard errno == ENOENT || errno == ENOTDIR else { return false }
            ledgerExists = false
        }

        let dir = ledger.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return false
        }
        if !ledgerExists {
            if link(source.path, ledger.path) == 0 { return true }
            guard errno == EEXIST else { return false }
            guard lstat(ledger.path, &ledgerInfo) == 0, ledgerInfo.st_mode & S_IFMT == S_IFREG else { return false }
            if ledgerInfo.st_dev == sourceInfo.st_dev, ledgerInfo.st_ino == sourceInfo.st_ino {
                return true
            }
        }

        // The existing ledger points to a different inode (e.g. placeholder was copied
        // or restored onto a new inode). Atomically replace it with a sibling hard link
        // + rename so the fence tracks the live placeholder inode.
        let temp = dir.appendingPathComponent(".\(id).\(UUID().uuidString).tmp")
        guard link(source.path, temp.path) == 0 else {
            if errno == EXDEV, ledgerInfo.st_nlink <= 1 {
                _ = unlink(ledger.path)
            }
            return false
        }
        guard rename(temp.path, ledger.path) == 0 else {
            _ = unlink(temp.path)
            return false
        }
        return true
    }

    public static func removeLedgerLink(stateDir: String, id: String) {
        guard FileOffloadPolicy.isPlainName(id) else { return }
        _ = unlink(ledgerURL(stateDir: stateDir, id: id).path)
    }

    struct DiscoveryRoots {
        var roots: [String]
        var absentRoots: [String] = []
        var complete: Bool
    }

    private static let standardHomeChildren = ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"]

    /// The directories discovery may inspect: standard home folders plus the top-level
    /// roots of records we already know. This avoids a recursive walk of the home tree.
    static func managedDiscoveryRoots(records: [OffloadedFileRecord], roots: [String]) -> DiscoveryRoots {
        var result = Set<String>()
        var absent = Set<String>()
        var complete = true

        func addDirectory(_ url: URL) {
            let standardized = URL(fileURLWithPath: url.path).standardizedFileURL.path
            var info = stat()
            guard lstat(standardized, &info) == 0 else {
                if errno == ENOENT || errno == ENOTDIR {
                    absent.insert(standardized)
                } else {
                    complete = false
                }
                return
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { return }
            result.insert(standardized)
        }

        if roots.isEmpty {
            for record in records {
                addDirectory(URL(fileURLWithPath: record.placeholderPath).deletingLastPathComponent())
            }
        } else {
            for raw in roots {
                let home = URL(fileURLWithPath: raw).standardizedFileURL
                for name in standardHomeChildren {
                    let child = home.appendingPathComponent(name)
                    addDirectory(child)
                }
                for record in records {
                    let path = URL(fileURLWithPath: record.placeholderPath).standardizedFileURL.path
                    let prefix = home.path.hasSuffix("/") ? home.path : home.path + "/"
                    guard path.hasPrefix(prefix), path != home.path else { continue }
                    let rest = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: true)
                    guard rest.count >= 2,
                          let top = rest.first.map(String.init),
                          !top.hasPrefix("."),
                          !FileOffloadPolicy.skippedHomeChildren.contains(top),
                          !FileOffloadPolicy.skipsFolder(name: top) else { continue }
                    addDirectory(home.appendingPathComponent(top))
                }
            }
        }
        return DiscoveryRoots(roots: result.sorted(), absentRoots: absent.sorted(), complete: complete)
    }

    private struct PlaceholderDiscovery {
        var pathsByID: [String: [String]]
        var complete: Bool
    }

    private final class ScanState {
        var complete = true
    }

    private static func placeholderPathsByID(roots: [String]) -> PlaceholderDiscovery {
        let fm = FileManager.default
        let state = ScanState()
        var seenRoots: Set<String> = []
        var seenPaths: Set<String> = []
        var result: [String: [String]] = [:]
        for raw in roots {
            let root = URL(fileURLWithPath: raw).standardizedFileURL
            var rootInfo = stat()
            guard lstat(root.path, &rootInfo) == 0 else {
                if errno != ENOENT && errno != ENOTDIR { state.complete = false }
                continue
            }
            guard rootInfo.st_mode & S_IFMT == S_IFDIR else { continue }
            guard seenRoots.insert(root.path).inserted,
                  let walker = fm.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsPackageDescendants],
                    errorHandler: { _, _ in
                        state.complete = false
                        return true
                    }
                  ) else {
                state.complete = false
                continue
            }
            while let url = walker.nextObject() as? URL {
                let values: URLResourceValues?
                do {
                    values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                } catch {
                    state.complete = false
                    continue
                }
                guard let values else {
                    state.complete = false
                    continue
                }
                if values.isSymbolicLink == true {
                    if values.isDirectory == true { walker.skipDescendants() }
                    continue
                }
                if values.isDirectory == true {
                    if url.lastPathComponent == ".Trash" || FileOffloadPolicy.skipsFolder(name: url.lastPathComponent) {
                        walker.skipDescendants()
                    }
                    continue
                }
                guard url.pathExtension == FilePlaceholder.fileExtension,
                      seenPaths.insert(url.path).inserted else { continue }
                do {
                    let placeholder = try FilePlaceholder.read(url)
                    result[placeholder.id, default: []].append(url.path)
                } catch {
                    state.complete = false
                }
            }
        }
        return PlaceholderDiscovery(pathsByID: result, complete: state.complete)
    }

    private static func isCovered(_ path: String, by roots: [String]) -> Bool {
        let value = URL(fileURLWithPath: path).standardizedFileURL.path
        return roots.contains { root in
            value == root || value.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    private static let lock = NSLock()

    /// Read-modify-write under a process-wide lock; dashboard jobs run concurrently.
    public static func update(stateDir: String, _ change: (inout [OffloadedFileRecord]) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        var records = load(stateDir: stateDir)
        change(&records)
        // Establish the fence before committing the row. A crash in between leaves
        // an unreferenced private link, not a row whose placeholder has no proof.
        for record in records {
            _ = ensureLedgerLink(stateDir: stateDir, id: record.id, placeholderPath: record.placeholderPath)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let target = url(stateDir: stateDir)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(records).write(to: target, options: .atomic)
    }
}
