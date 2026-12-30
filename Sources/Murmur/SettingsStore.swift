import Foundation

/// Lit et écrit les fichiers de réglages sans abîmer ce que la fenêtre n'affiche pas : clés de
/// config.json inconnues, commentaires des fichiers texte, autres variables du .env.
enum SettingsFiles {
    /// Écrit avec des droits réservés à la personne, puis remplace le fichier d'un coup.
    static func writePrivate(_ text: String, to url: URL, mode: Int16 = 0o600) throws {
        let fm = FileManager.default
        // Un fichier qui est un lien (dossier synchronisé, dotfiles) reste un lien.
        let target = url.resolvingSymlinksInPath()
        let temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString)")
        guard fm.createFile(atPath: temp.path, contents: Data(text.utf8),
                            attributes: [.posixPermissions: NSNumber(value: mode)]) else {
            throw MurmurError("Écriture impossible : \(target.path)")
        }
        guard rename(temp.path, target.path) == 0 else {
            try? fm.removeItem(at: temp)
            throw MurmurError("Écriture impossible : \(target.path)")
        }
    }

    // MARK: config.json

    /// Change uniquement les valeurs données (« transcription.provider »...).
    static func updateConfig(_ changes: [(path: String, value: Any)], at url: URL = Paths.configFile) throws {
        guard !changes.isEmpty else { return }
        guard let root = (try? Data(contentsOf: url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else {
            throw MurmurError("config.json est illisible : corrige-le ou supprime-le avant d'enregistrer")
        }
        var dict = root
        for (path, value) in changes { set(value, at: path.split(separator: ".").map(String.init)[...], in: &dict) }
        let data = try JSONSerialization.data(withJSONObject: rounded(dict), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try writePrivate(String(decoding: data, as: UTF8.self) + "\n", to: url, mode: 0o644)
    }

    private static func set(_ value: Any, at path: ArraySlice<String>, in dict: inout [String: Any]) {
        guard let key = path.first else { return }
        if path.count == 1 {
            dict[key] = value
        } else {
            var child = dict[key] as? [String: Any] ?? [:]
            set(value, at: path.dropFirst(), in: &child)
            dict[key] = child
        }
    }

    /// Sans ça, 0.3 peut être réécrit 0.29999999999999999.
    private static func rounded(_ value: Any) -> Any {
        if let d = value as? [String: Any] { return d.mapValues(rounded) }
        if let a = value as? [Any] { return a.map(rounded) }
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), CFNumberIsFloatType(n) {
            return NSDecimalNumber(string: "\(n.doubleValue)")
        }
        return value
    }

    // MARK: .env

    static func envValue(_ key: String, in text: String) -> String {
        var found = ""
        for line in text.components(separatedBy: "\n") where envKey(line) == key {
            var v = String(line[line.index(after: line.firstIndex(of: "=")!)...]).trimmingCharacters(in: .whitespaces)
            if v.count >= 2, let f = v.first, f == v.last, f == "\"" || f == "'" { v = String(v.dropFirst().dropLast()) }
            if !v.isEmpty { found = v }
        }
        return found
    }

    /// Remplace la valeur d'une clé, ou l'ajoute à la fin.
    static func settingEnv(_ key: String, to value: String, in text: String) -> String {
        let clean = value.components(separatedBy: .whitespacesAndNewlines).joined()
        var lines = text.components(separatedBy: "\n")
        let hits = lines.indices.filter { envKey(lines[$0]) == key }
        if let first = hits.first {
            lines[first] = "\(key)=\(clean)"
            for i in hits.dropFirst().reversed() { lines.remove(at: i) }
        } else if !clean.isEmpty {
            while lines.last == "" { lines.removeLast() }
            lines += ["\(key)=\(clean)", ""]
        }
        return lines.joined(separator: "\n")
    }

    private static func envKey(_ line: String) -> String? {
        var l = line.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("#") { return nil }
        if l.hasPrefix("export ") { l.removeFirst(7) }
        guard let eq = l.firstIndex(of: "=") else { return nil }
        return l[..<eq].trimmingCharacters(in: .whitespaces)
    }
}

/// Une ligne de snippets.txt ou de vocabulary.txt.
struct RuleRow: Identifiable, Equatable {
    let id = UUID()
    /// Déclencheur, mot mal compris, ou terme seul quand `right` est vide.
    var left: String
    var right: String
    /// La ligne du fichier d'où elle vient. nil pour une ligne ajoutée dans la fenêtre.
    var source: String?
}

enum RuleFile {
    enum Kind { case snippets, vocabulary }

    static func rows(_ text: String, kind: Kind) -> [RuleRow] {
        text.components(separatedBy: "\n").compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            guard let sep = line.range(of: "=>") else {
                return kind == .vocabulary ? RuleRow(left: line, right: "", source: raw) : nil
            }
            let right = line[sep.upperBound...].trimmingCharacters(in: .whitespaces)
            return RuleRow(left: line[..<sep.lowerBound].trimmingCharacters(in: .whitespaces),
                           right: kind == .snippets ? right.replacingOccurrences(of: "\\n", with: "\n") : right,
                           source: raw)
        }
    }

    /// Applique les modifications au texte ACTUEL du fichier : une règle apprise pendant que la
    /// fenêtre était ouverte est conservée, tout comme les commentaires.
    static func merge(original: [RuleRow], edited: [RuleRow], into text: String, kind: Kind) -> String {
        var lines = text.components(separatedBy: "\n")
        let byID = Dictionary(uniqueKeysWithValues: edited.map { ($0.id, $0) })
        for old in original {
            guard let source = old.source, let i = lines.firstIndex(of: source) else { continue }
            if let new = byID[old.id], let line = line(new, kind: kind) {
                if new.left != old.left || new.right != old.right { lines[i] = line }
            } else {
                lines.remove(at: i)
                // Le commentaire « # auto » n'annonçait que cette règle.
                if i > 0, lines[i - 1].hasPrefix("# auto") { lines.remove(at: i - 1) }
            }
        }
        let known = Set(original.map(\.id))
        let added = edited.filter { !known.contains($0.id) }.compactMap { line($0, kind: kind) }
        if !added.isEmpty {
            while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
            lines += added + [""]
        }
        return lines.joined(separator: "\n")
    }

    /// nil quand la ligne est incomplète : elle n'est pas écrite.
    static func line(_ row: RuleRow, kind: Kind) -> String? {
        let left = oneLine(row.left).trimmingCharacters(in: .whitespaces)
        guard !left.isEmpty, !left.hasPrefix("#"), !left.contains("=>") else { return nil }
        switch kind {
        case .snippets:
            let right = row.right.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\\n")
            return right.isEmpty ? nil : "\(left) => \(right)"
        case .vocabulary:
            let right = oneLine(row.right).trimmingCharacters(in: .whitespaces)
            return right.isEmpty ? left : "\(left) => \(right)"
        }
    }

    private static func oneLine(_ s: String) -> String {
        s.components(separatedBy: .newlines).joined(separator: " ")
    }
}

