import Foundation

/// Full SpaceSniffer filter parser supporting file masks, folder masks (`\` and `/`),
/// fuzzy size/age directives, tag expressions, macOS/APFS attributes, file classes,
/// negation (`|`), and `;` combinations.
public enum FilterParser {
    public static func parse(_ raw: String, config: AppConfig = AppConfig()) throws -> CompiledFilter {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }

        let rawParts = trimmed.split(separator: ";").map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }

        var posFileMasks: [WildcardMask] = []
        var negFileMasks: [WildcardMask] = []
        var posFolderMasks: [WildcardMask] = []
        var negFolderMasks: [WildcardMask] = []
        var posTags: [TagExpression] = []
        var negTags: [TagExpression] = []
        var posClasses: [FileClassCondition] = []
        var negClasses: [FileClassCondition] = []
        var sizeConds: [SizeCondition] = []
        var ageConds: [AgeCondition] = []
        var attrConds: [AttributeExpression] = []
        var dupMode: DuplicateFilterMode = .none

        for part in rawParts {
            var token = part
            var isNegated = false
            if token.hasPrefix("|") {
                isNegated = true
                token = String(token.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if token.isEmpty { continue }

            // 1. Colon-prefixed filters (:dup, :class:, :attr:, :tag:, or legacy :red/:1/:all)
            if token.hasPrefix(":") {
                let lower = token.lowercased()
                if lower == ":dup" || lower == ":dups" || lower == ":duplicate" || lower == ":duplicates" {
                    dupMode = isNegated ? .exclude : .includeOnly
                    continue
                }
                if lower.hasPrefix(":class:") {
                    let className = String(token.dropFirst(":class:".count)).trimmingCharacters(in: .whitespaces)
                    guard let fc = config.fileClass(named: className) else {
                        throw FilterParseError.unknownFileClass(className)
                    }
                    let cond = FileClassCondition(
                        className: fc.name,
                        extensions: Set(fc.extensions),
                        isNegated: isNegated
                    )
                    if isNegated { negClasses.append(cond) } else { posClasses.append(cond) }
                    continue
                }
                if lower.hasPrefix(":attrs:") || lower.hasPrefix(":attr:") {
                    let body = lower.hasPrefix(":attrs:")
                        ? String(token.dropFirst(":attrs:".count))
                        : String(token.dropFirst(":attr:".count))
                    let attrExpr = try parseAttributeExpression(body, isNegated: isNegated, original: part)
                    attrConds.append(attrExpr)
                    continue
                }
                if lower.hasPrefix(":tags:") || lower.hasPrefix(":tag:") {
                    let body = lower.hasPrefix(":tags:")
                        ? String(token.dropFirst(":tags:".count))
                        : String(token.dropFirst(":tag:".count))
                    let tagExpr = try parseTagExpression(body, isNegated: isNegated, original: part)
                    if isNegated { negTags.append(tagExpr) } else { posTags.append(tagExpr) }
                    continue
                }
                // Shorthand tag filter (:1, :red, :r, :all, :a)
                let body = String(token.dropFirst())
                let tagExpr = try parseTagExpression(body, isNegated: isNegated, original: part)
                if isNegated { negTags.append(tagExpr) } else { posTags.append(tagExpr) }
                continue
            }

            // 2. Folder mask (`\folder` or macOS convenience `/folder`)
            if token.hasPrefix("\\") || token.hasPrefix("/") {
                let maskBody = String(token.dropFirst()).trimmingCharacters(in: .whitespaces)
                if !maskBody.isEmpty {
                    let wm = WildcardMask(pattern: maskBody, isNegated: isNegated)
                    if isNegated { negFolderMasks.append(wm) } else { posFolderMasks.append(wm) }
                }
                continue
            }

            // 3. Size or Age comparison (contains '>' or '<')
            if token.contains(">") || token.contains("<") {
                if let parsed = try parseComparison(token, isNegated: isNegated, original: part) {
                    switch parsed {
                    case .size(let sc): sizeConds.append(sc)
                    case .age(let ac): ageConds.append(ac)
                    }
                    continue
                }
            }

            // 4. File name mask
            let wm = WildcardMask(pattern: token, isNegated: isNegated)
            if isNegated { negFileMasks.append(wm) } else { posFileMasks.append(wm) }
        }

        return CompiledFilter(
            rawQuery: trimmed,
            positiveFileMasks: posFileMasks,
            negativeFileMasks: negFileMasks,
            positiveFolderMasks: posFolderMasks,
            negativeFolderMasks: negFolderMasks,
            positiveTags: posTags,
            negativeTags: negTags,
            positiveClasses: posClasses,
            negativeClasses: negClasses,
            sizeConditions: sizeConds,
            ageConditions: ageConds,
            attributeConditions: attrConds,
            duplicateMode: dupMode
        )
    }

    // MARK: - Comparison (Size / Age)

    private enum ParsedComparison {
        case size(SizeCondition)
        case age(AgeCondition)
    }

    private static func parseComparison(_ token: String, isNegated: Bool, original: String) throws -> ParsedComparison? {
        // Locate first '<' or '>'
        guard let opIndex = token.firstIndex(where: { $0 == "<" || $0 == ">" }) else { return nil }
        let prefix = String(token[..<opIndex]).trimmingCharacters(in: .whitespaces).lowercased()
        let afterOp = token.index(after: opIndex)
        let op: ComparisonOp
        let rhsStart: String.Index
        if afterOp < token.endIndex && token[afterOp] == "=" {
            op = token[opIndex] == ">" ? .greaterThanOrEqual : .lessThanOrEqual
            rhsStart = token.index(after: afterOp)
        } else {
            op = token[opIndex] == ">" ? .greaterThan : .lessThan
            rhsStart = afterOp
        }

        let rhs = String(token[rhsStart...]).trimmingCharacters(in: .whitespaces).lowercased()
        // Parse numeric value + unit
        var numStr = ""
        var unitStr = ""
        var inNumber = true
        for ch in rhs {
            if inNumber && (ch.isNumber || ch == ".") {
                numStr.append(ch)
            } else if !ch.isWhitespace {
                inNumber = false
                unitStr.append(ch)
            }
        }
        guard let number = Double(numStr) else {
            throw FilterParseError.invalidSizeFilter(original)
        }

        // Determine if unit is size or age
        if let sizeMultiplier = parseSizeUnit(unitStr) {
            let dim = resolveSizeDimension(prefix)
            return .size(SizeCondition(
                dimension: dim,
                op: op,
                bytes: UInt64(max(0, number * sizeMultiplier)),
                isNegated: isNegated
            ))
        }

        if let ageMultiplier = parseAgeUnit(unitStr) {
            let dim = resolveDateDimension(prefix)
            return .age(AgeCondition(
                dimension: dim,
                op: op,
                seconds: number * ageMultiplier,
                isNegated: isNegated
            ))
        }

        // If no unit specified, infer from prefix (or default to bytes)
        if unitStr.isEmpty {
            if isDatePrefix(prefix) {
                throw FilterParseError.invalidAgeFilter(original)
            }
            let dim = resolveSizeDimension(prefix)
            return .size(SizeCondition(
                dimension: dim,
                op: op,
                bytes: UInt64(max(0, number)),
                isNegated: isNegated
            ))
        }

        if isDatePrefix(prefix) {
            throw FilterParseError.invalidAgeFilter(original)
        }
        throw FilterParseError.invalidSizeFilter(original)
    }

    private static func parseSizeUnit(_ unit: String) -> Double? {
        switch unit {
        case "b", "byte", "bytes": return 1
        case "k", "kb", "kib": return 1024
        case "m", "mb", "mib": return 1024 * 1024
        case "g", "gb", "gib": return 1024 * 1024 * 1024
        case "t", "tb", "tib": return 1024 * 1024 * 1024 * 1024
        default: return nil
        }
    }

    private static func parseAgeUnit(_ unit: String) -> TimeInterval? {
        switch unit {
        case "s", "sec", "secs", "second", "seconds": return 1
        case "min", "mins", "minute", "minutes": return 60
        case "h", "hr", "hrs", "hour", "hours": return 3600
        case "d", "day", "days": return 86400
        case "w", "wk", "wks", "week", "weeks": return 86400 * 7
        case "mo", "mon", "month", "months": return 86400 * 30
        case "y", "yr", "yrs", "year", "years": return 86400 * 365
        default: return nil
        }
    }

    private static func resolveSizeDimension(_ prefix: String) -> SizeDimension {
        if prefix.isEmpty { return .diskSize }
        // Fuzzy match: logical / file / size -> logicalSize; disk / cluster -> diskSize
        if fuzzyMatches(prefix, targets: ["disksize", "clustersize"]) {
            return .diskSize
        }
        if fuzzyMatches(prefix, targets: ["logicalsize", "filesize", "size"]) {
            return .logicalSize
        }
        return .diskSize
    }

    private static func isDatePrefix(_ prefix: String) -> Bool {
        !prefix.isEmpty && fuzzyMatches(prefix, targets: ["creation", "created", "modify", "modification", "access", "accessed"])
    }

    private static func resolveDateDimension(_ prefix: String) -> DateDimension {
        if prefix.isEmpty { return .modified }
        if fuzzyMatches(prefix, targets: ["creation", "created", "create"]) { return .created }
        if fuzzyMatches(prefix, targets: ["access", "accessed"]) { return .accessed }
        return .modified
    }

    /// Subsequence fuzzy matching just like SpaceSniffer's directive parser (e.g. `dsk` -> `disksize`, `cr` -> `creation`).
    private static func fuzzyMatches(_ input: String, targets: [String]) -> Bool {
        let needle = Array(input)
        guard !needle.isEmpty else { return false }
        for target in targets {
            var ni = 0
            for ch in target {
                if ch == needle[ni] {
                    ni += 1
                    if ni == needle.count { return true }
                }
            }
        }
        return false
    }

    // MARK: - Tag Parsing

    private static func parseTagExpression(_ raw: String, isNegated: Bool, original: String) throws -> TagExpression {
        let body = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !body.isEmpty else { throw FilterParseError.invalidTagFilter(original) }

        var includeAll = false
        var included: Set<TagColor> = []
        var excluded: Set<TagColor> = []

        // Tokenize by +, -, ,
        var currentSign: Character = "+"
        var buffer = ""

        func flush() throws {
            let item = buffer.trimmingCharacters(in: .whitespaces)
            buffer = ""
            guard !item.isEmpty else { return }
            if item == "a" || item == "all" {
                if currentSign == "-" {
                    excluded.formUnion([.red, .yellow, .green, .blue])
                } else {
                    includeAll = true
                }
                return
            }
            guard let color = parseSingleTag(item) else {
                throw FilterParseError.invalidTagFilter(original)
            }
            if currentSign == "-" {
                excluded.insert(color)
            } else {
                included.insert(color)
            }
        }

        for ch in body {
            if ch == "+" || ch == "," {
                try flush()
                currentSign = "+"
            } else if ch == "-" {
                try flush()
                currentSign = "-"
            } else {
                buffer.append(ch)
            }
        }
        try flush()

        return TagExpression(
            includeAll: includeAll,
            included: included,
            excluded: excluded,
            isNegated: isNegated
        )
    }

    private static func parseSingleTag(_ s: String) -> TagColor? {
        switch s {
        case "1", "r", "red": return .red
        case "2", "y", "yel", "yellow": return .yellow
        case "3", "g", "grn", "green": return .green
        case "4", "b", "blu", "blue": return .blue
        default: return nil
        }
    }

    // MARK: - Attribute Parsing

    private static func parseAttributeExpression(_ raw: String, isNegated: Bool, original: String) throws -> AttributeExpression {
        let body = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !body.isEmpty else { throw FilterParseError.invalidAttributeFilter(original) }

        var required: FileAttributes = []
        var forbidden: FileAttributes = []
        var currentSign: Character = "+"
        var buffer = ""

        func flush() throws {
            let item = buffer.trimmingCharacters(in: .whitespaces)
            buffer = ""
            guard !item.isEmpty else { return }
            guard let attr = parseSingleAttribute(item) else {
                throw FilterParseError.invalidAttributeFilter(original)
            }
            if currentSign == "-" {
                forbidden.insert(attr)
            } else {
                required.insert(attr)
            }
        }

        for ch in body {
            if ch == "+" || ch == "," {
                try flush()
                currentSign = "+"
            } else if ch == "-" {
                try flush()
                currentSign = "-"
            } else {
                buffer.append(ch)
            }
        }
        try flush()

        return AttributeExpression(required: required, forbidden: forbidden, isNegated: isNegated)
    }

    private static func parseSingleAttribute(_ s: String) -> FileAttributes? {
        switch s {
        case "h", "hid", "hidn", "hidden": return .hidden
        case "r", "ro", "rdo", "ronly", "rdonly", "readonly": return .readonly
        case "l", "lock", "locked": return .locked
        case "c", "cpr", "compr", "comprsd", "compressed": return .compressed
        case "sp", "sparse": return .sparse
        case "sym", "link", "symlink": return .symlink
        case "o", "ol", "off", "offline", "cloud", "icloud", "dataless": return .offline
        case "alt", "altern", "alternate", "alternatedatastream", "ads", "xattr", "rsrc": return .hasXattr
        case "a", "ar", "arc", "arch", "archi", "archive": return .archive
        case "s", "sys", "system": return .system
        case "t", "tmp", "temp", "temporary": return .temporary
        case "e", "enc", "encptd", "encrptd", "encrypted", "crypt", "crypted", "cptd": return .encrypted
        case "ni", "nidx", "noidx", "notidx", "notindx", "notindexed": return .notIndexed
        default: return nil
        }
    }
}
