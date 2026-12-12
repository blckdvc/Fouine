import AppKit
import SwiftUI

@MainActor
final class SearchModel: ObservableObject {
    /// Avec index, ou parcours direct du disque à chaque recherche (rien n'est indexé).
    @Published var mode = SearchMode.saved { didSet { modeChanged(oldValue) } }

    // Critères
    @Published var query = "" { didSet { optionsChanged() } }
    @Published var target = SearchTarget.name { didSet { targetChanged() } }
    @Published var kind = SearchKind.all { didSet { optionsChanged() } }
    @Published var op = SearchOperator.all { didSet { optionsChanged() } }
    @Published var caseSensitive = false
    @Published var scope: String? { didSet { optionsChanged() } }
    @Published var bootVolumeOnly = false { didSet { optionsChanged() } }
    @Published var typeFilter = TypeFilter.any { didSet { optionsChanged() } }
    @Published var dateFilter = DateFilter.any { didSet { optionsChanged() } }
    @Published var sizeFilter = SizeFilter.any { didSet { optionsChanged() } }
    @Published var includeHidden = true { didSet { optionsChanged() } }
    @Published var includePackages = false { didSet { optionsChanged() } }
    /// Contenu des caches et dossiers techniques : change ce qui est indexé, pas un simple filtre.
    @Published var includeTechnical = UserDefaults.standard.bool(forKey: Noise.defaultsKey) {
        didSet {
            guard includeTechnical != oldValue else { return }
            UserDefaults.standard.set(includeTechnical, forKey: Noise.defaultsKey)
            service.setIncludeTechnical(includeTechnical)
        }
    }