/// L'état de la fenêtre de réglages. Rien n'est écrit avant « Enregistrer ».
final class SettingsStore: ObservableObject {
    @Published var hotkey = "fn"
    @Published var commandHotkey = ""
    @Published var sounds = true
    @Published var pill = true
    @Published var history = false
    @Published var updates = true
    @Published var provider = "auto"
    @Published var language = "fr"
    @Published var localModel = "small"
    @Published var cleanup = "auto"
    @Published var basicCleanup = true
    @Published var groqKey = ""
    @Published var openaiKey = ""
    @Published var anthropicKey = ""
    @Published var snippets: [RuleRow] = []
    @Published var vocabulary: [RuleRow] = []
    @Published var message = ""
    @Published var isError = false

    /// Appelé après un enregistrement réussi, pour appliquer les réglages.
    var onSaved: (() -> Void)?

    private var loadedConfig = Config()
    private var loadedKeys: [String: String] = [:]
    private var loadedSnippets: [RuleRow] = []
    private var loadedVocabulary: [RuleRow] = []

    func load() {
        let (config, error) = ConfigStore.load()
        loadedConfig = config
        hotkey = config.hotkey
        commandHotkey = config.commandHotkey
        sounds = config.sounds
        pill = config.pill.enabled
        history = config.history.enabled
        updates = config.checkForUpdates
        provider = config.transcription.provider.lowercased()
        language = config.transcription.language.lowercased()
        localModel = config.transcription.localModel
        cleanup = config.cleanup.provider.lowercased()
        basicCleanup = config.cleanup.basicCleanup
        let env = Self.read(Paths.envFile)
        groqKey = SettingsFiles.envValue("GROQ_API_KEY", in: env)
        openaiKey = SettingsFiles.envValue("OPENAI_API_KEY", in: env)
        anthropicKey = SettingsFiles.envValue("ANTHROPIC_API_KEY", in: env)
        loadedKeys = keys
        loadedSnippets = RuleFile.rows(Self.read(Paths.snippetsFile), kind: .snippets)
        loadedVocabulary = RuleFile.rows(Self.read(Paths.vocabularyFile), kind: .vocabulary)
        snippets = loadedSnippets
        vocabulary = loadedVocabulary
        message = error ?? ""
        isError = error != nil
    }

