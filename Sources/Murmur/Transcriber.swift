import Foundation

struct MurmurError: LocalizedError {
    let message: String
    /// Code HTTP quand l'erreur vient d'une API, 0 sinon.
    var status = 0
    /// Limite de requêtes atteinte (429) : délai annoncé par l'API avant de pouvoir réessayer.
    var retryAfter: Double?
    init(_ message: String, status: Int = 0, retryAfter: Double? = nil) {
        self.message = message
        self.status = status
        self.retryAfter = retryAfter
    }
    var isRateLimit: Bool { status == 429 }
    var errorDescription: String? { message }
}

enum Transcriber {
    /// Résout le fournisseur configuré ("auto" préfère Groq, puis OpenAI, puis local).
    static func resolvedProvider(_ cfg: Config.Transcription, env: [String: String]) -> String {
        let p = cfg.provider.lowercased()
        guard p == "auto" else { return p }
        if env["GROQ_API_KEY"] != nil { return "groq" }
        if env["OPENAI_API_KEY"] != nil { return "openai" }
        return "local"
    }

    /// Amorce glissée en tête du prompt de Whisper pour les dictées en français : Whisper imite le
    /// style du prompt, il garde donc les termes anglais au lieu de les écrire « à la française ».
    static let bilingualPrimer = "Dictée en français, avec des termes anglais gardés tels quels : prompt, workflow, landing page, build, deploy."

    /// Transcrit le fichier et renvoie le texte avec le fournisseur réellement utilisé, qui peut
    /// différer du fournisseur configuré quand l'API est tombée et que le repli local a pris le relais.
    /// `previousText` : fin du morceau précédent, pour les dictées découpées en morceaux.
    /// `onFallback` : appelé au moment du basculement vers le local, pour prévenir l'utilisateur.
    /// `onWait` : appelé avec le nombre de secondes quand il faut attendre la fin d'une limite de requêtes.
    static func transcribe(_ wav: URL, cfg: Config.Transcription, env: [String: String],
                           vocabulary: Vocabulary = .empty, previousText: String = "",
                           allowFallback: Bool = true,
                           onFallback: (() async -> Void)? = nil,
                           onWait: ((Double) async -> Void)? = nil) async throws -> (text: String, provider: String) {
        let provider = resolvedProvider(cfg, env: env)
        let prompt = whisperPrompt(cfg: cfg, vocabulary: vocabulary, previousText: previousText)
        let raw: String
        switch provider {
        case "local":
            raw = try await local(wav, cfg: cfg, prompt: prompt)
        case "groq", "openai":
            do {
                raw = try await apiWithRetry(wav, provider: provider, cfg: cfg, env: env, prompt: prompt, onWait: onWait)
            } catch {
                guard allowFallback, cfg.fallbackToLocal, isTransient(error), !Task.isCancelled,
                      localAvailable(cfg) else { throw error }
                Log.write("\(provider) injoignable (\(error.localizedDescription)), bascule sur la transcription locale")
                await onFallback?()
                return (scrub(try await local(wav, cfg: cfg, prompt: prompt)), "local (repli)")
            }
        default:
            throw MurmurError("transcription.provider inconnu : \"\(cfg.provider)\"")
        }
        return (scrub(raw), provider)
    }

    /// Le prompt de l'utilisateur reste prioritaire, puis l'amorce bilingue et les termes du
    /// dictionnaire, dans la limite des 224 tokens acceptés par Whisper. Pour un morceau de dictée
    /// découpée, la fin du morceau précédent passe en dernier : c'est ce que Whisper lit comme
    /// « ce qui vient d'être dit », ce qui garde la ponctuation et l'orthographe cohérentes.
    static func whisperPrompt(cfg: Config.Transcription, vocabulary: Vocabulary, previousText: String) -> String {
        var base = cfg.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if cfg.bilingualHint && cfg.language.lowercased() == "fr" {
            base = base.isEmpty ? bilingualPrimer : base + " " + bilingualPrimer
        }
        let tail = String(previousText.suffix(200)).trimmingCharacters(in: .whitespaces)
        let budget = Vocabulary.whisperPromptMaxChars - (tail.isEmpty ? 0 : tail.count + 1)
        let prompt = vocabulary.whisperPrompt(appendingTo: base, maxChars: budget)
        guard !tail.isEmpty else { return prompt }
        return prompt.isEmpty ? tail : prompt + " " + tail
    }

