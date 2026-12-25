import Foundation

public enum ComparisonOp: Equatable, Sendable {
    case greaterThan
    case greaterThanOrEqual
    case lessThan
    case lessThanOrEqual

    public func evaluate(_ lhs: Double, _ rhs: Double) -> Bool {
        switch self {
        case .greaterThan: return lhs > rhs
        case .greaterThanOrEqual: return lhs >= rhs
        case .lessThan: return lhs < rhs
        case .lessThanOrEqual: return lhs <= rhs
        }
    }
}

public enum SizeDimension: Equatable, Sendable {
    case diskSize
    case logicalSize
}

public enum DateDimension: Equatable, Sendable {
    case created
    case modified
    case accessed
}

public struct TagExpression: Equatable, Sendable {
    public let includeAll: Bool
    public let included: Set<TagColor>
    public let excluded: Set<TagColor>
    public let isNegated: Bool

    public func matches(_ tag: TagColor) -> Bool {
        var matched: Bool
        if includeAll {
            matched = (tag != .none)
        } else if !included.isEmpty {
            matched = included.contains(tag)
        } else {
            // Only exclusions inside :tag:-red
            matched = true
        }
        if matched && !excluded.isEmpty && excluded.contains(tag) {
            matched = false
        }
        return isNegated ? !matched : matched
    }
}

public struct AttributeExpression: Equatable, Sendable {
    public let required: FileAttributes
    public let forbidden: FileAttributes
    public let isNegated: Bool

    public func matches(_ attrs: FileAttributes) -> Bool {
        var matched = attrs.contains(required)
        if matched && !forbidden.isEmpty {
            matched = attrs.intersection(forbidden).isEmpty
        }
        return isNegated ? !matched : matched
    }
}

public struct SizeCondition: Equatable, Sendable {
    public let dimension: SizeDimension
    public let op: ComparisonOp
    public let bytes: UInt64
    public let isNegated: Bool

    public func matches(node: FileNode) -> Bool {
        let val = dimension == .diskSize ? node.diskSize : node.logicalSize
        let result = op.evaluate(Double(val), Double(bytes))
        return isNegated ? !result : result
    }
}

public struct AgeCondition: Equatable, Sendable {
    public let dimension: DateDimension
    public let op: ComparisonOp
    public let seconds: TimeInterval
    public let isNegated: Bool

    public func matches(node: FileNode, now: TimeInterval) -> Bool {
        let ts: TimeInterval
        switch dimension {
        case .created: ts = node.createdAt
        case .modified: ts = node.modifiedAt
        case .accessed: ts = node.accessedAt
        }
        guard ts > 0 else { return isNegated }
        let age = max(0, now - ts)
        let result = op.evaluate(age, seconds)
        return isNegated ? !result : result
    }
}

public struct WildcardMask: Equatable, Sendable {
    public let pattern: String // lowercase
    public let isNegated: Bool

    public init(pattern: String, isNegated: Bool) {
        self.pattern = pattern.lowercased()
        self.isNegated = isNegated
    }

    /// Fast zero-regex glob matcher supporting `*` and `?` on already-lowercased strings.
    public func matchesLowercase(_ text: String) -> Bool {
        Self.globMatch(pattern: pattern, text: text)
    }

    public static func globMatch(pattern: String, text: String) -> Bool {
        let p = Array(pattern.utf8)
        let t = Array(text.utf8)
        var pi = 0
        var ti = 0
        var starIdx = -1
        var matchIdx = 0

        while ti < t.count {
            if pi < p.count && (p[pi] == 63 /* '?' */ || p[pi] == t[ti]) {
                pi += 1
                ti += 1
            } else if pi < p.count && p[pi] == 42 /* '*' */ {
                starIdx = pi
                matchIdx = ti
                pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1
                matchIdx += 1
                ti = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == 42 /* '*' */ {
            pi += 1
        }
        return pi == p.count
    }
}

public struct FileClassCondition: Equatable, Sendable {
    public let className: String
    public let extensions: Set<String>
    public let isNegated: Bool

    public func matches(node: FileNode) -> Bool {
        let hasExt = !node.lowercaseExtension.isEmpty && extensions.contains(node.lowercaseExtension)
        return isNegated ? !hasExt : hasExt
    }
}

public struct CompiledFilter: Equatable, Sendable {
    public let rawQuery: String
    public let positiveFileMasks: [WildcardMask]
    public let negativeFileMasks: [WildcardMask]
    public let positiveFolderMasks: [WildcardMask]
    public let negativeFolderMasks: [WildcardMask]
    public let positiveTags: [TagExpression]
    public let negativeTags: [TagExpression]
    public let positiveClasses: [FileClassCondition]
    public let negativeClasses: [FileClassCondition]
    public let sizeConditions: [SizeCondition]
    public let ageConditions: [AgeCondition]
    public let attributeConditions: [AttributeExpression]

    public var isEmpty: Bool {
        positiveFileMasks.isEmpty
            && negativeFileMasks.isEmpty
            && positiveFolderMasks.isEmpty
            && negativeFolderMasks.isEmpty
            && positiveTags.isEmpty
            && negativeTags.isEmpty
            && positiveClasses.isEmpty
            && negativeClasses.isEmpty
            && sizeConditions.isEmpty
            && ageConditions.isEmpty
            && attributeConditions.isEmpty
    }

    public static let empty = CompiledFilter(
        rawQuery: "",
        positiveFileMasks: [],
        negativeFileMasks: [],
        positiveFolderMasks: [],
        negativeFolderMasks: [],
        positiveTags: [],
        negativeTags: [],
        positiveClasses: [],
        negativeClasses: [],
        sizeConditions: [],
        ageConditions: [],
        attributeConditions: []
    )
}

public enum FilterParseError: Error, LocalizedError, Equatable, Sendable {
    case unknownFileClass(String)
    case invalidSizeFilter(String)
    case invalidAgeFilter(String)
    case invalidTagFilter(String)
    case invalidAttributeFilter(String)

    public var errorDescription: String? {
        switch self {
        case .unknownFileClass(let name): return "Unknown file class: '\(name)'"
        case .invalidSizeFilter(let raw): return "Invalid size condition: '\(raw)'"
        case .invalidAgeFilter(let raw): return "Invalid age condition: '\(raw)'"
        case .invalidTagFilter(let raw): return "Invalid tag condition: '\(raw)'"
        case .invalidAttributeFilter(let raw): return "Invalid attribute condition: '\(raw)'"
        }
    }
}
