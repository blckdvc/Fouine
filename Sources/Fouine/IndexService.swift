import Foundation
import CoreServices

enum IndexState: Equatable {
    case waiting
    case indexing(Int)
    /// Rafraîchissement différentiel en cours ; la recherche reste disponible.
    case refreshing
    case ready(Int)
    case failed(String)
    /// Recherche sans index choisie : rien n'est indexé ni surveillé.
    case off
}

/// Construit l'index du disque puis le tient à jour via FSEvents.
final class IndexService {
    static let supportDir: String = {
        let base = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true)[0]
        return base + "/Fouine"
    }()
    static let dbPath = supportDir + "/index.sqlite"

    /// Racine indexée et emplacement de la base (paramétrables pour les essais).
    let root: String
    let dbPath: String

    init(root: String = "/", dbPath: String = IndexService.dbPath) {
        self.root = root
        self.dbPath = dbPath
    }

    /// Appelé sur le fil principal.
    var onState: ((IndexState) -> Void)?
    /// Compte rendu d'un rafraîchissement (durée, dossiers modifiés). Appelé sur le fil principal.
    var onRefreshed: ((_ seconds: Double, _ changedDirs: Int) -> Void)?

    private let queue = DispatchQueue(label: "fouine.index", qos: .utility)
    private var store: IndexStore!
    private var watcher: Watcher?
    private var started = false
    private var lastCount = Date.distantPast
    private var lastResync = Date.distantPast
    private var resyncPending = false
    private let resyncInterval: TimeInterval = 600
    /// Parcours complet en cours, pour pouvoir l'interrompre depuis un autre fil.
    private let scannerLock = NSLock()
    private var activeScanner: FastScanner?

    /// Dossiers jamais indexés : doublon du volume de données, pseudo-fichiers,
    /// instantanés Time Machine, et notre propre base (sinon boucle d'événements).
    private lazy var excluded: [String] = makeExcluded()

    /// Volumes exclus montés (Time Machine, choix de l'utilisateur), relevés sur la file d'indexation.
    private lazy var excludedVolumes: [String] = VolumeExclusion.paths(from: VolumeExclusion.inventory()).skip

    private func makeExcluded() -> [String] {
        let always = [
            "/System/Volumes",
            "/dev",
            "/private/var/vm",
            "/Volumes/.timemachine",
            "/Volumes/com.apple.TimeMachine.localsnapshots",
            IndexService.supportDir,
        ] + excludedVolumes
        return includeTechnical ? always : always + Noise.roots
    }

    /// Indexer aussi le contenu des caches et dossiers techniques. Lu sur la file d'indexation.
    private var includeTechnical = UserDefaults.standard.bool(forKey: Noise.defaultsKey)

    /// Change le réglage et reconstruit l'index en conséquence.
    func setIncludeTechnical(_ on: Bool) {
        queue.async {
            guard on != self.includeTechnical else { return }
            self.includeTechnical = on
            self.excluded = self.makeExcluded()
            if self.store != nil { self.fullIndex() }
        }
    }

    func start() {
        queue.async {
            guard !self.started else { return }
            self.started = true
            do {
                try FileManager.default.createDirectory(
                    atPath: (self.dbPath as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true)
                self.store = try IndexStore(path: self.dbPath)
            } catch {
                self.publish(.failed("\(error)"))
                return
            }
            // Index construit avec l'autre réglage des dossiers techniques : on le refait.
            let built = self.store.meta("technique") == "1"
            if self.store.meta("indexed") == "1", built == self.includeTechnical {
                try? self.store.ensureDirIndex()
                try? self.store.enableTriggers()
                // Sauvegardes Time Machine ou volumes exclus indexés auparavant : on les retire.
                if self.applyVolumeExclusions(previous: nil) { return }
                self.publish(.ready(self.store.countFiles()))
                self.startWatcher()
            } else {
                self.fullIndex()
            }
        }
    }

    /// Arrête l'indexation et la surveillance du disque (recherche sans index).
    /// Un parcours complet en cours est interrompu ; l'index inachevé sera refait au prochain départ.
    func stop() {
        scannerLock.lock()
        activeScanner?.cancel()
        scannerLock.unlock()
        queue.async {
            self.watcher?.stop()
            self.watcher = nil
            self.store = nil
            self.started = false
            self.publish(.off)
        }
    }

    /// Efface la base de l'index pour libérer la place. Seulement une fois l'indexation arrêtée.
    func deleteIndex(completion: @escaping () -> Void) {
        queue.async {
            if !self.started {
                for suffix in ["", "-wal", "-shm"] {
                    try? FileManager.default.removeItem(atPath: self.dbPath + suffix)
                }
            }
            DispatchQueue.main.async(execute: completion)
        }
    }

    /// Volumes montés ou démontés, ou liste des volumes exclus modifiée.
    func volumesChanged() {
        queue.async {
            guard self.store != nil, self.store.meta("indexed") == "1" else {
                // Pas encore d'index : la liste servira au premier parcours.
                self.excludedVolumes = VolumeExclusion.paths(from: VolumeExclusion.inventory()).skip
                self.excluded = self.makeExcluded()
                return
            }
            if self.applyVolumeExclusions(previous: self.excludedVolumes) { return }
            self.publish(.ready(self.store.countFiles()))
        }
    }

    /// Relève les volumes exclus, retire leur contenu de l'index et indexe ceux qui ne le
    /// sont plus. `previous` : volumes exclus jusqu'ici (`nil` au lancement).
    /// Vrai si l'index a été reconstruit en entier (l'état « prêt » est alors déjà publié).
    @discardableResult
    private func applyVolumeExclusions(previous: [String]?) -> Bool {
        let (skip, purge) = VolumeExclusion.paths(from: VolumeExclusion.inventory())
        excludedVolumes = skip
        excluded = makeExcluded()

        // Sauvegardes repérées dans la base sur des disques aujourd'hui débranchés.
        let mounted = Set((FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? [])
            .map { norm($0.path) })
        var targets = Set(purge)
        for path in store.indexedTimeMachineVolumes() where !mounted.contains(path) { targets.insert(path) }
        let reincluded = Set(previous ?? []).subtracting(skip).filter { mounted.contains($0) }

        let stale = targets.filter { store.findDir(key: IndexStore.dirKey($0)) != nil }
        guard !stale.isEmpty || !reincluded.isEmpty else { return false }
        // Un disque Time Machine HFS+ garde une arborescence complète par sauvegarde : des
        // dizaines de millions d'entrées. Les supprimer une à une (index plein texte compris)
        // prendrait bien plus longtemps que de tout relire.
        if stale.reduce(0, { $0 + store.countTree($1) }) > 300_000 {
            NSLog("Fouine : volumes exclus volumineux, reconstruction de l'index")
            fullIndex()
            return true
        }
        publish(.refreshing)
        store.begin()
        for path in stale {
            NSLog("Fouine : volume exclu retiré de l'index : %@", path)
            store.deleteTree(path)
            let ns = path as NSString
            if let dirID = store.findDir(key: IndexStore.dirKey(ns.deletingLastPathComponent)) {
                store.deleteFile(dir: dirID, name: ns.lastPathComponent)
            }
        }
        for path in reincluded { apply(path, rescan: true) }
        store.commit()
        return false
    }

    func reindex() {
        queue.async {
            guard self.store != nil else { return }
            self.excludedVolumes = VolumeExclusion.paths(from: VolumeExclusion.inventory()).skip
            self.excluded = self.makeExcluded()
            self.fullIndex()
        }
    }

    /// Rafraîchit sans tout relire : seuls les dossiers dont la date a changé sont réexaminés.
    func refresh() {
        queue.async {
            guard self.store != nil, self.store.meta("indexed") == "1" else { return }
            self.differentialRefresh()
        }
    }

    /// macOS change la date d'un dossier dès qu'on y ajoute, supprime ou renomme une entrée.
    /// On compare donc la date de chaque dossier connu à celle enregistrée, et on ne relit
    /// que ceux qui diffèrent. La modification du contenu d'un fichier ne change pas la date
    /// de son dossier : elle relève du suivi FSEvents, pas de ce rafraîchissement.
    private func differentialRefresh() {
        guard store != nil else { return }   // indexation arrêtée entre-temps
        let started = Date()
        publish(.refreshing)
        let dirs = store.allDirs()

        // Vérification des dates en parallèle (8 tranches : au-delà, le noyau sature).
        let slices = 8
        let lock = NSLock()
        var changed: [(id: Int64, key: String, mtime: Int64)] = []
        var missing: [String] = []
        DispatchQueue.concurrentPerform(iterations: slices) { slice in
            var localChanged: [(id: Int64, key: String, mtime: Int64)] = []
            var localMissing: [String] = []
            var st = stat()
            var i = slice
            while i < dirs.count {
                let dir = dirs[i]
                i += slices
                let path = dir.key == "/" ? "/" : String(dir.key.dropLast())
                if lstat(path, &st) != 0 || (st.st_mode & S_IFMT) != S_IFDIR {
                    localMissing.append(path)
                } else if Int64(st.st_mtimespec.tv_sec) != dir.mtime {
                    localChanged.append((dir.id, dir.key, Int64(st.st_mtimespec.tv_sec)))
                }
            }
            lock.lock()
            changed.append(contentsOf: localChanged)
            missing.append(contentsOf: localMissing)
            lock.unlock()
        }

        store.begin()
        // Dossiers disparus (ou remplacés par un fichier) : les parents d'abord.
        for path in missing.sorted(by: { $0.count < $1.count }) where !isExcluded(path) {
            apply(path, rescan: false)
        }
        // Dossiers modifiés : on aligne la liste de leurs entrées directes.
        for dir in changed {
            let path = dir.key == "/" ? "/" : String(dir.key.dropLast())
            guard let onDisk = try? FileManager.default.contentsOfDirectory(atPath: path) else { continue }
            let diskNames = Set(onDisk.map(norm))
            let known = Set(store.names(in: dir.id))
            for name in known.subtracting(diskNames) { apply(dir.key + name, rescan: false) }
            for name in diskNames.subtracting(known) where !isExcluded(dir.key + name) {
                apply(dir.key + name, rescan: false)
            }
            store.setDirMtime(dir.id, dir.mtime)
        }
        store.commit()

        let seconds = Date().timeIntervalSince(started)
        let changedCount = changed.count + missing.count
        store.setMeta("refreshSeconds", String(format: "%.1f s, %d dossiers", seconds, changedCount))
        publish(.ready(store.countFiles()))
        DispatchQueue.main.async { self.onRefreshed?(seconds, changedCount) }
    }

    // MARK: Indexation complète

    private func fullIndex() {
        watcher?.stop()
        watcher = nil
        publish(.indexing(0))
        // Repère pris avant le parcours : tout ce qui change pendant sera rejoué ensuite.
        let eventID = FSEventsGetCurrentEventId()
        do {
            let started = Date()
            try store.clearAll()
            store.setBulkMode(true)
            defer { store.setBulkMode(false) }

            // Lecture du disque en parallèle ; une seule file écrit dans la base.
            let writer = DispatchQueue(label: "fouine.index.writer", qos: .utility)
            let slots = DispatchSemaphore(value: 512)   // borne la mémoire si l'écriture prend du retard
            let store = self.store!
            var count = 0
            var sinceCommit = 0
            let scanner = FastScanner(excluded: excluded, includeTechnical: includeTechnical) { batch in
                slots.wait()
                writer.async {
                    store.insertBulk(batch)
                    count += batch.entries.count
                    sinceCommit += batch.entries.count
                    if sinceCommit >= 50000 {
                        sinceCommit = 0
                        store.commit()
                        store.begin()
                        self.publish(.indexing(count))
                    }
                    slots.signal()
                }
            }
            scannerLock.lock()
            activeScanner = scanner
            scannerLock.unlock()
            defer {
                scannerLock.lock()
                activeScanner = nil
                scannerLock.unlock()
            }
            store.begin()
            scanner.run(root: root, rootID: store.ensureDir(root))
            writer.sync {}
            store.commit()
            // Interrompu par `stop()` : l'index reste marqué inachevé et sera refait au prochain départ.
            if scanner.isCancelled { return }
            let scanned = Date()
            publish(.indexing(count))

            try store.finishBulk()
            try store.enableTriggers()
            store.setMeta("lastEvent", String(eventID))
            store.setMeta("technique", includeTechnical ? "1" : "0")
            store.setMeta("indexed", "1")
            store.setMeta("indexSeconds", String(format: "parcours %.1f s, index %.1f s",
                                                 scanned.timeIntervalSince(started),
                                                 Date().timeIntervalSince(scanned)))
            publish(.ready(count))
            startWatcher()
        } catch {
            publish(.failed("\(error)"))
        }
    }

    /// Reprise d'un sous-arbre après un événement (le parcours complet passe par `FastScanner`).
    @discardableResult
    private func scanTree(_ root: String, full: Bool) -> Int {
        guard let cRoot = strdup(root) else { return 0 }
        defer { free(cRoot) }
        var argv: [UnsafeMutablePointer<CChar>?] = [cRoot, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return 0 }
        defer { fts_close(fts) }

        var count = 0
        while let ent = fts_read(fts) {
            let e = ent.pointee
            let info = Int32(e.fts_info)
            if info == FTS_DP || info == FTS_DNR || info == FTS_ERR || info == FTS_NS
                || info == FTS_DC || info == FTS_DOT { continue }
            guard let st = e.fts_statp?.pointee, let cPath = e.fts_path else { continue }
            let path = String(cString: cPath)
            let isDir = info == FTS_D

            let technical = isDir && !includeTechnical && Noise.isContainer(path: path)
            if isDir {
                if excluded.contains(path) {
                    fts_set(fts, ent, FTS_SKIP)
                    continue
                }
                // Dossier technique : on l'inscrit plus bas, sans y entrer.
                if technical { fts_set(fts, ent, FTS_SKIP) }
                // Changement de volume : on n'entre pas dans les volumes réseau.
                if e.fts_level > 0, let parentStat = e.fts_parent?.pointee.fts_statp?.pointee,
                   parentStat.st_dev != st.st_dev, !isLocalVolume(path) {
                    fts_set(fts, ent, FTS_SKIP)
                    continue
                }
            }

            let dirID: Int64
            let name: String
            if e.fts_level == 0 {
                if path == "/" {
                    ent.pointee.fts_number = Int(store.insertDir(key: "/", mtime: Int64(st.st_mtimespec.tv_sec)))
                    continue
                }
                let ns = norm(path) as NSString
                dirID = store.ensureDir(ns.deletingLastPathComponent)
                name = ns.lastPathComponent
            } else {
                dirID = Int64(e.fts_parent.pointee.fts_number)
                name = norm(String(cString: cPath + Int(e.fts_pathlen) - Int(e.fts_namelen)))
            }

            store.upsertFile(dir: dirID, name: name, size: isDir ? 0 : Int64(st.st_size),
                             mtime: Int64(st.st_mtimespec.tv_sec), isDir: isDir)
            if isDir, !technical {
                ent.pointee.fts_number = Int(store.insertDir(key: norm(path) + "/", mtime: Int64(st.st_mtimespec.tv_sec)))
            }

            count += 1
            if full, count % 20000 == 0 {
                store.commit()
                store.begin()
                publish(.indexing(count))
            }
        }
        return count
    }

    private func isLocalVolume(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        return (fs.f_flags & UInt32(MNT_LOCAL)) != 0
    }

    // MARK: Mise à jour en continu

    private func startWatcher() {
        let since = store.meta("lastEvent").flatMap { UInt64($0) }
            ?? UInt64(kFSEventStreamEventIdSinceNow)
        let w = Watcher { [weak self] events, lastID in
            self?.handle(events, lastID: lastID)
        }
        watcher = w
        w.start(path: root, since: since, queue: queue)
    }

    private func handle(_ events: [(path: String, flags: UInt32)], lastID: UInt64) {
        guard store != nil else { return }
        let historyDone = UInt32(kFSEventStreamEventFlagHistoryDone)
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        let renamed = UInt32(kFSEventStreamEventFlagItemRenamed)
        let dataPrefix = "/System/Volumes/Data"

        var lostFlags: UInt32 = 0
        var seen = Set<String>()
        store.begin()
        for event in events {
            if event.flags & historyDone != 0 { continue }
            var path = event.path
            if path.hasPrefix(dataPrefix + "/") { path.removeFirst(dataPrefix.count) }
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            path = norm(path)

            if path == root || path == "/" || path == dataPrefix {
                // Des événements ont été perdus (historique trop ancien, ou rafale que le
                // système a renoncé à détailler) : un rafraîchissement différentiel rattrape.
                if event.flags & mustScan != 0 { lostFlags |= event.flags }
                continue
            }
            if isExcluded(path) { continue }
            let rescan = event.flags & (mustScan | renamed) != 0
            if !seen.insert(path).inserted, !rescan { continue }
            apply(path, rescan: rescan)
        }
        store.setMeta("lastEvent", String(lastID))
        store.commit()

        if lostFlags != 0 {
            resync(flags: lostFlags)
        } else if Date().timeIntervalSince(lastCount) > 20 {
            lastCount = Date()
            publish(.ready(store.countFiles()))
        }
    }

    /// Rattrapage après une perte d'événements. Jamais de reconstruction complète ici : sur une
    /// machine active le système signale des pertes régulièrement, et reconstruire à chaque fois
    /// occupe le processeur en permanence. On relit seulement les dossiers dont la date a changé,
    /// et au plus une fois toutes les dix minutes.
    private func resync(flags: UInt32) {
        NSLog("Fouine : événements perdus (drapeaux 0x%x), rattrapage différentiel", flags)
        let wait = resyncInterval - Date().timeIntervalSince(lastResync)
        if wait <= 0 {
            lastResync = Date()
            differentialRefresh()
        } else if !resyncPending {
            resyncPending = true
            queue.asyncAfter(deadline: .now() + wait) {
                self.resyncPending = false
                self.lastResync = Date()
                self.differentialRefresh()
            }
        }
    }

    private func isExcluded(_ path: String) -> Bool {
        if !includeTechnical, Noise.isInside(path) { return true }
        return excluded.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Aligne l'index sur l'état réel de `path`.
    private func apply(_ path: String, rescan: Bool) {
        let ns = path as NSString
        let parent = ns.deletingLastPathComponent
        let name = ns.lastPathComponent
        let wasDir = store.findDir(key: path + "/") != nil

        var st = stat()
        guard lstat(path, &st) == 0 else {
            if let dirID = store.findDir(key: IndexStore.dirKey(parent)) {
                store.deleteFile(dir: dirID, name: name)
            }
            if wasDir { store.deleteTree(path) }
            return
        }

        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        if isDir, !wasDir || rescan {
            // Dossier nouveau, renommé ou signalé incomplet : on reprend son contenu.
            if wasDir { store.deleteTree(path) }
            scanTree(path, full: false)
            return
        }
        if !isDir, wasDir { store.deleteTree(path) }
        store.upsertFile(dir: store.ensureDir(parent), name: name,
                         size: isDir ? 0 : Int64(st.st_size),
                         mtime: Int64(st.st_mtimespec.tv_sec), isDir: isDir)
    }

    private func publish(_ state: IndexState) {
        DispatchQueue.main.async { self.onState?(state) }
    }
}
