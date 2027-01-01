import Foundation

enum OCSignInReason {
    static func display(_ value: String?, limit: Int = 180) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= limit,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }) else { return nil }
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }

    static func response(_ bytes: Data, hiding submitted: [String], authorization: String?) -> String? {
        guard bytes.count <= 8_192, let body = try? JSONDecoder().decode(OCValue.self, from: bytes) else { return nil }
        var secrets = submitted
        if let authorization, authorization.hasPrefix("Basic ") {
            let encoded = String(authorization.dropFirst(6))
            secrets += [authorization, encoded]
            if let decoded = Data(base64Encoded: encoded).flatMap({ String(data: $0, encoding: .utf8) }),
               let colon = decoded.firstIndex(of: ":") {
                secrets += [decoded, String(decoded[decoded.index(after: colon)...])]
            }
        }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let spellings = Set(secrets.flatMap { secret in
            [secret, secret.trimmingCharacters(in: .whitespacesAndNewlines), secret.removingPercentEncoding,
             secret.addingPercentEncoding(withAllowedCharacters: unreserved)]
                .compactMap { $0 }.filter { !$0.isEmpty }
        }).sorted { $0.utf8.count > $1.utf8.count }
        for candidate in [body["message"].string, body["data"]["message"].string, body["error"]["message"].string, body["error"].string] {
            guard let text = display(candidate), !text.contains(where: \.isNewline) else { continue }
            let clean = spellings.reduce(text) { $0.replacingOccurrences(of: $1, with: "…", options: .caseInsensitive) }
            guard let reason = display(clean), reason.contains(where: { $0.isLetter || $0.isNumber }),
                  !spellings.contains(where: { reason.range(of: $0, options: .caseInsensitive) != nil }) else { continue }
            return reason
        }
        return nil
    }
}