    private var keys: [String: String] {
        ["GROQ_API_KEY": groqKey, "OPENAI_API_KEY": openaiKey, "ANTHROPIC_API_KEY": anthropicKey]
    }

    private var changes: [(path: String, value: Any)] {
        let c = loadedConfig
        var out: [(path: String, value: Any)] = []
        func add<T: Equatable>(_ path: String, _ new: T, _ old: T) { if new != old { out.append((path, new)) } }
        add("hotkey", hotkey, c.hotkey)
        add("commandHotkey", commandHotkey, c.commandHotkey)
        add("sounds", sounds, c.sounds)
        add("pill.enabled", pill, c.pill.enabled)
        add("history.enabled", history, c.history.enabled)
        add("checkForUpdates", updates, c.checkForUpdates)
        add("transcription.provider", provider, c.transcription.provider.lowercased())
        add("transcription.language", language, c.transcription.language.lowercased())
        add("transcription.localModel", localModel, c.transcription.localModel)
        add("cleanup.provider", cleanup, c.cleanup.provider.lowercased())
        add("cleanup.basicCleanup", basicCleanup, c.cleanup.basicCleanup)
        return out
    }

    var hasChanges: Bool {
        !changes.isEmpty || keys != loadedKeys || snippets != loadedSnippets || vocabulary != loadedVocabulary
    }

    /// Un réglage qui empêcherait Murmur de marcher, expliqué simplement.
    var problem: String? {
        if !commandHotkey.isEmpty && commandHotkey == hotkey { return "La dictée et le mode commande ne peuvent pas partager la même touche." }
        if provider == "groq" && groqKey.isEmpty { return "La transcription par Groq demande une clé Groq." }
        if provider == "openai" && openaiKey.isEmpty { return "La transcription par OpenAI demande une clé OpenAI." }
        for (name, key) in [("groq", groqKey), ("openai", openaiKey), ("anthropic", anthropicKey)] where cleanup == name && key.isEmpty {
            return "Le nettoyage choisi demande une clé \(name == "openai" ? "OpenAI" : name.capitalized)."
        }
        let triggers = snippets.map { Snippets.normalize($0.left) }.filter { !$0.isEmpty }
        if let twice = triggers.first(where: { t in triggers.filter { $0 == t }.count > 1 }) {
            return "Le raccourci vocal « \(twice) » existe deux fois : seul le premier marcherait."
        }
        if snippets.contains(where: { RuleFile.line($0, kind: .snippets) == nil }) {
            return "Un raccourci vocal est incomplet : il faut un nom et un texte."
        }
        if vocabulary.contains(where: { RuleFile.line($0, kind: .vocabulary) == nil }) {
            return "Une ligne du vocabulaire est vide ou invalide."
        }
        return nil
    }

    func save() {
        if let problem {
            message = problem
            isError = true
            return
        }
        do {
            try SettingsFiles.updateConfig(changes)
            let old = loadedKeys
            if keys != old {
                var env = Self.read(Paths.envFile)
                for (k, v) in keys.sorted(by: { $0.key < $1.key }) where v != old[k] {
                    env = SettingsFiles.settingEnv(k, to: v, in: env)
                }
                try SettingsFiles.writePrivate(env, to: Paths.envFile)
            }
            if snippets != loadedSnippets {
                let text = RuleFile.merge(original: loadedSnippets, edited: snippets, into: Self.read(Paths.snippetsFile), kind: .snippets)
                try SettingsFiles.writePrivate(text, to: Paths.snippetsFile, mode: 0o644)
            }
            if vocabulary != loadedVocabulary {
                let text = RuleFile.merge(original: loadedVocabulary, edited: vocabulary, into: Self.read(Paths.vocabularyFile), kind: .vocabulary)
                try SettingsFiles.writePrivate(text, to: Paths.vocabularyFile, mode: 0o644)
            }
            load()
            message = "Enregistré, appliqué dès la prochaine dictée"
            isError = false
            onSaved?()
        } catch {
            message = error.localizedDescription
            isError = true
        }
    }

    private static func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
}