    // Résultats
    /// Liste triée affichée. `resultsVersion` change avec elle, pour que le tableau
    /// sache qu'il doit se recharger sans comparer des centaines de milliers de lignes.
    @Published private(set) var results: [FileHit] = []
    @Published private(set) var resultsVersion = 0
    /// Regroupe les dossiers avant les fichiers au lieu de les mélanger.
    @Published var foldersFirst = true { didSet { present(unsorted) } }
    /// Termes surlignés dans les noms (ceux de la dernière recherche par nom).
    @Published var highlightTokens: [String] = []
    @Published var searching = false
    @Published var searchInfo = ""
    /// Compte rendu du dernier rafraîchissement demandé, affiché quelques secondes.
    @Published private(set) var refreshNote = ""
    private var refreshNoteTimer: Timer?
    @Published var indexState = IndexState.waiting
    @Published var needsFullDiskAccess = false
    /// Facteur de zoom de l'interface (⌘+, ⌘-, ⌘0), mémorisé d'un lancement à l'autre.
    @Published private(set) var zoom: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: "zoom")
        return saved >= 0.7 && saved <= 2.0 ? saved : 1
    }() {
        didSet { UserDefaults.standard.set(Double(zoom), forKey: "zoom") }
    }

    func zoomIn() { zoom = min(2.0, (zoom * 1.1 * 100).rounded() / 100) }
    func zoomOut() { zoom = max(0.7, (zoom / 1.1 * 100).rounded() / 100) }
    func resetZoom() { zoom = 1 }
    @Published private(set) var indexSize = ""
    @Published private(set) var volumes: [Volume] = []
    /// Disques externes, avec ceux qui sont tenus hors de l'index (Time Machine, choix de l'utilisateur).
    @Published private(set) var exclusionVolumes: [VolumeExclusion.Volume] = []

    struct Volume: Identifiable {
        let name: String
        /// `nil` pour le volume de démarrage.
        let path: String?
        var id: String { path ?? "/" }
    }

    private let service = IndexService()
    private var engine: SearchEngine?
    private var generation = 0
    private var debounce: DispatchWorkItem?
    private var contentToken: CancelToken?
    private var accessTimer: Timer?

    // Tri : toujours hors du fil principal, pour ne jamais figer l'interface.
    private var unsorted: [FileHit] = []
    private var sortKey = SortKey.name
    private var ascending = true
    private var sortGeneration = 0
    private let sortQueue = DispatchQueue(label: "fouine.sort", qos: .userInitiated)

    init() {
        Database.discardIfOutdated(path: IndexService.dbPath)
        service.onState = { [weak self] state in
            MainActor.assumeIsolated {
                self?.indexState = state
                self?.refreshIndexSize()
            }
        }
        service.onRefreshed = { [weak self] seconds, changed in
            MainActor.assumeIsolated { self?.refreshed(seconds: seconds, changed: changed) }
        }
        refreshVolumes()
        loadExclusionVolumes()
        applyDemoArguments()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshVolumes()
                    self?.loadExclusionVolumes()
                    self?.service.volumesChanged()
                }
            }
        }
        if mode == .live { indexState = .off }
        if SearchModel.hasFullDiskAccess {
            startIndexing()
        } else {
            needsFullDiskAccess = true
            accessTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    if SearchModel.hasFullDiskAccess { self?.startIndexing() }
                }
            }
        }
    }

    // MARK: Mode de recherche

    private func modeChanged(_ old: SearchMode) {
        guard mode != old else { return }
        mode.save()
        cancelSearch()
        generation += 1
        highlightTokens = []
        present([])
        if mode == .live {
            service.stop()
            searchInfo = query.isEmpty ? "" : L("Appuyez sur Retour pour lancer la recherche")
        } else {
            searchInfo = ""
            indexState = .waiting
            if !needsFullDiskAccess { service.start() }
            optionsChanged()
        }
    }

    /// Efface l'index du disque (recherche sans index uniquement).
    func deleteIndex() {
        guard mode == .live else { return }
        refreshIndexSize()
        let alert = NSAlert()
        alert.messageText = L("Supprimer l'index ?")
        alert.informativeText = L("L'index (%@) est effacé du disque. Repasser en recherche avec index le reconstruira entièrement.", indexSize)
        alert.addButton(withTitle: L("Supprimer"))
        alert.addButton(withTitle: L("Annuler"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        engine = nil
        service.deleteIndex { [weak self] in
            MainActor.assumeIsolated { self?.refreshIndexSize() }
        }
    }

    // MARK: Accès complet au disque

    /// Ce fichier système n'est lisible qu'avec « Accès complet au disque ».
    static var hasFullDiskAccess: Bool {
        let fd = Darwin.open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        if fd >= 0 { close(fd) }
        return fd >= 0
    }

    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Accès accordé (ou ignoré) : l'indexation démarre, sauf en recherche sans index.
    func startIndexing() {
        accessTimer?.invalidate()
        accessTimer = nil
        needsFullDiskAccess = false
        if mode == .indexed { service.start() }
    }

    /// Place occupée sur disque par l'index (base et journal).
    private func refreshIndexSize() {
        var total: Int64 = 0
        for suffix in ["", "-wal"] {
            let attrs = try? FileManager.default.attributesOfItem(atPath: IndexService.dbPath + suffix)
            total += (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        indexSize = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }

    /// Reconstruction complète (secours).
    func reindex() { service.reindex() }

    var indexIsReady: Bool {
        if case .ready = indexState { return true }
        return false
    }

    /// Rafraîchissement différentiel : ne relit que les dossiers modifiés.
    /// Toujours une réponse visible, même quand l'index n'est pas encore prêt.
    func refresh() {
        guard indexIsReady else {
            showRefreshNote(L("L'index n'est pas encore prêt : réessayez à la fin de l'indexation"))
            return
        }
        // Affiché tout de suite : la vérification peut être trop brève pour voir l'état « en cours ».
        showRefreshNote(L("Vérification des changements…"), autoClear: false)
        service.refresh()
    }

    private func refreshed(seconds: Double, changed: Int) {
        let duration = seconds.formatted(.number.precision(.fractionLength(1)))
        showRefreshNote(changed == 0
            ? L("Index à jour — aucun changement trouvé (%@ s)", duration)
            : L("Index rafraîchi en %@ s — %@ dossiers modifiés", duration, changed.formatted()))
        // Les résultats affichés reflètent l'index rafraîchi.
        if changed > 0, target == .name, !query.isEmpty { runNameSearch() }
    }

    private func showRefreshNote(_ text: String, autoClear: Bool = true) {
        refreshNote = text
        refreshNoteTimer?.invalidate()
        refreshNoteTimer = nil
        guard autoClear else { return }
        refreshNoteTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshNote = "" }
        }
    }

    // MARK: Recherche

    var options: SearchOptions {
        SearchOptions(text: query, target: target, kind: kind, op: op, caseSensitive: caseSensitive,
                      scope: scope, bootVolumeOnly: bootVolumeOnly, type: typeFilter, date: dateFilter,
                      size: sizeFilter, includeHidden: includeHidden, includePackages: includePackages)
    }

    private func loadEngine() -> SearchEngine? {
        if engine == nil, FileManager.default.fileExists(atPath: IndexService.dbPath) {
            engine = try? SearchEngine(path: IndexService.dbPath)
        }
        return engine
    }

    /// Les noms se cherchent à la frappe ; les contenus, et tout ce qui se fait sans index,
    /// attendent la touche Retour (chaque frappe relancerait un parcours du disque).
    private func optionsChanged() {
        if mode == .live {
            if !canCancel { searchInfo = query.isEmpty ? "" : L("Appuyez sur Retour pour lancer la recherche") }
            return
        }
        guard target == .name else { return }
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.runNameSearch() }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func targetChanged() {
        cancelSearch()
        if mode == .live {
            generation += 1
            highlightTokens = []
            present([])
            searchInfo = query.isEmpty ? "" : L("Appuyez sur Retour pour lancer la recherche")
        } else if target == .name {
            optionsChanged()
        } else {
            generation += 1
            highlightTokens = []
            present([])
            searchInfo = query.isEmpty ? "" : L("Appuyez sur Retour pour chercher dans les contenus")
        }
    }

    func submit() {
        debounce?.cancel()
        if mode == .live { runLiveSearch() } else if target == .name { runNameSearch() } else { runContentSearch() }
    }

    /// Parcours direct du périmètre : résultats affichés au fur et à mesure, interruptible.
    private func runLiveSearch() {
        cancelSearch()
        generation += 1
        let gen = generation
        let o = options
        highlightTokens = []
        present([])
        let token = CancelToken()
        guard let live = LiveSearch(options: o, includeTechnical: includeTechnical, token: token) else {
            searchInfo = o.tokens.isEmpty ? "" : L("Expression régulière invalide")
            return
        }
        contentToken = token
        searching = true
        searchInfo = L("Parcours du disque…")
        let started = Date()
        let label = o.target == .name ? L("%@ trouvés — %@ dossiers parcourus…")
                                       : L("%@ trouvés — %@ dossiers fouillés…")
        live.start(onProgress: { [weak self] hits, dirs in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation else { return }
                if !hits.isEmpty {
                    if o.target == .name, !o.op.isPattern { self.highlightTokens = o.tokens }
                    self.present(self.unsorted + hits)
                }
                self.searchInfo = String(format: label, locale: .current,
                                         self.unsorted.count.formatted(), dirs.formatted())
            }
        }, onDone: { [weak self] capped in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation else { return }
                self.searching = false
                self.contentToken = nil
                let n = self.unsorted.count
                let seconds = Date().timeIntervalSince(started).formatted(.number.precision(.fractionLength(1)))
                self.searchInfo = capped
                    ? L("Arrêt à %@ résultats — affinez la recherche", n.formatted())
                    : L("%@ en %@ s (sans index)", resultLabel(n), seconds)
            }
        })
    }

    private func runNameSearch() {
        generation += 1
        let gen = generation
        let o = options
        guard !o.tokens.isEmpty, let engine = loadEngine() else {
            present([])
            searchInfo = ""
            searching = false
            return
        }
        searching = true
        engine.searchNames(o) { [weak self] hits in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation else { return }
                self.highlightTokens = o.op.isPattern ? [] : o.tokens
                self.present(hits)
                self.searching = false
                let capped = hits.count == SearchEngine.limit || hits.count == SearchEngine.shortLimit
                self.searchInfo = capped
                    ? L("%@ premiers résultats — affinez la recherche", hits.count.formatted())
                    : resultLabel(hits.count)
            }
        }
    }

    private func runContentSearch() {
        cancelSearch()
        generation += 1
        let gen = generation
        let o = options
        highlightTokens = []
        present([])
        guard !o.tokens.isEmpty, let engine = loadEngine() else {
            searchInfo = ""
            return
        }
        let token = CancelToken()
        contentToken = token
        searching = true
        searchInfo = L("Lecture des fichiers…")
        engine.searchContents(o, token: token, onProgress: { [weak self] hits, scanned in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation else { return }
                if !hits.isEmpty { self.present(self.unsorted + hits) }
                self.searchInfo = L("%@ trouvés — %@ fichiers lus…",
                                    self.unsorted.count.formatted(), scanned.formatted())
            }
        }, onDone: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation else { return }
                self.searching = false
                self.contentToken = nil
                let n = self.unsorted.count
                self.searchInfo = n >= SearchEngine.limit
                    ? L("Arrêt à %@ résultats — affinez la recherche", n.formatted())
                    : resultLabel(n)
            }
        })
    }

    /// Interrompt une recherche dans les contenus ou sans index.
    func cancelSearch() {
        guard let token = contentToken else { return }
        token.cancel()
        contentToken = nil
        generation += 1
        searching = false
        searchInfo = L("Recherche interrompue — %@", resultLabel(unsorted.count))
    }

    var canCancel: Bool { contentToken != nil }

    /// Une requête est saisie mais attend la touche Retour.
    var awaitingSubmit: Bool {
        !searching && (searchInfo == L("Appuyez sur Retour pour lancer la recherche")
            || searchInfo == L("Appuyez sur Retour pour chercher dans les contenus"))
    }

    // MARK: Tri

    func setSort(_ key: SortKey, ascending: Bool) {
        sortKey = key
        self.ascending = ascending
        present(unsorted)
    }

    /// Trie `hits` en arrière-plan puis les affiche ; une demande plus récente annule celle-ci.
    private func present(_ hits: [FileHit]) {
        unsorted = hits
        sortGeneration += 1
        if hits.isEmpty {
            results = []
            resultsVersion += 1
            return
        }
        let gen = sortGeneration, key = sortKey, asc = ascending, grouped = foldersFirst
        sortQueue.async { [weak self] in
            let sorted = SearchModel.sorted(hits, key: key, ascending: asc, foldersFirst: grouped)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.sortGeneration else { return }
                    self.results = sorted
                    self.resultsVersion += 1
                }
            }
        }
    }

    /// Tri par clés précalculées : une comparaison de chaînes localisée par paire serait
    /// des dizaines de fois plus lente sur de grandes listes.
    nonisolated static func sorted(_ hits: [FileHit], key: SortKey, ascending: Bool,
                                   foldersFirst: Bool) -> [FileHit] {
        func order<K: Comparable>(_ keys: [K]) -> [FileHit] {
            var indices = Array(hits.indices)
            indices.sort { a, b in
                if foldersFirst, hits[a].isDir != hits[b].isDir { return hits[a].isDir }
                if keys[a] == keys[b] { return a < b }
                return ascending ? keys[a] < keys[b] : keys[a] > keys[b]
            }
            return indices.map { hits[$0] }
        }
        let fold: (String) -> String = {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        switch key {
        case .name: return order(hits.map { fold($0.name) })
        case .dir: return order(hits.map { fold($0.dir) })
        case .kind: return order(hits.map(\.kind))
        case .size: return order(hits.map(\.size))
        case .mtime: return order(hits.map(\.mtime))
        }
    }

    // MARK: Périmètre

    /// Volumes locaux montés (les volumes réseau ne sont pas indexés).
    private func refreshVolumes() {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsLocalKey]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        volumes = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsLocal == true else { return nil }
            let path = norm(url.path)
            return Volume(name: values.volumeName ?? url.lastPathComponent, path: path == "/" ? nil : path)
        }
    }

    /// Volumes proposés comme emplacement : ceux qui sont exclus de l'index n'y ont rien à trouver.
    var searchableVolumes: [Volume] {
        let excluded = Set(exclusionVolumes.filter(\.excluded).compactMap(\.path))
        return volumes.filter { volume in volume.path.map { !excluded.contains($0) } ?? true }
    }

    // MARK: Disques exclus

    /// Relevé hors du fil principal : il interroge `tmutil`.
    private func loadExclusionVolumes() {
        DispatchQueue.global(qos: .utility).async {
            let list = VolumeExclusion.inventory()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.exclusionVolumes = list }
            }
        }
    }

    func setVolumeExcluded(_ volume: VolumeExclusion.Volume, _ on: Bool) {
        VolumeExclusion.setExcluded(volume, on)
        loadExclusionVolumes()
        service.volumesChanged()
    }

    var excludedVolumesLabel: String {
        let names = exclusionVolumes.filter(\.excluded).map(\.name)
        return names.isEmpty ? L("Aucun") : names.joined(separator: ", ")
    }

    /// `path == nil` avec `bootOnly` désigne le volume de démarrage ; sans, tout le disque.
    /// Captures d'écran du README : les arguments de lancement règlent la recherche à montrer,
    /// sans clic. `-demoScope` limite la recherche au dossier créé par `outils/demo.sh`, les
    /// autres reprennent le nom des cas : `-demoTarget content`, `-demoKind folders`,
    /// `-demoOperator regex`, `-demoMode live`, `-demoType documents`, `-demoDate year`, `-demoSize mb1`,
    /// puis `-demoQuery <texte>` lance la recherche.
    private func applyDemoArguments() {
        let d = UserDefaults.standard
        func pick<T: CaseIterable>(_ key: String, _ type: T.Type) -> T? {
            guard let wanted = d.string(forKey: key) else { return nil }
            return T.allCases.first { String(describing: $0) == wanted }
        }
        guard d.string(forKey: "demoQuery") != nil || d.string(forKey: "demoScope") != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            if let scope = d.string(forKey: "demoScope") { self.setScope(scope) }
            if let v = pick("demoMode", SearchMode.self) { self.mode = v }
            if let v = pick("demoTarget", SearchTarget.self) { self.target = v }
            if let v = pick("demoKind", SearchKind.self) { self.kind = v }
            if let v = pick("demoOperator", SearchOperator.self) { self.op = v }
            if let v = pick("demoType", TypeFilter.self) { self.typeFilter = v }
            if let v = pick("demoDate", DateFilter.self) { self.dateFilter = v }
            if let v = pick("demoSize", SizeFilter.self) { self.sizeFilter = v }
            if let query = d.string(forKey: "demoQuery") {
                self.query = query
                self.submit()
            }
        }
    }

    func setScope(_ path: String?, bootOnly: Bool = false) {
        bootVolumeOnly = bootOnly
        scope = path
    }

    var scopeLabel: String {
        if bootVolumeOnly, scope == nil { return volumes.first { $0.path == nil }?.name ?? "/" }
        guard let scope else { return L("Tous les volumes") }
        return scope == NSHomeDirectory() ? L("Dossier personnel") : (scope as NSString).lastPathComponent
    }

    func chooseScope() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L("Chercher ici")
        if panel.runModal() == .OK, let url = panel.url {
            setScope(norm(url.path))
        }
    }

    // MARK: Actions sur les résultats

    func open(_ hits: [FileHit]) {
        for hit in hits.prefix(20) {
            NSWorkspace.shared.open(URL(fileURLWithPath: hit.path))
        }
    }

    func reveal(_ hits: [FileHit]) {
        let urls = hits.map { URL(fileURLWithPath: $0.path) }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    func copyPaths(_ hits: [FileHit]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hits.map(\.path).joined(separator: "\n"), forType: .string)
    }

    /// Met à la corbeille (récupérable) et retire de la liste ce qui a bien été déplacé.
    func trash(_ hits: [FileHit]) {
        var gone = Set<FileHit.ID>()
        for hit in hits {
            if (try? FileManager.default.trashItem(at: URL(fileURLWithPath: hit.path), resultingItemURL: nil)) != nil {
                gone.insert(hit.id)
            }
        }
        guard !gone.isEmpty else { return }
        unsorted.removeAll { gone.contains($0.id) }
        results.removeAll { gone.contains($0.id) }
        resultsVersion += 1
    }
}
