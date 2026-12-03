import Foundation

/// What the search field asks for: `app:Name` terms (`app:"Two Words"` for a name with spaces) keep the items copied
/// from any of those apps, and the rest of the query is looked for in the text and the name of the card.
public struct SearchQuery: Equatable, Sendable {
    private static let appPrefix = "app:"
    private static let quote: Character = "\""

    /// Each matches any app whose name contains it, ignoring case and accents.
    public let appNames: [String]
    /// Empty matches every item.
    public let text: String

    public init(_ query: String) {
        var appNames: [String] = []
        var textParts: [Substring] = []
        var textStart = query.startIndex
        var index = query.startIndex
        while index < query.endIndex {
            guard Self.isWordStart(index, in: query), let term = Self.appTerm(startingAt: index, in: query) else {
                index = query.index(after: index)
                continue
            }
            textParts.append(query[textStart..<index])
            if !term.name.isEmpty {
                appNames.append(term.name)
            }
            index = term.end
            textStart = term.end
        }
        textParts.append(query[textStart...])
        self.appNames = appNames
        text = textParts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    public func matches(_ item: ClipItem) -> Bool {
        matchesApp(item) && matchesText(item)
    }

    private func matchesApp(_ item: ClipItem) -> Bool {
        guard !appNames.isEmpty else {
            return true
        }
        guard let name = item.sourceAppName else {
            return false
        }
        return appNames.contains { name.localizedStandardContains($0) }
    }

    private func matchesText(_ item: ClipItem) -> Bool {
        guard !text.isEmpty else {
            return true
        }
        // Typing part of a password must not single out its card. By its name too: it is what the user called it,
        // and all there is to find an image by.
        return !item.isConcealed
            && [item.text, item.customName].contains { $0?.localizedStandardContains(text) ?? false }
    }

    private static func isWordStart(_ index: String.Index, in query: String) -> Bool {
        index == query.startIndex || query[query.index(before: index)].isWhitespace
    }

    /// The `app:` term at `start`, if there is one; a quote left open (still being typed) runs to the end.
    private static func appTerm(startingAt start: String.Index, in query: String) -> (name: String, end: String.Index)? {
        let rest = query[start...]
        guard rest.prefix(appPrefix.count).lowercased() == appPrefix else {
            return nil
        }
        let value = rest.dropFirst(appPrefix.count)
        let name: Substring
        let end: String.Index
        if value.first == quote {
            let quoted = value.dropFirst()
            let closing = quoted.firstIndex(of: quote)
            name = quoted[..<(closing ?? quoted.endIndex)]
            end = closing.map(query.index(after:)) ?? query.endIndex
        } else {
            end = value.firstIndex(where: \.isWhitespace) ?? query.endIndex
            name = value[..<end]
        }
        return (name.trimmingCharacters(in: .whitespaces), end)
    }
}
