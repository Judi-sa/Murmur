import Foundation

/// Prévient quand une nouvelle version existe. Rien n'est téléchargé ni installé tout seul.
///
/// Une requête par jour, sans identifiant ni information sur la personne, vers le fichier de version
/// du projet. L'installeur d'un site peut fournir ses propres adresses dans update.json.
struct UpdateSource: Codable, Equatable {
    /// Page contenant le numéro de version : un Info.plist, ou un JSON avec un champ "version".
    var versionURL: String
    /// Page à ouvrir pour mettre à jour.
    var pageURL: String

    static let project = UpdateSource(versionURL: "https://raw.githubusercontent.com/Judi-sa/Murmur/main/Resources/Info.plist",
                                      pageURL: "https://github.com/Judi-sa/Murmur#mise-à-jour")

    static func load() -> UpdateSource {
        guard let data = try? Data(contentsOf: Paths.updateFile),
              let s = try? JSONDecoder().decode(UpdateSource.self, from: data),
              s.versionURL.hasPrefix("https://"), s.pageURL.hasPrefix("https://") else { return project }
        return s
    }

    var page: URL? {
        URL(string: pageURL) ?? pageURL.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init)
    }
}

enum Updates {
    static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// La version publiée si elle est plus récente que `installed`, sinon nil.
    static func check(source: UpdateSource = .load(), installed: String = current) async -> String? {
        guard let url = URL(string: source.versionURL) else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("Murmur", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await HTTP.session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200, data.count < 100_000,
              let latest = version(in: String(decoding: data, as: UTF8.self)) else { return nil }
        return isNewer(latest, than: installed) ? latest : nil
    }

    static func version(in text: String) -> String? {
        let pattern = #"(?:CFBundleShortVersionString</key>\s*<string>|"version"\s*:\s*")(\d+(?:\.\d+){0,3})(?=<|")"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    /// Compare nombre par nombre : 1.10 est plus récent que 1.9, et 1.4 vaut 1.4.0.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}
