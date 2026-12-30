import Foundation

/// Nettoyage sans clé API ni internet : quelques règles sûres, appliquées quand aucun LLM n'est
/// configuré ou qu'il n'a pas répondu.
///
/// Volontairement prudent : « du coup », « en fait », « genre » ou « voilà » sont souvent voulus, et
/// seul un LLM peut trancher. Ici, on ne retire que ce qui n'est jamais du texte.
enum BasicCleaner {
    /// Petits mots dont la répétition immédiate est toujours un bégaiement. « nous nous », « vous
    /// vous », « très très » ou « non non » n'y sont pas : ils se disent pour de vrai.
    private static let stutters = "je|j'ai|tu|il|elle|on|le|les|la|de|des|du|un|une|et|à|au|aux|en|que|qui|ne|se|ce|ma|mon|ta|ton|sa|son|pour|dans|sur|avec|par|c'est|the|a|to|of|and|is|i"

    private static func regex(_ p: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: [.caseInsensitive])
    }

    private static let hesitation = regex(#"(?<![\p{L}\p{N}'’-])(?:e+u+h+m*|h+e+u+|h+u+m+|h+m+m+)(?![\p{L}\p{N}'’-])"#)
    private static let ben = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}'’-])(?:(?:[Ee]h )?(?:ben|bah))(?![\p{L}\p{N}'’-])|(?:(?<=^)|(?<=[.!?…]\s)|(?<=\n))(?:Eh ben|Ben|Bah)(?![\p{L}\p{N}'’-])"#)
    private static let stutter = regex(#"(?<![\p{L}\p{N}'’-])("# + stutters.replacingOccurrences(of: "'", with: "['’]")
                                       + #")(?:[ \t]+\1)+(?![\p{L}\p{N}'’-])"#)

    /// `keep` : mots du dictionnaire personnel. Un collègue nommé Ben ne doit pas disparaître.
    static func clean(_ text: String, language: String, keep: [String] = []) -> String {
        let lang = language.lowercased()
        guard lang == "fr" || lang == "en" || lang == "auto", !text.isEmpty else { return text }
        let original = text
        var out = remove(hesitation, in: text)
        let kept = Set(keep.map(TextMatch.fold))
        if lang != "en", kept.isDisjoint(with: ["ben", "bah"]) { out = remove(ben, in: out) }
        out = stutter.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1")
        guard out != text else { return text }
        out = tidy(out)
        // Il ne restait que des hésitations : mieux vaut rendre l'original que rien du tout.
        guard out.contains(where: { $0.isLetter || $0.isNumber }) else { return original }
        return restoreCapitals(out, original: original)
    }

    /// Retire les mots trouvés, avec la virgule ou les points de suspension qui les accompagnaient.
    private static func remove(_ re: NSRegularExpression, in text: String) -> String {
        var out = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let r = Range(m.range, in: out) else { continue }
            var lo = r.lowerBound, hi = r.upperBound
            // « je, euh, pense » : une des deux virgules encadrait l'hésitation, elle part avec.
            let after = out[hi...].prefix { $0 == "," || $0 == "…" || $0 == "." }
            if after == "," || after == "…" || after.count >= 3 {
                hi = after.endIndex
            } else {
                let before = out[..<lo].reversed().prefix { $0 == " " }.count
                let comma = out.index(lo, offsetBy: -before)
                // En fin de phrase, la virgule d'avant n'a plus de raison d'être.
                if comma > out.startIndex, out[out.index(before: comma)] == ",",
                   out[hi...].first.map({ ".!?".contains($0) }) ?? true {
                    lo = out.index(before: comma)
                }
            }
            out.replaceSubrange(lo..<hi, with: "")
        }
        return out
    }

    private static func tidy(_ text: String) -> String {
        var t = text
        for (p, r) in [(#"[ \t]{2,}"#, " "), (#"[ \t]+([,.…])"#, "$1"), (#",(?:\s*,)+"#, ","),
                       (#"([.!?…])\s*,"#, "$1"), (#"(?m)^[ \t,]+"#, ""), (#"[ \t]+(?=\n|$)"#, "")] {
            t = t.replacingOccurrences(of: p, with: r, options: .regularExpression)
        }
        return t
    }

    /// « Euh, je pense » devient « Je pense » : la majuscule passe au mot qui prend la tête.
    private static func restoreCapitals(_ text: String, original: String) -> String {
        guard original.first(where: \.isLetter)?.isUppercase == true else { return text }
        var out = ""
        var startOfSentence = true
        var afterEnd = false
        for c in text {
            if c.isLetter || c.isNumber {
                out += startOfSentence ? c.uppercased() : String(c)
                startOfSentence = false
                afterEnd = false
            } else {
                out.append(c)
                if ".!?…".contains(c) { afterEnd = true }
                else if c.isWhitespace && afterEnd { startOfSentence = true }
                else if !c.isWhitespace { afterEnd = false }
            }
        }
        return out
    }
}
