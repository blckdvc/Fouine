import Foundation

/// Volumes tenus hors de l'index : les disques de sauvegarde Time Machine, reconnus seuls,
/// et ceux que l'utilisateur a choisi d'exclure. Ni leur contenu ni le volume lui-même
/// ne figurent dans l'index, et les événements qui en viennent sont ignorés.
enum VolumeExclusion {
    /// Volumes exclus par l'utilisateur : identifiant → [« name » : nom, « path » : dernier point de montage].
    static let defaultsKey = "volumesExclus"

    struct Volume: Identifiable, Equatable {
        /// UUID du volume (le point de montage à défaut) : survit aux changements de nom.
        let id: String
        let name: String
        /// Point de montage actuel, `nil` si le volume n'est pas branché.
        let path: String?
        let timeMachine: Bool
        let chosen: Bool
        var excluded: Bool { timeMachine || chosen }
    }

    // MARK: Choix de l'utilisateur

    private static var chosen: [String: [String: String]] {
        get { UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: [String: String]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    static func setExcluded(_ volume: Volume, _ on: Bool) {
        var all = chosen
        if on {
            all[volume.id] = ["name": volume.name, "path": volume.path ?? all[volume.id]?["path"] ?? ""]
        } else {
            all[volume.id] = nil
        }
        chosen = all
    }

    // MARK: Inventaire

    /// Volumes locaux montés hors démarrage, puis les volumes exclus actuellement débranchés.
    /// Lance `tmutil` : à appeler hors du fil principal.
    static func inventory() -> [Volume] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsLocalKey, .volumeUUIDStringKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: []) ?? []
        let destinations = timeMachineDestinations()
        let known = chosen
        var seenPaths: [String: [String: String]] = [:]
        var out: [Volume] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsLocal == true else { continue }
            let path = norm(url.path)
            // Le disque de démarrage n'est jamais exclu ; les montages cachés
            // (/Volumes/.timemachine/… pour les instantanés) sont déjà écartés d'office.
            let rest = path.dropFirst("/Volumes/".count)
            guard path.hasPrefix("/Volumes/"), !rest.isEmpty, !rest.contains("/"), !rest.hasPrefix(".") else { continue }
            let id = values.volumeUUIDString ?? path
            let name = values.volumeName ?? url.lastPathComponent
            let isChosen = known[id] != nil
            if isChosen, known[id] != ["name": name, "path": path] { seenPaths[id] = ["name": name, "path": path] }
            out.append(Volume(id: id, name: name, path: path,
                              timeMachine: destinations.contains(path) || looksLikeTimeMachine(path),
                              chosen: isChosen))
        }
        // Mémorise le dernier point de montage : il sert à purger l'index du volume débranché.
        // Relu juste avant d'écrire, pour ne pas écraser un choix fait entre-temps.
        if !seenPaths.isEmpty {
            var current = chosen
            for (id, info) in seenPaths where current[id] != nil { current[id] = info }
            chosen = current
        }
        let mountedIDs = Set(out.map(\.id))
        for (id, info) in known where !mountedIDs.contains(id) {
            out.append(Volume(id: id, name: info["name"] ?? id, path: nil, timeMachine: false, chosen: true))
        }
        return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Chemins à ne pas indexer (volumes exclus montés) et chemins à purger de l'index
    /// (les mêmes, plus le dernier emplacement connu des volumes exclus débranchés).
    static func paths(from volumes: [Volume]) -> (skip: [String], purge: [String]) {
        let mounted = Set(volumes.compactMap(\.path))
        let skip = volumes.filter(\.excluded).compactMap(\.path)
        var purge = skip
        for (id, info) in chosen where !volumes.contains(where: { $0.id == id && $0.path != nil }) {
            if let path = info["path"], !path.isEmpty, !mounted.contains(path) { purge.append(path) }
        }
        return (skip, purge)
    }

    // MARK: Time Machine

    /// Disque de sauvegarde Time Machine, quel que soit son format :
    /// HFS+ (`Backups.backupdb`) ou APFS (dossiers `2024-05-01-120000.previous`…).
    static func looksLikeTimeMachine(_ root: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: root + "/Backups.backupdb") { return true }
        if fm.fileExists(atPath: root + "/.com.apple.timemachine.donotpresent") { return true }
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return false }
        return names.contains(where: isBackupFolderName)
    }

    /// Nom d'une sauvegarde à la racine d'un disque Time Machine APFS.
    static func isBackupFolderName(_ name: String) -> Bool {
        let range = NSRange(name.startIndex..., in: name)
        return backupFolder.firstMatch(in: name, range: range) != nil
    }

    private static let backupFolder = try! NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2}-\d{6}\.(previous|inprogress|interrupted|backup)$"#)

    /// Points de montage des destinations Time Machine configurées (celles qui sont branchées).
    private static func timeMachineDestinations() -> Set<String> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
        process.arguments = ["destinationinfo", "-X"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let destinations = plist["Destinations"] as? [[String: Any]] else { return [] }
        return Set(destinations.compactMap { ($0["MountPoint"] as? String).map(norm) })
    }
}
