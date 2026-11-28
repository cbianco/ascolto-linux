import Foundation
import Translation

private struct Request: Decodable {
    let id: Int
    let op: String?
    let text: String?
    let source: String
    let target: String
}

private struct Response: Encodable {
    let id: Int
    let ok: Bool
    var text: String?
    var error: String?
    var status: String?
}

private func emit(_ response: Response) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    guard let data = try? encoder.encode(response) else { return }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([0x0a]))
}

@main
struct TranslateHelper {
    static func main() async {
        var sessions: [String: TranslationSession] = [:]
        let availability = LanguageAvailability()

        while let line = readLine() {
            guard let data = line.data(using: .utf8),
                  let request = try? JSONDecoder().decode(Request.self, from: data) else {
                continue
            }

            let source = Locale.Language(identifier: request.source)
            let target = Locale.Language(identifier: request.target)

            if request.op == "status" {
                let status = await availability.status(from: source, to: target)
                let name: String
                switch status {
                case .installed: name = "installed"
                case .supported: name = "supported"
                case .unsupported: name = "unsupported"
                @unknown default: name = "unsupported"
                }
                emit(Response(id: request.id, ok: true, status: name))
                continue
            }

            guard let text = request.text, !text.isEmpty else {
                emit(Response(id: request.id, ok: true, text: ""))
                continue
            }
            if request.source == request.target {
                emit(Response(id: request.id, ok: false, error: "same_language"))
                continue
            }

            let key = "\(request.source)->\(request.target)"
            let session: TranslationSession
            if let cached = sessions[key] {
                session = cached
            } else {
                let created = TranslationSession(installedSource: source, target: target)
                sessions[key] = created
                session = created
            }

            do {
                let translated = try await session.translate(text)
                emit(Response(id: request.id, ok: true, text: translated.targetText))
            } catch {
                let code: String
                if TranslationError.notInstalled ~= error {
                    code = "not_installed"
                } else if TranslationError.unsupportedLanguagePairing ~= error {
                    code = "unsupported_pair"
                } else if TranslationError.alreadyCancelled ~= error {
                    code = "cancelled"
                } else {
                    code = "translation_failed"
                }
                emit(Response(id: request.id, ok: false, error: code))
            }
        }
    }
}
