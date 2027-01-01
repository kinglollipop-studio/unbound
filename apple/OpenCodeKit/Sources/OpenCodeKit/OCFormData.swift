import Foundation

/// When the Watch can send a form without a second tap, and which folder a global question answers.
enum OCWatchQuestionFlow {
    static let globalSession = "global"

    static func answerDirectory(sessionID: String, folder: String?) -> String? {
        sessionID == globalSession ? folder : nil
    }
    /// True while exactly one field is active and answerable. A choice that reveals a follow-up
    /// question leaves it false until the follow-up is answered too.
    static func shouldAutoSend(_ form: OCFormData, answers: OCFormAnswers) -> Bool {
        let result = form.evaluate(answers)
        let fields = form.fields.filter { result.activeKeys.contains($0.key) && !$0.hidden }
        return result.errors.isEmpty && fields.count == 1 && fields[0].type != "multiselect"
    }
}

struct OCFormAnswers: Equatable, Sendable {
    var strings: [String: String] = [:]
    var usingCustom: Set<String> = []
    var bools: [String: Bool] = [:]
    var multi: [String: [String]] = [:]
    var multiDraft: [String: String] = [:]

    init(form: OCFormData) {
        for f in form.fields {
            switch f.type {
            case "string":
                if let s = f.defaultValue.string {
                    strings[f.key] = s
                    if !f.options.isEmpty, f.custom, !f.options.contains(where: { $0.value == s }) { usingCustom.insert(f.key) }
                }
            case "number", "integer":
                if let d = f.defaultValue.decimal { strings[f.key] = d.description }
            case "boolean":
                if let b = f.defaultValue.bool { bools[f.key] = b }
            case "multiselect":
                var seen: Set<String> = []
                let vals = f.defaultValue.array.compactMap(\.string).filter { seen.insert($0).inserted }
                if !vals.isEmpty { multi[f.key] = vals }
            default: break
            }
        }
    }