    static func localAvailable(_ cfg: Config.Transcription) -> Bool {
        whisperBinary(cfg) != nil && FileManager.default.fileExists(atPath: modelPath(cfg))
    }

    /// Panne passagère qui mérite une nouvelle tentative : réseau, délai dépassé, erreur serveur
    /// ou quota momentané. Une clé invalide ou un modèle inconnu échoueraient à l'identique.
    static func isTransient(_ error: Error) -> Bool {
        if let e = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                    .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed].contains(e.code)
        }
        if let e = error as? MurmurError { return e.status >= 500 || e.status == 429 }
        // Connexion refusée sous le réseau (pare-feu, VPN, filtre) : l'erreur remonte en POSIX.
        return (error as NSError).domain == NSPOSIXErrorDomain
    }

    /// Attente la plus longue acceptée quand la limite de requêtes est atteinte. Au-delà (quota du
    /// jour épuisé, par exemple), le repli local est plus rapide.
    static let maxRateLimitWait = 12.0

    private static func apiWithRetry(_ wav: URL, provider: String, cfg: Config.Transcription,
                                     env: [String: String], prompt: String,
                                     onWait: ((Double) async -> Void)?) async throws -> String {
        let isGroq = provider == "groq"
        let keyName = isGroq ? "GROQ_API_KEY" : "OPENAI_API_KEY"
        guard let key = env[keyName] else { throw MurmurError("\(keyName) absente du .env") }
        let endpoint = isGroq ? "https://api.groq.com/openai/v1/audio/transcriptions"
                              : "https://api.openai.com/v1/audio/transcriptions"
        let model = isGroq ? cfg.groqModel : cfg.openaiModel
        do {
            return try await api(wav, endpoint: endpoint, key: key, model: model, cfg: cfg, prompt: prompt)
        } catch let error as MurmurError where error.isRateLimit {
            return try await afterRateLimit(error, model: model, fallbackModel: isGroq ? cfg.groqFallbackModel : "",
                                            onWait: onWait) {
                try await api(wav, endpoint: endpoint, key: key, model: $0, cfg: cfg, prompt: prompt)
            }
        } catch {
            // Hors ligne, une seconde tentative immédiate n'a aucune chance : on passe au repli.
            let offline = (error as? URLError)?.code == .notConnectedToInternet
            guard isTransient(error), !offline, !Task.isCancelled else { throw error }
            Log.write("Transcription \(provider) : \(error.localizedDescription), nouvelle tentative")
            return try await api(wav, endpoint: endpoint, key: key, model: model, cfg: cfg, prompt: prompt)
        }
    }

    /// Limite de requêtes atteinte : réessayer aussitôt échouerait à l'identique. Le modèle de
    /// secours, qui a son propre compteur, répond sans attendre ; s'il est limité lui aussi, on
    /// patiente le temps annoncé par l'API, puis on retente une fois.
    private static func afterRateLimit(_ first: MurmurError, model: String, fallbackModel: String,
                                       onWait: ((Double) async -> Void)?,
                                       call: (String) async throws -> String) async throws -> String {
        var limit = first
        var next = model
        if !fallbackModel.isEmpty && fallbackModel != model {
            Log.write("Limite de requêtes atteinte sur \(model), passage à \(fallbackModel)")
            do {
                return try await call(fallbackModel)
            } catch let error as MurmurError where error.isRateLimit {
                // Le premier des deux modèles à se libérer sera le bon.
                if (error.retryAfter ?? .infinity) < (first.retryAfter ?? .infinity) {
                    limit = error
                    next = fallbackModel
                }
            }
        }
        let wait = (limit.retryAfter ?? 6) + 0.3
        guard wait <= maxRateLimitWait else { throw limit }
        Log.write(String(format: "Limite de requêtes atteinte, nouvelle tentative dans %.1f s", wait))
        await onWait?(wait)
        try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        return try await call(next)
    }

    /// Génériques de sous-titres appris par Whisper sur les vidéos : il les « entend » dans le
    /// silence ou le souffle. Ils n'ont aucune chance d'être dictés, on les retire où qu'ils soient.
    private static let subtitleCredits =
        #"\s*[^.!?\n]{0,60}Amara\.org[^.!?\n]{0,40}[.!?]?|\s*(Sous[-‑]titrage (Société Radio-Canada|ST' ?\d+|FR\b[^.!?\n]{0,40}|MFP\b[^.!?\n]{0,20})|Sous[-‑]titres réalisés (par|pour) [^.!?\n]{0,50}|Subtitles by [^.!?\n]{0,50})[.!?]?"#

    /// Formules de fin de vidéo : on ne les retire que si elles forment TOUTE la transcription,
    /// parce qu'un script de contenu peut très bien contenir « abonnez-vous » pour de vrai.
    private static let outroOnly =
        #"^(merci d.avoir regardé( cette vidéo)?|merci à tous|abonnez-vous( à la chaîne)?|n.oubliez pas de vous abonner|thanks? (you )?for watching|thank you)[\s.!…]*$"#

    /// Retire les marqueurs non vocaux de Whisper ([BLANK_AUDIO], (musique), ♪), les génériques de
    /// sous-titres inventés, et compacte les espaces.
    static func scrub(_ text: String) -> String {
        var t = text.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*(music|musique|silence|blank|inaudible|applause|applaudissements|laughs?|rires?)[^)]*\)|♪"#,
                                          with: " ", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: subtitleCredits, with: " ", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.range(of: outroOnly, options: [.regularExpression, .caseInsensitive]) != nil { return "" }
        return t
    }

    // MARK: whisper.cpp

    static func whisperBinary(_ cfg: Config.Transcription) -> String? {
        let fm = FileManager.default
        if !cfg.whisperBinary.isEmpty {
            return fm.isExecutableFile(atPath: cfg.whisperBinary) ? cfg.whisperBinary : nil
        }
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin"]
        dirs += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in dirs {
            for name in ["whisper-cli", "whisper-cpp"] {
                let path = (dir as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: path) { return path }
            }
        }
        return nil
    }

    static func threadCount(_ cfg: Config.Transcription) -> Int {
        cfg.threads > 0 ? cfg.threads : max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 1))
    }

    /// Le modèle réellement utilisé : sa version compressée quand elle existe et qu'elle aide.
    static func modelPath(_ cfg: Config.Transcription) -> String {
        let original = originalModelPath(cfg)
        let compact = CompactModel.path(for: original)
        return cfg.compactModel && CompactModel.useful && FileManager.default.fileExists(atPath: compact) ? compact : original
    }

    static func originalModelPath(_ cfg: Config.Transcription) -> String {
        let m = cfg.localModel
        if m.hasPrefix("/") || m.hasPrefix("~") { return (m as NSString).expandingTildeInPath }
        return Paths.modelsDir.appendingPathComponent("ggml-\(m).bin").path
    }

    /// Whisper encode toujours une fenêtre de 30 s (1500 trames). La réduire à la durée du clip
    /// rend les dictées courtes plusieurs fois plus rapides sur CPU. 16 kHz mono 16 bits = 32 ko/s.
    /// nil = fenêtre complète.
    private static func audioContext(_ wav: URL, cfg: Config.Transcription) -> Int? {
        guard cfg.shrinkAudioContext else { return nil }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: wav.path)[.size] as? Int) ?? 0
        let seconds = Double(max(0, bytes - 44)) / 32_000
        guard seconds < 28 else { return nil }
        // Marge généreuse : une fenêtre trop serrée fait sauter le début du clip.
        let frames = Int(((seconds * 1.5 + 5) * 50 / 64).rounded(.up)) * 64
        return min(1500, max(256, frames))
    }

    private static func local(_ wav: URL, cfg: Config.Transcription, prompt: String) async throws -> String {
        guard let bin = whisperBinary(cfg) else {
            throw MurmurError("whisper-cli introuvable. Lance : brew install whisper-cpp")
        }
        let model = modelPath(cfg)
        guard FileManager.default.fileExists(atPath: model) else {
            throw MurmurError("Modèle absent : \(model). Lance scripts/download-model.sh \(cfg.localModel)")
        }
        let context = audioContext(wav, cfg: cfg)
        if WhisperServer.binary(cfg) != nil {
            do {
                return try await WhisperServer.shared.transcribe(wav, cfg: cfg, prompt: prompt, audioContext: context)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                Log.write("Modèle en mémoire indisponible (\(error.localizedDescription)), passage à whisper-cli")
            }
        }
        var args = ["-m", model, "-f", wav.path, "-nt", "-np", "-l", cfg.language, "-t", String(threadCount(cfg))]
        if !prompt.isEmpty { args += ["--prompt", prompt] }
        if cfg.greedy { args += ["-bs", "1", "-bo", "1"] }
        if let context { args += ["-ac", String(context)] }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = args
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                // Lecture des pipes en arrière-plan pour qu'une sortie volumineuse ne bloque pas le processus.
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try process.run()
                    } catch {
                        cont.resume(throwing: error)
                        return
                    }
                    let stdout = out.fileHandleForReading.readDataToEndOfFile()
                    let stderr = err.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    if process.terminationReason == .uncaughtSignal {
                        cont.resume(throwing: CancellationError())
                    } else if process.terminationStatus != 0 {
                        let tail = String(decoding: stderr.suffix(400), as: UTF8.self)
                        cont.resume(throwing: MurmurError("whisper-cli a quitté avec le code \(process.terminationStatus) : \(tail)"))
                    } else {
                        cont.resume(returning: String(decoding: stdout, as: UTF8.self))
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    // MARK: Groq / OpenAI (endpoint multipart compatible OpenAI)

    private static func api(_ wav: URL, endpoint: String, key: String, model: String, cfg: Config.Transcription, prompt: String) async throws -> String {
        var fields = [("model", model), ("response_format", "json"), ("temperature", "0")]
        if cfg.language != "auto" { fields.append(("language", cfg.language)) }
        if !prompt.isEmpty { fields.append(("prompt", prompt)) }
        let (contentType, body) = Multipart.body(fields: fields, wav: try Data(contentsOf: wav))

        // Délai proportionnel à la durée : une dictée de 5 s qui n'a pas répondu en 10 s est
        // bloquée, inutile d'attendre une minute avant de réessayer. 16 kHz mono 16 bits = 32 ko/s.
        let seconds = Double(max(0, body.count - 44)) / 32_000
        var req = URLRequest(url: URL(string: endpoint)!, timeoutInterval: min(60, 8 + seconds * 0.5))
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let json = try await HTTP.json(req)
        guard let text = json["text"] as? String else { throw MurmurError("La réponse de transcription ne contient pas de texte") }
        return text
    }
}

