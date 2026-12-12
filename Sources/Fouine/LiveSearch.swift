import Foundation

/// Avec index (instantané, l'app indexe en arrière-plan) ou sans (le disque est parcouru à chaque recherche).
enum SearchMode: String, CaseIterable, Identifiable {
    case indexed = "Avec index (instantané)"
    case live = "Sans index (parcours direct)"
    var id: String { rawValue }
    static let defaultsKey = "modeRecherche"

    static var saved: SearchMode {
        UserDefaults.standard.string(forKey: defaultsKey) == "live" ? .live : .indexed
    }

    func save() {
        UserDefaults.standard.set(self == .live ? "live" : "indexed", forKey: SearchMode.defaultsKey)
    }
}

/// Correspondance d'un nom avec la requête, mêmes règles que la recherche dans l'index :
/// mots sans casse ni accents, jokers et expressions régulières sur le nom entier.
struct NameMatcher {
    private let tokens: [String]
    private let any: Bool
    private let regex: NSRegularExpression?

    init?(_ o: SearchOptions) {
        let tokens = o.tokens
        guard !tokens.isEmpty else { return nil }
        self.tokens = tokens
        any = o.op == .any
        switch o.op {
        case .regex:
            guard let r = try? NSRegularExpression(pattern: tokens[0], options: [.caseInsensitive]) else { return nil }
            regex = r
        case .wildcard:
            let pattern = NSRegularExpression.escapedPattern(for: tokens[0])
                .replacingOccurrences(of: "\\*", with: ".*")
                .replacingOccurrences(of: "\\?", with: ".")
            guard let r = try? NSRegularExpression(pattern: "^" + pattern + "$",
                                                   options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
            regex = r
        default:
            regex = nil
        }
    }

    func matches(_ name: String) -> Bool {
        if let regex {
            return regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
        }
        let hit: (String) -> Bool = { name.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        return any ? tokens.contains(where: hit) : tokens.allSatisfy(hit)
    }
}

/// Recherche sans index : parcourt le périmètre à chaque demande, en parallèle, et
/// signale les résultats au fil de l'eau. Plus lent que l'index, mais rien n'est stocké
/// et rien ne tourne en arrière-plan entre deux recherches.
///
/// Lecture des dossiers comme `FastScanner` (un appel `getattrlistbulk` par dossier,
/// plusieurs dossiers à la fois, une file par volume).
final class LiveSearch {
    private let o: SearchOptions
    private let token: CancelToken
    private let matcher: NameMatcher?
    /// Recherche dans les contenus : octets cherchés (déjà en minuscules si la casse est ignorée).
    private let needles: [[UInt8]]
    private let extensions: [String]
    private let since: Int64?
    private let minBytes: Int64?
    private let excluded: Set<String>

    private var queues: [dev_t: OperationQueue] = [:]
    private var volumeChecks: [dev_t: Bool] = [:]
    private let pending = DispatchGroup()
    private let lock = NSLock()
    private var buffer: [FileHit] = []
    private var found = 0
    private var dirsRead = 0
    private var nextID: Int64 = 0
    private var limitReached = false

    // Constantes de <sys/attr.h> et <sys/vnode.h>
    private static let cmnName: UInt32 = 0x0000_0001
    private static let cmnDevID: UInt32 = 0x0000_0002
    private static let cmnObjType: UInt32 = 0x0000_0008
    private static let cmnModTime: UInt32 = 0x0000_0400
    private static let cmnReturnedAttrs: UInt32 = 0x8000_0000
    private static let fileDataLength: UInt32 = 0x0000_0200
    private static let typeRegular: UInt32 = 1
    private static let typeDirectory: UInt32 = 2

    /// Dossiers jamais parcourus : doublon du volume de données, pseudo-fichiers,
    /// instantanés Time Machine, fichiers temporaires du système.
    static func excludedRoots(includeTechnical: Bool, bootVolumeOnly: Bool) -> [String] {
        var roots = [
            "/System/Volumes",
            "/dev",
            "/private/var/vm",
            "/Volumes/.timemachine",
            "/Volumes/com.apple.TimeMachine.localsnapshots",
        ]
        if !includeTechnical { roots += Noise.roots }
        if bootVolumeOnly { roots.append("/Volumes") }
        return roots
    }

    init?(options: SearchOptions, includeTechnical: Bool, token: CancelToken) {
        var o = options
        if o.target == .content { o.kind = .files }
        self.o = o
        self.token = token
        if o.target == .name {
            guard let m = NameMatcher(o) else { return nil }
            matcher = m
            needles = []
        } else {
            let fold = !o.caseSensitive
            needles = o.tokens.map { t in
                fold ? t.utf8.map { $0 >= 65 && $0 <= 90 ? $0 | 0x20 : $0 } : Array(t.utf8)
            }
            guard !needles.isEmpty else { return nil }
            matcher = nil
        }
        extensions = o.type.extensions.map { "." + $0 }
        since = o.date.since
        minBytes = o.size.minBytes
        excluded = Set(LiveSearch.excludedRoots(includeTechnical: includeTechnical, bootVolumeOnly: o.bootVolumeOnly))
        self.includeTechnical = includeTechnical
    }

    private let includeTechnical: Bool

    /// Parcourt le périmètre. `onProgress(nouveaux résultats, dossiers lus)` arrive sur le fil
    /// principal environ trois fois par seconde ; `onDone(limite atteinte)` à la fin, même après annulation.
    func start(onProgress: @escaping ([FileHit], Int) -> Void, onDone: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let root = self.o.scope ?? "/"
            var st = stat()
            if lstat(root, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                self.enqueue(path: root, dev: st.st_dev)
            }
            while self.pending.wait(timeout: .now() + 0.3) == .timedOut {
                self.flush(onProgress)
            }
            self.flush(onProgress)
            let capped = self.limitReached
            DispatchQueue.main.async { onDone(capped) }
        }
    }

    private var stopped: Bool {
        if token.isCancelled { return true }
        lock.lock()
        defer { lock.unlock() }
        return limitReached
    }

    private func flush(_ onProgress: @escaping ([FileHit], Int) -> Void) {
        lock.lock()
        let hits = buffer
        buffer.removeAll(keepingCapacity: true)
        let dirs = dirsRead
        lock.unlock()
        guard !token.isCancelled else { return }
        DispatchQueue.main.async { onProgress(hits, dirs) }
    }

    private func enqueue(path: String, dev: dev_t) {
        pending.enter()
        queue(for: dev).addOperation { [self] in
            if !stopped { scan(path: path, dev: dev) }
            pending.leave()
        }
    }

    private func queue(for dev: dev_t) -> OperationQueue {
        lock.lock()
        defer { lock.unlock() }
        if let known = queues[dev] { return known }
        let queue = OperationQueue()
        // Même réglage que l'indexation : au-delà de 8 fils par volume, les lectures se gênent.
        queue.maxConcurrentOperationCount = 8
        queue.qualityOfService = .userInitiated
        queues[dev] = queue
        return queue
    }

    /// Faut-il entrer dans le volume monté en `path` ? Non pour les volumes réseau
    /// (comme l'index) et pour les disques de sauvegarde Time Machine.
    private func shouldEnterVolume(_ path: String, dev: dev_t) -> Bool {
        lock.lock()
        if let known = volumeChecks[dev] {
            lock.unlock()
            return known
        }
        lock.unlock()
        var fs = statfs()
        let local = statfs(path, &fs) == 0 && (fs.f_flags & UInt32(MNT_LOCAL)) != 0
        let enter = local && !LiveSearch.isTimeMachineVolume(path)
        lock.lock()
        volumeChecks[dev] = enter
        lock.unlock()
        return enter
    }

    /// Disque de sauvegarde Time Machine : ancien format (Backups.backupdb) ou APFS
    /// (sauvegardes nommées « 2026-12-12-091500.backup », « .previous », « .inprogress »).
    static func isTimeMachineVolume(_ root: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: root + "/Backups.backupdb") { return true }
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return false }
        return names.contains { name in
            name.range(of: #"^\d{4}-\d{2}-\d{2}-\d{6}\.(backup|previous|inprogress)$"#,
                       options: .regularExpression) != nil
        }
    }

    private func passes(name: String, isDir: Bool, size: Int64, mtime: Int64) -> Bool {
        switch o.kind {
        case .all: break
        case .files: if isDir { return false }
        case .folders: if !isDir { return false }
        }
        if !o.includeHidden, name.hasPrefix(".") { return false }
        if !extensions.isEmpty {
            let lower = name.lowercased()
            if !extensions.contains(where: { lower.hasSuffix($0) }) { return false }
        }
        if let since, mtime < since { return false }
        if let minBytes, isDir || size < minBytes { return false }
        return true
    }

    private func record(_ hit: FileHit) {
        lock.lock()
        if found < SearchEngine.limit {
            buffer.append(hit)
            found += 1
        } else {
            limitReached = true
        }
        lock.unlock()
    }

    private func newID() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        nextID += 1
        return nextID
    }

    private func scan(path: String, dev: dev_t) {
        let fd = open(path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return }
        defer { close(fd) }

        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = LiveSearch.cmnReturnedAttrs | LiveSearch.cmnName | LiveSearch.cmnDevID
            | LiveSearch.cmnObjType | LiveSearch.cmnModTime
        request.fileattr = LiveSearch.fileDataLength

        let capacity = 128 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
        defer { buffer.deallocate() }

        let prefix = path == "/" ? "/" : path + "/"
        // Une seule chaîne de dossier partagée par tous les résultats du dossier.
        let dirKey = norm(prefix)
        let dirName = (path as NSString).lastPathComponent

        while !stopped {
            let count = getattrlistbulk(fd, &request, buffer, capacity, 0)
            if count <= 0 { break }
            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                var field = entry + 4
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size
                entry += length

                // Les attributs suivent dans l'ordre de leurs bits, uniquement s'ils sont rendus.
                guard returned.commonattr & LiveSearch.cmnName != 0 else { continue }
                let nameRef = field.loadUnaligned(as: attrreference_t.self)
                let rawName = String(cString: (field + Int(nameRef.attr_dataoffset))
                    .assumingMemoryBound(to: CChar.self))
                field += MemoryLayout<attrreference_t>.size

                var entryDev = dev
                if returned.commonattr & LiveSearch.cmnDevID != 0 {
                    entryDev = field.loadUnaligned(as: dev_t.self)
                    field += MemoryLayout<dev_t>.size
                }
                var type: UInt32 = 0
                if returned.commonattr & LiveSearch.cmnObjType != 0 {
                    type = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var mtime: Int64 = 0
                if returned.commonattr & LiveSearch.cmnModTime != 0 {
                    mtime = Int64(field.loadUnaligned(as: timespec.self).tv_sec)
                    field += MemoryLayout<timespec>.size
                }
                var size: Int64 = 0
                if returned.fileattr & LiveSearch.fileDataLength != 0 {
                    size = field.loadUnaligned(as: off_t.self)
                }

                let isDir = type == LiveSearch.typeDirectory
                let childPath = prefix + rawName
                if isDir {
                    if excluded.contains(childPath) { continue }
                    if entryDev != dev, !shouldEnterVolume(childPath, dev: entryDev) { continue }
                }

                let name = norm(rawName)
                if passes(name: name, isDir: isDir, size: size, mtime: mtime) {
                    let isHit: Bool
                    if let matcher {
                        isHit = matcher.matches(name)
                    } else {
                        isHit = type == LiveSearch.typeRegular && size > 0
                            && fileContains(path: childPath, needles: needles, fold: !o.caseSensitive,
                                            needAll: o.op != .any)
                    }
                    if isHit {
                        record(FileHit(id: newID(), dir: dirKey, name: name, size: isDir ? 0 : size,
                                       mtime: Date(timeIntervalSince1970: TimeInterval(mtime)), isDir: isDir))
                    }
                }

                // Sous-dossiers : on n'entre ni dans les invisibles, ni dans les paquets,
                // ni dans les dossiers techniques, sauf si les réglages le demandent.
                guard isDir else { continue }
                if !o.includeHidden, rawName.hasPrefix(".") { continue }
                if !o.includePackages,
                   packageExtensions.contains((rawName as NSString).pathExtension.lowercased()) { continue }
                if !includeTechnical, Noise.isContainer(name: rawName, parent: dirName) { continue }
                enqueue(path: childPath, dev: entryDev)
            }
        }
        lock.lock()
        dirsRead += 1
        lock.unlock()
    }
}