    func customMultiText(_ field: OCFormField) -> String {
        (multiDraft[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func canToggleMulti(_ value: String, in field: OCFormField) -> Bool {
        let selected = multi[field.key] ?? []
        guard let max = field.maxItems, !selected.contains(value) else { return true }
        let draft = usingCustom.contains(field.key) ? customMultiText(field) : ""
        let extra = !draft.isEmpty && draft != value && !selected.contains(draft)
        return selected.count + (extra ? 1 : 0) < max
    }

    mutating func toggleMulti(_ value: String, in field: OCFormField) {
        guard canToggleMulti(value, in: field) else { return }
        var list = multi[field.key] ?? []
        if let index = list.firstIndex(of: value) {
            list.remove(at: index)
            if customMultiText(field) == value { multiDraft[field.key] = nil }
        } else {
            list.append(value)
            // Keep presets in card order and custom values in entry order.
            let order = field.options.map(\.value)
            list.sort { (order.firstIndex(of: $0) ?? .max) < (order.firstIndex(of: $1) ?? .max) }
        }
        multi[field.key] = list.isEmpty ? nil : list
    }

    func canAddCustomMulti(_ field: OCFormField) -> Bool {
        let text = customMultiText(field)
        return usingCustom.contains(field.key) && !text.isEmpty && multi[field.key]?.contains(text) != true
            && canToggleMulti(text, in: field)
    }

    mutating func addCustomMulti(_ field: OCFormField) {
        guard canAddCustomMulti(field) else { return }
        toggleMulti(customMultiText(field), in: field)
        multiDraft[field.key] = nil
    }

    func customMultiLimit(_ field: OCFormField) -> String? {
        let selected = multi[field.key] ?? []
        let text = customMultiText(field)
        guard usingCustom.contains(field.key), let max = field.maxItems, selected.count >= max,
              !text.isEmpty, !selected.contains(text) else { return nil }
        return "No more options can be added."
    }

}

struct OCFormEval: Sendable {
    var activeKeys: Set<String> = []
    var answers: [String: OCValue] = [:]
    var errors: [String: String] = [:]

    func hasInput(for field: OCFormField, values: OCFormAnswers) -> Bool {
        if answers[field.key] != nil { return true }
        guard field.type == "number" || field.type == "integer", let text = values.strings[field.key] else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A single optional question can be left blank when the form supplies hidden answers.
    var hasValidAnswers: Bool { !answers.isEmpty && errors.isEmpty }

    func shouldSkip(_ questions: [OCFormField]) -> Bool {
        answers.isEmpty && questions.contains { $0.type != "external" }
    }
}

/// A question from OpenCode, what has been chosen so far, and whether it can be sent.
struct OCFormData: Sendable {
    let title: String
    let status: String
    let cancelMessage: String?
    let submittedAnswer: [String: OCValue]
    let fields: [OCFormField]
    /// OpenCode calls every question from an agent "Questions" and puts the question itself below a short name.
    let isAgentQuestion: Bool

    init(raw: OCValue) {
        isAgentQuestion = raw["metadata"]["kind"].string == "question"
        title = raw["title"].string ?? ""
        status = raw["state"]["status"].string ?? "pending"
        cancelMessage = raw["state"]["message"].string
        submittedAnswer = raw["state"]["answer"].object
        fields = raw["fields"].array.enumerated().compactMap { OCFormField(index: $0.offset, raw: $0.element) }
    }

    /// What a question asks, in full.
    func headline(for field: OCFormField) -> String {
        if isAgentQuestion, let question = field.description, !question.isEmpty { return question }
        // A single question often says what it wants in the title of the form.
        return fields.count { !$0.hidden } == 1 && !title.isEmpty ? title : field.title
    }

    /// What is left to say under the question.
    func notes(for field: OCFormField) -> [String] {
        guard !isAgentQuestion else { return [] }
        let headline = headline(for: field)
        return [field.title, field.description ?? ""].filter { !$0.isEmpty && $0 != headline }
    }

    func heading(above row: String?) -> String? {
        guard !isAgentQuestion, !title.isEmpty, title != row, fields.count(where: { !$0.hidden }) > 1 else { return nil }
        return title
    }

    func questions(in eval: OCFormEval) -> [OCFormField] {
        fields.filter { !$0.hidden && eval.activeKeys.contains($0.key) }
    }

    /// The name of everything it asks, for a list.
    var summary: String {
        let asked = fields.filter { !$0.hidden }
        if !isAgentQuestion, !title.isEmpty { return title }
        guard asked.count <= 1 else { return String(localized: "\(asked.count) decisions") }
        return asked.first.map(headline) ?? ""
    }

    /// The answers in one line, as the owner saw them.
    func words(for answers: [String: OCValue]) -> String {
        let active = activeKeys(for: answers)
        let words = fields.filter { !$0.hidden && active.contains($0.key) }
            .compactMap { $0.displayAnswer(answers[$0.key]) }.filter { !$0.isEmpty }
        return words.isEmpty ? String(localized: "Answered") : words.joined(separator: ", ")
    }

    func activeKeys(for answerMap: [String: OCValue]) -> Set<String> {
        var active: Set<String> = []
        var visibleAnswers: [String: OCValue] = [:]
        for field in fields {
            if field.type == "external" || Self.whenMatches(field.when, answers: visibleAnswers) {
                active.insert(field.key)
                if let val = answerMap[field.key] { visibleAnswers[field.key] = val }
            }
        }
        return active
    }

    func evaluate(_ values: OCFormAnswers) -> OCFormEval {
        let (strings, usingCustom, bools, multi) = (values.strings, values.usingCustom, values.bools, values.multi)
        var result = OCFormEval()
        for field in fields {
            if field.type == "external" { result.activeKeys.insert(field.key); continue }
            guard Self.whenMatches(field.when, answers: result.answers) else { continue }
            result.activeKeys.insert(field.key)
            if field.hidden {
                if field.defaultValue != .null { result.answers[field.key] = field.defaultValue }
                continue
            }
            switch field.type {
            case "string":
                if !field.options.isEmpty && !usingCustom.contains(field.key) {
                    if let choice = strings[field.key], field.options.contains(where: { $0.value == choice }) {
                        result.answers[field.key] = .string(choice)
                    } else if field.required {
                        result.errors[field.key] = "Choose an option."
                    }
                } else {
                    let text = strings[field.key] ?? ""
                    let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if text.isEmpty || (field.required && blank) {
                        if field.required { result.errors[field.key] = "Enter a response." }
                    } else {
                        result.answers[field.key] = .string(text)
                        if let issue = field.validateString(text) { result.errors[field.key] = issue }
                    }
                }
            case "number", "integer":
                let trimmed = (strings[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let whole = field.type == "integer"
                if trimmed.isEmpty {
                    if field.required { result.errors[field.key] = whole ? "Enter a whole number." : "Enter a number." }
                } else if let num = Self.parseNumber(trimmed, integer: whole) {
                    result.answers[field.key] = .number(num)
                    if let min = field.minimum, num < min { result.errors[field.key] = "Enter at least \(min)." }
                    else if let max = field.maximum, num > max { result.errors[field.key] = "Enter at most \(max)." }
                } else {
                    result.errors[field.key] = whole ? "Enter a whole number." : "Enter a number."
                }
            case "boolean":
                if let value = bools[field.key] { result.answers[field.key] = .bool(value) }
                else if field.required { result.errors[field.key] = "Choose yes or no." }
            case "multiselect":
                var selected = multi[field.key] ?? []
                let own = usingCustom.contains(field.key) ? values.customMultiText(field) : ""
                if !own.isEmpty, !selected.contains(own) { selected.append(own) }
                if selected.isEmpty {
                    if field.required {
                        let need = max(1, field.minItems ?? 1)
                        result.errors[field.key] = "Choose at least \(need) \(need == 1 ? "option" : "options")."
                    }
                } else {
                    result.answers[field.key] = .array(selected.map(OCValue.string))
                    if let min = field.minItems, selected.count < min {
                        result.errors[field.key] = "Choose at least \(min) \(min == 1 ? "option" : "options")."
                    } else if let max = field.maxItems, selected.count > max {
                        result.errors[field.key] = values.customMultiLimit(field) ?? "Choose at most \(max) \(max == 1 ? "option" : "options")."
                    }
                }
            default:
                if field.required { result.errors[field.key] = "This question can’t be answered here yet." }
            }
        }
        return result
    }

    static func safeExternalURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else { return nil }
        return url
    }

    private static func whenMatches(_ conditions: [OCValue], answers: [String: OCValue]) -> Bool {
        conditions.allSatisfy { cond in
            guard let key = cond["key"].string, let op = cond["op"].string,
                  let current = answers[key] else { return false }
            let target = cond["value"]
            switch (current, target) {
            case (.string, .string), (.bool, .bool), (.number, .number):
                return op == "eq" ? current == target : (op == "neq" ? current != target : false)
            case (.array(let items), .string):
                return op == "eq" ? items.contains(target) : (op == "neq" ? !items.contains(target) : false)
            default: return false
            }
        }
    }

    private static func parseNumber(_ text: String, integer: Bool) -> Decimal? {
        if integer { return Int(text).map { Decimal($0) } }
        let sep = Locale.current.decimalSeparator ?? "."
        let norm = sep != "." && !text.contains(".") ? text.replacingOccurrences(of: sep, with: ".") : text
        guard norm.allSatisfy({ "0123456789.+-eE".contains($0) }),
              let dbl = Double(norm), dbl.isFinite,
              let dec = Decimal(string: norm, locale: Locale(identifier: "en_US_POSIX")), dec.isFinite else { return nil }
        return dec
    }
}

/// A date is picked, and sent the way OpenCode checks it.
enum OCFormDate {
    case day, moment

    init?(_ format: String?) {
        switch format {
        case "date": self = .day
        case "date-time": self = .moment
        default: return nil
        }
    }

    func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        switch self {
        case .day:
            guard text.count == 10 else { return nil }
            formatter.formatOptions = [.withFullDate, .withDashSeparatorInDate]
            // The day the person picked, wherever they are.
            formatter.timeZone = .current
            return formatter.date(from: text)
        case .moment:
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: text)
        }
    }

    func text(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = self == .day ? [.withFullDate, .withDashSeparatorInDate] : [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter.string(from: date)
    }
}

struct OCFormOption: Identifiable, Sendable {
    let id: String
    let value: String
    /// The name of the choice, without the note that recommends it.
    let label: String
    /// What happens when it is picked.
    let description: String?
    let isRecommended: Bool
    /// Why it is recommended.
    let reason: String?
    /// A picture in the project, or an artifact, that shows the choice.
    let preview: String?

    init(id: String, value: String, label: String, description: String?) {
        self.id = id
        self.value = value
        let mark = label.range(of: #"\s*\(recommended\)\s*$"#, options: [.regularExpression, .caseInsensitive])
        let name = mark.map { String(label[..<$0.lowerBound]) } ?? label
        isRecommended = mark != nil && !name.isEmpty
        self.label = name.isEmpty ? label : name
        var lines = (description ?? "").split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        func take(_ name: String) -> String? {
            guard let last = lines.lastIndex(where: { $0.contains { !$0.isWhitespace } }),
                  let range = lines[last].range(of: "^\\s*\(name):\\s*", options: [.regularExpression, .caseInsensitive]) else { return nil }
            let value = lines[last][range.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return nil }
            lines.removeSubrange(last...)
            return value
        }
        preview = take("Preview")
        reason = take("Why")
        let rest = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        self.description = rest.isEmpty ? nil : rest
    }
}

struct OCFormField: Identifiable, Sendable {
    let id: String
    let key: String
    let type: String
    let title: String
    let description: String?
    let required: Bool
    let hidden: Bool
    let when: [OCValue]
    let format: String?
    let minLength: Int?
    let maxLength: Int?
    let pattern: String?
    let placeholder: String?
    let minimum: Decimal?
    let maximum: Decimal?
    let minItems: Int?
    let maxItems: Int?
    let custom: Bool
    let options: [OCFormOption]
    let url: String?
    let defaultValue: OCValue

    var pictureChoices: Set<String> {
        Set(options.filter { $0.preview != nil }.map(\.id))
    }

    init?(index: Int, raw: OCValue) {
        guard let key = raw["key"].string, !key.isEmpty, let type = raw["type"].string else { return nil }
        id = "\(index)-\(key)"
        self.key = key
        self.type = type
        title = raw["title"].string ?? key
        description = raw["description"].string
        required = raw["required"].bool ?? false
        hidden = raw["hidden"].bool ?? false
        when = raw["when"].array
        format = raw["format"].string
        minLength = raw["minLength"].int
        maxLength = raw["maxLength"].int
        pattern = raw["pattern"].string
        placeholder = raw["placeholder"].string
        minimum = raw["minimum"].decimal
        maximum = raw["maximum"].decimal
        minItems = raw["minItems"].int
        maxItems = raw["maxItems"].int
        custom = raw["custom"].bool ?? false
        options = raw["options"].array.enumerated().compactMap { offset, item in
            guard let value = item["value"].string, let label = item["label"].string else { return nil }
            return OCFormOption(id: "\(offset)-\(value)", value: value, label: label, description: item["description"].string)
        }
        url = raw["url"].string
        defaultValue = raw["default"]
    }

    var multiline: Bool { type == "string" && format == nil }

    var prompt: String {
        if let placeholder, !placeholder.isEmpty { return placeholder }
        if type == "number" || type == "integer" {
            if let min = minimum, let max = maximum { return "From \(min) to \(max)" }
            if let min = minimum { return "At least \(min)" }
            if let max = maximum { return "At most \(max)" }
            return type == "integer" ? "Enter a whole number" : "Enter a number"
        }
        switch format {
        case "email": return "name@example.com"
        case "uri": return "https://example.com"
        case "date": return "2026-05-01"
        case "date-time": return "2026-05-01T14:30:00Z"
        default: return "Enter a response"
        }
    }

    var itemsHint: String? {
        if let min = minItems, let max = maxItems { return "Choose from \(min) to \(max) options." }
        if let min = minItems { return "Choose at least \(min) \(min == 1 ? "option" : "options")." }
        if let max = maxItems { return "Choose up to \(max) \(max == 1 ? "option" : "options")." }
        return nil
    }

    func validateString(_ value: String) -> String? {
        if let min = minLength, value.count < min { return "Use at least \(min) \(min == 1 ? "character" : "characters")." }
        if let max = maxLength, value.count > max { return "Use at most \(max) \(max == 1 ? "character" : "characters")." }
        if let pattern, let regex = try? NSRegularExpression(pattern: pattern),
           regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil {
            return "Match the requested format."
        }
        switch format {
        case "email":
            let parts = value.split(separator: "@", omittingEmptySubsequences: false)
            let ok = parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".")
                && !parts[1].hasPrefix(".") && !parts[1].hasSuffix(".") && !value.contains(where: \.isWhitespace)
            return ok ? nil : "Enter an email address."
        case "uri":
            let ok = !value.contains(where: \.isWhitespace) && (URL(string: value)?.scheme?.isEmpty == false)
            return ok ? nil : "Enter a web address."
        case "date": return OCFormDate.day.date(value) != nil ? nil : "Enter a date like 2026-05-01."
        case "date-time": return OCFormDate.moment.date(value) != nil ? nil : "Enter a date and time like 2026-05-01T14:30:00Z."
        default: return nil
        }
    }

    func displayAnswer(_ value: OCValue?) -> String? {
        guard let value, value != .null else { return nil }
        switch value {
        case .string(let s): return options.first(where: { $0.value == s })?.label ?? s
        case .number(let d): return d.description
        case .bool(let b): return b ? "Yes" : "No"
        case .array(let items):
            return items.compactMap(\.string).map { v in options.first(where: { $0.value == v })?.label ?? v }.joined(separator: ", ")
        default: return nil
        }
    }
}