enum HTTP {
    /// Modifiable pour que les tests puissent simuler les réponses de l'API.
    static var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpCookieStorage = nil
        return URLSession(configuration: c)
    }()

    static func json(_ req: URLRequest) async throws -> [String: Any] {
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 {
            let wait = retryDelay(header: (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"),
                                  body: String(decoding: data.prefix(2000), as: UTF8.self))
            let hint = wait.map { String(format: ", libre dans %.0f s", $0.rounded(.up)) } ?? ""
            throw MurmurError("Limite de requêtes atteinte\(hint)", status: status, retryAfter: wait)
        }
        guard (200..<300).contains(status) else {
            let snippet = String(decoding: data.prefix(300), as: UTF8.self)
            throw MurmurError("HTTP \(status) de \(req.url?.host ?? "l'API") : \(snippet)", status: status)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MurmurError("Réponse inattendue de \(req.url?.host ?? "l'API")")
        }
        return obj
    }

    /// Délai avant de réessayer : en-tête Retry-After, sinon la phrase de Groq
    /// (« Please try again in 6s », « 1m30.5s », « 750ms »). nil si l'API n'en dit rien.
    static func retryDelay(header: String?, body: String) -> Double? {
        if let header, let s = Double(header.trimmingCharacters(in: .whitespaces)), s >= 0 { return s }
        let pattern = #"try again in (?:(\d+)h)?(?:(\d+)m(?!s))?(?:([\d.]+)(ms|s))?"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let m = re.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)) else { return nil }
        func group(_ i: Int) -> String? { Range(m.range(at: i), in: body).map { String(body[$0]) } }
        guard group(1) != nil || group(2) != nil || group(3) != nil else { return nil }
        let seconds = (group(3).flatMap(Double.init) ?? 0) * (group(4)?.lowercased() == "ms" ? 0.001 : 1)
        return (group(1).flatMap(Double.init) ?? 0) * 3600 + (group(2).flatMap(Double.init) ?? 0) * 60 + seconds
    }
}
