import Cocoa
import SwiftUI

/// Fenêtre « Réglages » : l'essentiel sans ouvrir un seul fichier. Une seule instance.
final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    private let store = SettingsStore()

    func show(onSaved: @escaping () -> Void) {
        store.onSaved = onSaved
        // Déjà ouverte avec des changements en cours : on ne les efface pas.
        if window?.isVisible != true || !store.hasChanges { store.load() }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "Réglages de Murmur"
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 580, height: 460)
            w.contentView = NSHostingView(rootView: SettingsRoot(store: store))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsRoot: View {
    enum Tab: Hashable { case general, voice, cleanup, snippets, vocabulary }
    @ObservedObject var store: SettingsStore
    @State var tab: Tab = .general

    var body: some View {
        VStack(spacing: 10) {
            TabView(selection: $tab) {
                GeneralTab(store: store).tabItem { Text("Général") }.tag(Tab.general)
                VoiceTab(store: store).tabItem { Text("Transcription") }.tag(Tab.voice)
                CleanupTab(store: store).tabItem { Text("Nettoyage") }.tag(Tab.cleanup)
                SnippetsTab(store: store).tabItem { Text("Raccourcis vocaux") }.tag(Tab.snippets)
                VocabularyTab(store: store).tabItem { Text("Vocabulaire") }.tag(Tab.vocabulary)
            }
            HStack(spacing: 10) {
                Text(store.message).font(.callout)
                    .foregroundColor(store.isError ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Annuler les modifications") { store.load() }.disabled(!store.hasChanges)
                Button("Enregistrer") { store.save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.hasChanges)
            }
        }
        .padding(12)
        .frame(minWidth: 560, minHeight: 430)
    }
}

private struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct GeneralTab: View {
    @ObservedObject var store: SettingsStore

    private static let modifiers = [("fn", "fn (🌐)"), ("right_option", "Option droite"), ("right_command", "Commande droite"),
                                    ("right_control", "Contrôle droite"), ("right_shift", "Majuscule droite"),
                                    ("left_option", "Option gauche"), ("left_control", "Contrôle gauche")]

    /// Une combinaison écrite à la main dans config.json reste proposée telle quelle.
    private func options(_ current: String) -> [(String, String)] {
        current.isEmpty || Self.modifiers.contains { $0.0 == current } ? Self.modifiers : Self.modifiers + [(current, current)]
    }

    var body: some View {
        Form {
            Section {
                Picker("Touche de dictée", selection: $store.hotkey) {
                    ForEach(options(store.hotkey), id: \.0) { Text($0.1).tag($0.0) }
                }
                Hint("Maintiens-la pour parler. Double tape pour garder les mains libres.")
                Picker("Touche du mode commande", selection: $store.commandHotkey) {
                    Text("Désactivé").tag("")
                    ForEach(options(store.commandHotkey), id: \.0) { Text($0.1).tag($0.0) }
                }
                Hint("Sélectionne un texte, maintiens cette touche et dis ce qu'il faut changer.")
            }
            Section {
                Toggle("Sons de début et de fin", isOn: $store.sounds)
                Toggle("Pastille à l'écran pendant la dictée", isOn: $store.pill)
            }
            Section {
                Toggle("Garder l'historique de mes dictées", isOn: $store.history)
                Hint("Le texte de tes dictées est alors enregistré sur ce Mac, et nulle part ailleurs. Nécessaire pour corriger une dictée et apprendre de tes corrections.")
                Toggle("Me prévenir quand une nouvelle version existe", isOn: $store.updates)
                Hint("Une vérification par jour, sans aucune information sur toi. Rien ne s'installe tout seul.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct KeyField: View {
    let title: String
    let page: String
    @Binding var key: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SecureField(title, text: $key, prompt: Text("Aucune clé"))
            if key.isEmpty, let url = URL(string: page) {
                Link("Créer une clé", destination: url).font(.caption)
            }
        }
    }
}

private struct VoiceTab: View {
    @ObservedObject var store: SettingsStore

    private var hint: String {
        switch store.provider {
        case "local": return "Ta voix reste sur ce Mac. Fonctionne sans internet, plus lent sur un Mac Intel."
        case "groq": return "Rapide. Ta voix est envoyée à Groq. Sans réseau, Murmur passe sur ce Mac."
        case "openai": return "Ta voix est envoyée à OpenAI. Sans réseau, Murmur passe sur ce Mac."
        default: return "Groq si une clé existe, sinon OpenAI, sinon ce Mac."
        }
    }

    private var models: [(String, String)] {
        let known = [("small", "small (466 Mo, recommandé)"), ("medium", "medium (plus précis, plus lent)")]
        return known.contains { $0.0 == store.localModel } ? known : known + [(store.localModel, store.localModel)]
    }

    private var languages: [(String, String)] {
        let known = [("fr", "Français"), ("en", "Anglais"), ("es", "Espagnol"), ("auto", "Détection automatique")]
        return known.contains { $0.0 == store.language } ? known : known + [(store.language, store.language)]
    }

    private var modelMissing: Bool {
        var c = Config.Transcription()
        c.localModel = store.localModel
        return !FileManager.default.fileExists(atPath: Transcriber.modelPath(c))
    }

    var body: some View {
        Form {
            Section {
                Picker("Transcrire avec", selection: $store.provider) {
                    Text("Automatique").tag("auto")
                    Text("Ce Mac (hors ligne)").tag("local")
                    Text("Groq").tag("groq")
                    Text("OpenAI").tag("openai")
                }
                Hint(hint)
                Picker("Langue", selection: $store.language) {
                    ForEach(languages, id: \.0) { Text($0.1).tag($0.0) }
                }
                Picker("Modèle sur ce Mac", selection: $store.localModel) {
                    ForEach(models, id: \.0) { Text($0.1).tag($0.0) }
                }
                if modelMissing {
                    Hint("⚠︎ Ce modèle n'est pas encore téléchargé. Dans le dossier de Murmur : ./scripts/download-model.sh \(store.localModel)")
                }
            }
            Section {
                KeyField(title: "Clé Groq", page: "https://console.groq.com/keys", key: $store.groqKey)
                KeyField(title: "Clé OpenAI", page: "https://platform.openai.com/api-keys", key: $store.openaiKey)
                Hint("Les clés restent dans un fichier lisible par toi seul sur ce Mac.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct CleanupTab: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        Form {
            Section {
                Picker("Nettoyer avec", selection: $store.cleanup) {
                    Text("Automatique").tag("auto")
                    Text("Sans IA").tag("none")
                    Text("Claude (Anthropic)").tag("anthropic")
                    Text("OpenAI").tag("openai")
                    Text("Groq").tag("groq")
                }
                Hint("L'IA retire les tics de langage et corrige la ponctuation. Elle reçoit le texte de ta dictée. « Automatique » utilise la première clé trouvée : Claude, OpenAI, puis Groq.")
                KeyField(title: "Clé Anthropic", page: "https://console.anthropic.com/settings/keys", key: $store.anthropicKey)
                Hint("Les clés Groq et OpenAI se règlent dans l'onglet Transcription.")
            }
            Section {
                Toggle("Nettoyage de base sans IA", isOn: $store.basicCleanup)
                Hint("Retire les « euh », « ben » et les mots bégayés quand aucune IA ne répond. Marche sans clé et sans internet.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct SnippetsTab: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Hint("Donne un nom à un texte. Dis seulement ce nom pendant une dictée : le texte entier s'écrit.")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach($store.snippets) { $row in
                        HStack(alignment: .top, spacing: 8) {
                            TextField("Ce que tu dis", text: $row.left).frame(width: 170)
                            TextField("Ce qui s'écrit", text: $row.right, axis: .vertical).lineLimit(1...8)
                            RemoveButton { store.snippets.removeAll { $0.id == row.id } }
                        }
                    }
                    if store.snippets.isEmpty { Text("Aucun raccourci pour l'instant.").foregroundColor(.secondary) }
                }
                .padding(.vertical, 2)
            }
            Button("Ajouter un raccourci") { store.snippets.append(RuleRow(left: "", right: "")) }
        }
        .textFieldStyle(.roundedBorder)
        .padding(12)
    }
}

private struct VocabularyTab: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Hint("Noms propres et mots de métier à reconnaître. Remplis la deuxième colonne seulement si Murmur écrit toujours le même mot de travers.")
            HStack(spacing: 8) {
                Text("Mot, ou erreur").frame(width: 220, alignment: .leading)
                Text("À remplacer par (facultatif)")
            }
            .font(.caption.weight(.medium)).foregroundColor(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach($store.vocabulary) { $row in
                        HStack(spacing: 8) {
                            TextField("Mot", text: $row.left).frame(width: 220)
                            TextField("", text: $row.right)
                            RemoveButton { store.vocabulary.removeAll { $0.id == row.id } }
                        }
                    }
                    if store.vocabulary.isEmpty { Text("Aucun mot pour l'instant.").foregroundColor(.secondary) }
                }
                .padding(.vertical, 2)
            }
            Button("Ajouter un mot") { store.vocabulary.append(RuleRow(left: "", right: "")) }
        }
        .textFieldStyle(.roundedBorder)
        .padding(12)
    }
}

private struct RemoveButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless).help("Supprimer").accessibilityLabel("Supprimer")
    }
}
