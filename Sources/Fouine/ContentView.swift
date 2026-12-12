import AppKit
import QuickLook
import SwiftUI

/// Disposition reprise d'EasyFind : critères à gauche, résultats à droite,
/// actions dans la barre d'outils, chemin de la sélection en bas.
struct ContentView: View {
    @ObservedObject var model: SearchModel
    @State private var selection: [FileHit] = []
    @State private var previewURL: URL?
    @State private var confirmTrash = false
    @FocusState private var searchFocused: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            if model.needsFullDiskAccess {
                accessBanner
                Divider()
            }
            HStack(spacing: 0) {
                sidebar.frame(width: 220 * model.zoom)
                Divider()
                VStack(spacing: 0) {
                    searchField
                    Divider()
                    table
                    Divider()
                    pathBar
                }
            }
        }
        .frame(minWidth: 920, minHeight: 560)
        .background(WindowFrameSaver(name: "FouineFenetrePrincipale"))
        .toolbar { toolbar }
        .quickLookPreview($previewURL)
        .confirmationDialog(
            L("Placer %@ dans la corbeille ?", selectionLabel),
            isPresented: $confirmTrash
        ) {
            Button("Placer dans la corbeille", role: .destructive) {
                model.trash(selection)
                selection = []
            }
        }
        .onAppear { searchFocused = true }
    }

    private var selectionLabel: String {
        if selection.count == 1, let hit = selectedHit { return "« \(hit.name) »" }
        return L("%@ éléments", selection.count.formatted())
    }

    private var selectedHit: FileHit? { selection.count == 1 ? selection.first : nil }

    // MARK: Barre d'outils

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        // Sans titre dans la barre, les actions se calent à droite.
        ToolbarItem { Spacer() }
        ToolbarItemGroup(placement: .primaryAction) {
            Group {
                Button { model.open(selection) } label: {
                    Label("Ouvrir", systemImage: "arrow.up.forward.app")
                }
                Button { model.reveal(selection) } label: {
                    Label("Afficher dans le Finder", systemImage: "folder")
                }
                Button { showPreview() } label: {
                    Label("Coup d'œil", systemImage: "eye")
                }
                Button { model.copyPaths(selection) } label: {
                    Label("Copier le chemin", systemImage: "doc.on.doc")
                }
                Button { confirmTrash = true } label: {
                    Label("Placer dans la corbeille", systemImage: "trash")
                }
            }
            .labelStyle(.titleAndIcon)
            .disabled(selection.isEmpty)
        }
    }

    private func showPreview() {
        guard let hit = selection.first else { return }
        previewURL = URL(fileURLWithPath: hit.path)
    }

    // MARK: Bandeau d'autorisation

    private var accessBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.shield").font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text("Accès complet au disque requis").font(.headline)
                Text("Ajoutez Fouine dans Réglages › Confidentialité et sécurité › Accès complet au disque, puis relancez l'app si l'indexation ne démarre pas.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Ouvrir les Réglages") { model.openPrivacySettings() }
            if model.mode == .live {
                Button("Continuer sans l'accès") { model.startIndexing() }
                    .help("Cherche dans ce qui est accessible ; macOS demandera l'accès dossier par dossier.")
            } else {
                Button("Indexer quand même") { model.startIndexing() }
                    .help("Indexe ce qui est accessible ; macOS demandera l'accès dossier par dossier.")
            }
        }
        .padding(12)
        .background(.yellow.opacity(0.18))
    }

    // MARK: Panneau des critères

    private var sidebar: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    brand
                    group("Mode") {
                        radios($model.mode)
                            .help("Sans index, rien n'est indexé ni surveillé en arrière-plan : chaque recherche parcourt le disque, ce qui est plus lent. Lancez-la avec Retour ; choisir un dossier ou un volume l'accélère.")
                    }
                    group("Emplacement") {
                        Menu {
                            Button("Tous les volumes") { model.setScope(nil) }
                            Divider()
                            ForEach(model.searchableVolumes) { volume in
                                Button {
                                    model.setScope(volume.path, bootOnly: volume.path == nil)
                                } label: {
                                    Label(volume.name, systemImage: volume.path == nil ? "internaldrive" : "externaldrive")
                                }
                            }
                            Divider()
                            Button("Dossier personnel") { model.setScope(norm(NSHomeDirectory())) }
                            Divider()
                            Button("Choisir un dossier…") { model.chooseScope() }
                        } label: {
                            Text(model.scopeLabel).lineLimit(1)
                        }
                    }
                    group("Rechercher") {
                        radios($model.kind).disabled(model.target == .content)
                        radios($model.target).padding(.top, 4)
                    }
                    group("Opérateur") {
                        radios($model.op)
                    }
                    group("Filtres") {
                        menu($model.typeFilter)
                        menu($model.dateFilter)
                        menu($model.sizeFilter)
                    }
                    group("Comparaison") {
                        Toggle("Respecter la casse", isOn: $model.caseSensitive)
                            .disabled(model.target == .name)
                            .help("Les noms sont toujours cherchés sans tenir compte de la casse ni des accents.")
                    }
                    group("Inclure") {
                        Toggle("Contenu des paquets", isOn: $model.includePackages)
                        Toggle("Fichiers et dossiers invisibles", isOn: $model.includeHidden)
                        Toggle("Caches et dossiers techniques", isOn: $model.includeTechnical)
                            .help("Indexe aussi le contenu des caches, de node_modules, de .git et des dossiers de compilation. L'index est reconstruit, il grossit et l'app travaille davantage en arrière-plan.")
                    }
                    group("Disques exclus de l'index") {
                        excludedVolumesMenu
                    }
                    group("Affichage") {
                        Toggle("Dossiers en premier", isOn: $model.foldersFirst)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            status
        }
        .font(.system(size: 13 * model.zoom))
        .background(.background.secondary)
    }

    /// Disques tenus hors de l'index : les sauvegardes Time Machine d'office, les autres au choix.
    private var excludedVolumesMenu: some View {
        Menu {
            if model.exclusionVolumes.isEmpty {
                Text("Aucun disque externe branché")
            }
            ForEach(model.exclusionVolumes) { volume in
                if volume.timeMachine {
                    Toggle(L("%@ (Time Machine, toujours exclu)", volume.name), isOn: .constant(true))
                        .disabled(true)
                } else {
                    Toggle(volume.path == nil ? L("%@ (débranché)", volume.name) : volume.name,
                           isOn: Binding(get: { volume.chosen },
                                         set: { model.setVolumeExcluded(volume, $0) }))
                }
            }
        } label: {
            Text(model.excludedVolumesLabel).lineLimit(1)
        }
        .help("Cochez un disque pour ne pas l'indexer : son contenu est retiré de l'index. Les disques de sauvegarde Time Machine ne sont jamais indexés.")
    }

    /// Logo et nom en tête du panneau ; un clic ouvre « À propos ».
    private var brand: some View {
        Button { openWindow(id: "about") } label: {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 40 * model.zoom, height: 40 * model.zoom)
                Text(verbatim: "Fouine")
                    .font(.system(size: 19 * model.zoom, weight: .semibold, design: .rounded))
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("À propos de Fouine")
    }

    private func group<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11 * model.zoom, weight: .semibold))
            content()
        }
    }

    private func radios<T: CaseIterable & Identifiable & Hashable & RawRepresentable>(
        _ value: Binding<T>
    ) -> some View where T.RawValue == String, T.AllCases: RandomAccessCollection {
        Picker("", selection: value) {
            ForEach(T.allCases) { Text(L($0.rawValue)).tag($0) }
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
    }

    private func menu<T: CaseIterable & Identifiable & Hashable & RawRepresentable>(
        _ value: Binding<T>
    ) -> some View where T.RawValue == String, T.AllCases: RandomAccessCollection {
        Picker("", selection: value) {
            ForEach(T.allCases) { Text(L($0.rawValue)).tag($0) }
        }
        .labelsHidden()
    }

    /// État de la recherche et de l'index, en bas du panneau.
    private var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !model.searchInfo.isEmpty {
                Text(model.searchInfo).fixedSize(horizontal: false, vertical: true)
            }
            if !model.refreshNote.isEmpty {
                Text(model.refreshNote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                indexStatus
                Spacer(minLength: 0)
                if model.mode == .indexed {
                    Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Rafraîchir l'index (dossiers modifiés seulement)")
                        .disabled(!model.indexIsReady)
                }
            }
        }
        .font(.system(size: 10 * model.zoom))
        .foregroundStyle(.secondary)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var indexStatus: some View {
        switch model.indexState {
        case .waiting:
            Text("Index en attente")
        case .indexing(let count):
            ProgressView().controlSize(.mini)
            Text(L("Indexation… %@ éléments", count.formatted()))
        case .refreshing:
            ProgressView().controlSize(.mini)
            Text("Vérification des changements…")
        case .ready(let count):
            Text(L("%@ éléments indexés · %@", count.formatted(), model.indexSize))
        case .failed(let message):
            Text(L("Erreur d'index : %@", message)).foregroundStyle(.red)
        case .off:
            Text("Sans index — recherche directe sur le disque")
        }
    }

    // MARK: Champ de recherche

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(model.target == .name ? L("Nom de fichier ou de dossier") : L("Texte à trouver dans les fichiers"),
                      text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 15 * model.zoom))
                .focused($searchFocused)
                .onSubmit { model.submit() }
            if model.searching { ProgressView().controlSize(.small) }
            if model.canCancel {
                Button("Arrêter") { model.cancelSearch() }
            } else if !model.query.isEmpty {
                Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // MARK: Résultats

    private var table: some View {
        ResultsTable(
            rows: model.results,
            version: model.resultsVersion,
            highlight: model.highlightTokens,
            zoom: model.zoom,
            onSelect: { selection = $0 },
            onSort: { key, ascending in model.setSort(key, ascending: ascending) },
            onAction: { action, hits in
                switch action {
                case .open: model.open(hits)
                case .reveal: model.reveal(hits)
                case .copyPath: model.copyPaths(hits)
                case .preview:
                    if let first = hits.first { previewURL = URL(fileURLWithPath: first.path) }
                case .trash:
                    selection = hits
                    confirmTrash = true
                }
            }
        )
        .overlay {
            if model.results.isEmpty, !model.searching {
                Text(placeholder)
                    .foregroundStyle(.tertiary)
                    .font(.title3)
                    .allowsHitTesting(false)
            }
        }
    }

    private var placeholder: String {
        if model.query.isEmpty {
            return model.mode == .live ? L("Tapez puis appuyez sur Retour pour parcourir le disque")
                                       : L("Tapez pour chercher sur tout le disque")
        }
        return model.awaitingSubmit ? L("Appuyez sur Retour pour lancer la recherche") : L("Aucun résultat")
    }

    // MARK: Chemin de la sélection

    private var pathBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if let hit = selectedHit {
                    let parts = hit.path.split(separator: "/").map(String.init)
                    ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                        if index > 0 {
                            Image(systemName: "chevron.right").font(.system(size: 8 * model.zoom)).foregroundStyle(.tertiary)
                        }
                        Image(systemName: index == parts.count - 1 && !hit.isDir ? "doc" : "folder")
                            .foregroundStyle(.secondary)
                        Text(part)
                    }
                } else {
                    Text(" ")
                }
            }
            .font(.system(size: 10 * model.zoom))
            .padding(.horizontal, 10)
        }
        .frame(height: 24 * model.zoom)
    }
}

/// Mémorise la taille et la position de la fenêtre et les restaure au lancement suivant.
struct WindowFrameSaver: NSViewRepresentable {
    let name: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.setFrameUsingName(name)
            window.setFrameAutosaveName(name)
            // Le nom figure déjà à côté du logo : inutile de le répéter dans la barre de titre.
            window.titleVisibility = .hidden
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
