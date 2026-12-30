import Foundation

/// whisper.cpp gardé en mémoire entre deux dictées locales.
///
/// `whisper-cli` recharge le modèle à chaque phrase. `whisper-server`, fourni par le même paquet, le
/// charge une fois : il démarre dès le début de l'enregistrement, donc le modèle est prêt quand la
/// personne se tait. Il n'écoute que sur ce Mac (127.0.0.1) et s'arrête après un temps sans dictée.
actor WhisperServer {
    static let shared = WhisperServer()

    private struct Setup: Equatable {
        var binary: String
        var model: String
        var arguments: [String]
    }
    private var setup: Setup?
    private var process: Process?
    /// Gardien relié à Murmur par un tuyau : quand Murmur s'arrête, même brutalement, le tuyau se
    /// ferme et le gardien tue le serveur. Il ne reste jamais seul en mémoire.
    private var guardian: Process?
    private var lifeline: Pipe?
    private var port: UInt16 = 0
    private var ready = false
    private var idleTimer: Task<Void, Never>?
    private var active = 0

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()

    static func binary(_ cfg: Config.Transcription) -> String? {
        guard cfg.keepModelLoaded, let cli = Transcriber.whisperBinary(cfg) else { return nil }
        let path = ((cli as NSString).deletingLastPathComponent as NSString).appendingPathComponent("whisper-server")
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// Charge le modèle en avance. Sans effet s'il l'est déjà.
    func warmUp(_ cfg: Config.Transcription) {
        do { try start(cfg) } catch { Log.write("Modèle local non préchargé : \(error.localizedDescription)") }
        scheduleStop(cfg)
    }

    func transcribe(_ wav: URL, cfg: Config.Transcription, prompt: String, audioContext: Int?) async throws -> String {
        try start(cfg)
        idleTimer?.cancel()
        active += 1
        defer {
            active -= 1
            scheduleStop(cfg)
        }
        try await waitUntilReady()

        var fields = [("response_format", "json"), ("temperature", "0"), ("language", cfg.language)]
        if !prompt.isEmpty { fields.append(("prompt", prompt)) }
        fields.append(("audio_ctx", String(audioContext ?? 0)))
        let (type, body) = Multipart.body(fields: fields, wav: try Data(contentsOf: wav))
        // Sur un vieux Mac, une longue dictée locale peut prendre plusieurs minutes.
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/inference")!, timeoutInterval: 900)
        req.httpMethod = "POST"
        req.setValue(type, forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        do {
            let (data, resp) = try await Self.session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = json["text"] as? String else {
                throw MurmurError("réponse inattendue de whisper-server")
            }
            return text
        } catch {
            // Annulation ou panne : un serveur occupé par un calcul abandonné retarderait la suite.
            stop()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    func stop() {
        idleTimer?.cancel()
        idleTimer = nil
        // Le gardien d'abord : il ne doit pas viser plus tard un numéro de processus réattribué.
        if guardian?.isRunning == true { guardian?.terminate() }
        if process?.isRunning == true { process?.terminate() }
        guardian = nil
        lifeline = nil
        process = nil
        setup = nil
        ready = false
    }

    // MARK: Démarrage

    private func start(_ cfg: Config.Transcription) throws {
        guard let binary = Self.binary(cfg) else { throw MurmurError("whisper-server introuvable") }
        let model = Transcriber.modelPath(cfg)
        guard FileManager.default.fileExists(atPath: model) else { throw MurmurError("Modèle absent : \(model)") }
        let beam = cfg.greedy ? "1" : "5"
        let wanted = Setup(binary: binary, model: model,
                           arguments: ["-m", model, "-t", String(Transcriber.threadCount(cfg)), "-nt",
                                       "-l", cfg.language, "-bs", beam, "-bo", beam, "--host", "127.0.0.1"])
        if setup == wanted, process?.isRunning == true { return }
        stop()

        guard let free = Self.freePort() else { throw MurmurError("aucun port local libre") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = wanted.arguments + ["--port", String(free)]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        process = p

        let g = Process()
        let pipe = Pipe()
        g.executableURL = URL(fileURLWithPath: "/bin/sh")
        // `read` attend la fermeture du tuyau, donc la fin de Murmur.
        g.arguments = ["-c", #"while read -r _; do :; done; kill "$1" 2>/dev/null"#, "murmur-gardien", String(p.processIdentifier)]
        g.standardInput = pipe
        g.standardOutput = FileHandle.nullDevice
        g.standardError = FileHandle.nullDevice
        do { try g.run() } catch { p.terminate(); process = nil; throw error }
        guardian = g
        lifeline = pipe
        setup = wanted
        port = free
        ready = false
    }

    private func waitUntilReady() async throws {
        if ready { return }
        let url = URL(string: "http://127.0.0.1:\(port)/")!
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            try Task.checkCancellation()
            guard process?.isRunning == true else { break }
            if let (_, resp) = try? await Self.session.data(for: URLRequest(url: url, timeoutInterval: 2)),
               resp is HTTPURLResponse {
                ready = true
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        stop()
        throw MurmurError("whisper-server n'a pas démarré")
    }

    /// Libère la mémoire après un temps sans dictée locale.
    private func scheduleStop(_ cfg: Config.Transcription) {
        idleTimer?.cancel()
        guard active == 0 else { return }
        let minutes = max(1, cfg.keepModelLoadedMinutes)
        idleTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes * 60 * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.stopIfIdle()
        }
    }

    private func stopIfIdle() {
        guard active == 0, process != nil else { return }
        Log.write("Modèle local déchargé après inactivité")
        stop()
    }

    private static func freePort() -> UInt16? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                guard bind(fd, sa, len) == 0, getsockname(fd, sa, &len) == 0 else { return nil }
                return true
            }
        } == true ? UInt16(bigEndian: addr.sin_port) : nil
    }
}

/// Corps multipart commun aux API en ligne et au serveur local.
enum Multipart {
    static func body(fields: [(String, String)], wav: Data) -> (contentType: String, body: Data) {
        let boundary = "murmur-\(UUID().uuidString)"
        var d = Data()
        for (name, value) in fields {
            d.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        d.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        d.append(wav)
        d.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return ("multipart/form-data; boundary=\(boundary)", d)
    }
}

/// Version compressée (8 bits) du modèle local : même texte sur les essais, bien moins de calcul sur
/// les Mac Intel. Fabriquée une fois sur ce Mac à partir du modèle téléchargé.
enum CompactModel {
    static func path(for original: String) -> String {
        (original as NSString).deletingPathExtension + "-q8_0.bin"
    }

    /// Les Mac Apple Silicon calculent sur la puce graphique : le gain n'y a pas été mesuré.
    static var useful: Bool {
        #if arch(x86_64)
        return true
        #else
        return false
        #endif
    }

    /// Crée le modèle compressé en arrière-plan s'il manque. Un échec laisse le modèle d'origine en place.
    static func prepare(_ cfg: Config.Transcription) {
        guard useful, cfg.compactModel, let cli = Transcriber.whisperBinary(cfg) else { return }
        let source = Transcriber.originalModelPath(cfg)
        let target = path(for: source)
        let tool = ((cli as NSString).deletingLastPathComponent as NSString).appendingPathComponent("whisper-quantize")
        let fm = FileManager.default
        guard fm.fileExists(atPath: source), !fm.fileExists(atPath: target), fm.isExecutableFile(atPath: tool),
              !(source as NSString).lastPathComponent.contains("-q") else { return }
        DispatchQueue.global(qos: .utility).async {
            let partial = target + ".part"
            try? fm.removeItem(atPath: partial)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = [source, partial, "q8_0"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
                guard p.terminationStatus == 0 else { throw MurmurError("code \(p.terminationStatus)") }
                try fm.moveItem(atPath: partial, toPath: target)
                Log.write("Modèle local compressé prêt : \((target as NSString).lastPathComponent)")
            } catch {
                try? fm.removeItem(atPath: partial)
                Log.write("Compression du modèle local impossible : \(error.localizedDescription)")
            }
        }
    }
}
