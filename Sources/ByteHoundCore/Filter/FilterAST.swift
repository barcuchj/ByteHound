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

    @inline(__always)
    public func matches(record: NodeRecord) -> Bool {
        let val = dimension == .diskSize ? record.diskSize : record.logicalSize
        let result = op.evaluate(Double(val), Double(bytes))
        return isNegated ? !result : result
    }
}

public struct AgeCondition: Equatable, Sendable {
    public let dimension: DateDimension
    public let op: ComparisonOp
    public let seconds: TimeInterval
    public let isNegated: Bool

    @inline(__always)
    public func matches(record: NodeRecord, now: TimeInterval) -> Bool {
        let rawTs: UInt32
        switch dimension {
        case .created: rawTs = record.createdAt
        case .modified: rawTs = record.modifiedAt
        case .accessed: rawTs = record.accessedAt
        }
        guard rawTs > 0 else { return isNegated }
        let age = max(0, now - TimeInterval(rawTs))
        let result = op.evaluate(age, seconds)
        return isNegated ? !result : result
    }
}

public struct WildcardMask: Equatable, Sendable {
    public let pattern: String // lowercase
    public let patternUTF8: [UInt8]
    public let isNegated: Bool

    public init(pattern: String, isNegated: Bool) {
        let lower = pattern.lowercased()
        self.pattern = lower
        self.patternUTF8 = Array(lower.utf8)
        self.isNegated = isNegated
    }

    /// Fast zero-regex glob matcher supporting `*` and `?` on already-lowercased strings.
    public func matchesLowercase(_ text: String) -> Bool {
        text.utf8.withContiguousStorageIfAvailable { buf in
            Self.globMatchBytes(pattern: patternUTF8, text: buf, asciiLowercase: false)
        } ?? Self.globMatch(pattern: pattern, text: text)
    }

    /// Zero-allocation case-insensitive glob match directly over UTF-8 bytes in `DiskTree.namePool`.
    /// Uses fast ASCII lowercasing in-place and falls back to Unicode `lowercased()` only when
    /// a non-ASCII byte (`>= 0x80`) is present.
    @inline(__always)
    public func matchesUTF8CaseInsensitive(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        // Fast check for non-ASCII
        var hasNonASCII = false
        for i in 0..<bytes.count {
            if bytes[i] >= 0x80 {
                hasNonASCII = true
                break
            }
        }
        if !hasNonASCII {
            return Self.globMatchBytes(pattern: patternUTF8, text: bytes, asciiLowercase: true)
        }
        let lower = String(decoding: bytes, as: UTF8.self).lowercased()
        return matchesLowercase(lower)
    }

    public static func globMatch(pattern: String, text: String) -> Bool {
        let p = Array(pattern.utf8)
        let t = Array(text.utf8)
        return t.withUnsafeBufferPointer { buf in
            globMatchBytes(pattern: p, text: buf, asciiLowercase: false)
        }
    }

    @inline(__always)
    private static func globMatchBytes(
        pattern p: [UInt8],
        text t: UnsafeBufferPointer<UInt8>,
        asciiLowercase: Bool
    ) -> Bool {
        let pCount = p.count
        let tCount = t.count
        var pi = 0
        var ti = 0
        var starIdx = -1
        var matchIdx = 0

        while ti < tCount {
            var ch = t[ti]
            if asciiLowercase && ch >= 65 && ch <= 90 {
                ch &+= 32
            }
            if pi < pCount && (p[pi] == 63 /* '?' */ || p[pi] == ch) {
                pi += 1
                ti += 1
            } else if pi < pCount && p[pi] == 42 /* '*' */ {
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
        while pi < pCount && p[pi] == 42 /* '*' */ {
            pi += 1
        }
        return pi == pCount
    }
}

public struct FileClassCondition: Equatable, Sendable {
    public let className: String
    public let extensions: Set<String>
    public let isNegated: Bool

    public func matches(lowercaseExtension ext: String) -> Bool {
        let hasExt = !ext.isEmpty && extensions.contains(ext)
        return isNegated ? !hasExt : hasExt
    }
}

public enum DuplicateFilterMode: Equatable, Sendable {
    case none
    case includeOnly
    case exclude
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
    public let duplicateMode: DuplicateFilterMode

    public init(
        rawQuery: String,
        positiveFileMasks: [WildcardMask],
        negativeFileMasks: [WildcardMask],
        positiveFolderMasks: [WildcardMask],
        negativeFolderMasks: [WildcardMask],
        positiveTags: [TagExpression],
        negativeTags: [TagExpression],
        positiveClasses: [FileClassCondition],
        negativeClasses: [FileClassCondition],
        sizeConditions: [SizeCondition],
        ageConditions: [AgeCondition],
        attributeConditions: [AttributeExpression],
        duplicateMode: DuplicateFilterMode = .none
    ) {
        self.rawQuery = rawQuery
        self.positiveFileMasks = positiveFileMasks
        self.negativeFileMasks = negativeFileMasks
        self.positiveFolderMasks = positiveFolderMasks
        self.negativeFolderMasks = negativeFolderMasks
        self.positiveTags = positiveTags
        self.negativeTags = negativeTags
        self.positiveClasses = positiveClasses
        self.negativeClasses = negativeClasses
        self.sizeConditions = sizeConditions
        self.ageConditions = ageConditions
        self.attributeConditions = attributeConditions
        self.duplicateMode = duplicateMode
    }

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
            && duplicateMode == .none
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
        attributeConditions: [],
        duplicateMode: .none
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
