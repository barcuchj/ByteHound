import Foundation

/// SpaceSniffer-compatible text export templating engine supporting `<%tag%>` tags
/// and nested `{command}` directives (`{script}`, `{&br}`, `{&tab}`, `{nest{...}}`,
/// `{leftpad{}{}{}}`, `{rightpad{}{}{}}`, `{if{a}op{b}?{then}[:{else}]}`).
public enum ExportEngine {
    public struct Counters {
        public var count: Int = 0
        public var localCount: Int = 0
        public var fileCount: Int = 0
        public var localFileCount: Int = 0
        public var folderCount: Int = 0
        public var localFolderCount: Int = 0
        public var containerCount: Int = 0
        public var localContainerCount: Int = 0
    }

    public static func render(
        profile: ExportProfile,
        tree: DiskTree,
        focusNode: FileNode,
        evaluation: FilterEvaluation,
        maxItems: Int? = nil
    ) -> String {
        var output = ""
        let now = Date().timeIntervalSince1970

        tree.withReadLock {
            var counters = Counters()
            let rootCtx = makeContext(node: focusNode, nestingLevel: 0, counters: counters, now: now, evaluation: evaluation)
            if !profile.headerTemplate.isEmpty {
                output.append(evaluateTemplate(profile.headerTemplate, context: rootCtx))
            }

            var emitted = 0
            func visitChildren(of container: FileNode, level: Int) {
                var kids = container.children.filter { child in
                    if evaluation.filter.isEmpty { return true }
                    return evaluation.effectiveSize(for: child) > 0
                }
                sortNodes(&kids, profile: profile, evaluation: evaluation)

                var localIdx = 0
                var localFileIdx = 0
                var localFolderIdx = 0

                for child in kids {
                    if let limit = maxItems, emitted >= limit { return }

                    var nodeCounters = counters
                    nodeCounters.localCount = localIdx
                    nodeCounters.localFileCount = localFileIdx
                    nodeCounters.localFolderCount = localFolderIdx
                    nodeCounters.localContainerCount = localFolderIdx

                    let ctx = makeContext(node: child, nestingLevel: level, counters: nodeCounters, now: now, evaluation: evaluation)
                    let rendered = evaluateTemplate(profile.detailTemplate, context: ctx)
                    output.append(rendered)

                    emitted += 1
                    counters.count += 1
                    localIdx += 1
                    if child.isDirectory {
                        counters.folderCount += 1
                        counters.containerCount += 1
                        localFolderIdx += 1
                    } else {
                        counters.fileCount += 1
                        localFileIdx += 1
                    }

                    if child.isDirectory {
                        visitChildren(of: child, level: level + 1)
                    }
                }
            }

            visitChildren(of: focusNode, level: 0)

            let footerCtx = makeContext(node: focusNode, nestingLevel: 0, counters: counters, now: now, evaluation: evaluation)
            if !profile.footerTemplate.isEmpty {
                output.append(evaluateTemplate(profile.footerTemplate, context: footerCtx))
            }
        }

        return output
    }

    private static func sortNodes(_ nodes: inout [FileNode], profile: ExportProfile, evaluation: FilterEvaluation) {
        nodes.sort { lhs, rhs in
            // Block sort
            switch profile.blockSort {
            case .foldersFirst:
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            case .filesFirst:
                if lhs.isDirectory != rhs.isDirectory { return !lhs.isDirectory }
            case .none:
                break
            }

            // Fine sort
            let asc: Bool
            switch profile.fineSort {
            case .none:
                return false
            case .name:
                asc = lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .size:
                let ls = evaluation.filter.isEmpty ? lhs.logicalSize : evaluation.effectiveSize(for: lhs)
                let rs = evaluation.filter.isEmpty ? rhs.logicalSize : evaluation.effectiveSize(for: rhs)
                if ls == rs { return lhs.name < rhs.name }
                asc = ls < rs
            case .diskSize:
                let ls = evaluation.filter.isEmpty ? lhs.diskSize : evaluation.effectiveSize(for: lhs)
                let rs = evaluation.filter.isEmpty ? rhs.diskSize : evaluation.effectiveSize(for: rhs)
                if ls == rs { return lhs.name < rhs.name }
                asc = ls < rs
            case .modifiedDate:
                if lhs.modifiedAt == rhs.modifiedAt { return lhs.name < rhs.name }
                asc = lhs.modifiedAt < rhs.modifiedAt
            }
            return profile.descending ? !asc : asc
        }
    }

    // MARK: - Tag Context

    private struct TemplateContext {
        let tags: [String: String]
        let nestingLevel: Int
    }

    private static func makeContext(
        node: FileNode,
        nestingLevel: Int,
        counters: Counters,
        now: TimeInterval,
        evaluation: FilterEvaluation
    ) -> TemplateContext {
        let fullPath = node.fullPath
        let url = URL(fileURLWithPath: fullPath)
        let parentPath = url.deletingLastPathComponent().path
        let filename = node.name
        let ext = node.isDirectory ? "" : url.pathExtension
        let fileStem = node.isDirectory ? filename : url.deletingPathExtension().lastPathComponent

        let diskBytes = evaluation.filter.isEmpty ? node.diskSize : evaluation.effectiveSize(for: node)
        let logicalBytes = node.logicalSize

        let containsFiles = node.directFileCount > 0
        let containsFolders = node.directFolderCount > 0

        let dict: [String: String] = [
            "pathfile": fullPath,
            "path": parentPath,
            "file": fileStem,
            "filename": filename,
            "fileext": ext,
            "size": L10n.formatBytes(logicalBytes),
            "sizebytes": String(logicalBytes),
            "disksize": L10n.formatBytes(diskBytes),
            "disksizebytes": String(diskBytes),
            "filecreatedate": L10n.formatDateOnly(node.createdAt),
            "filecreatetime": L10n.formatTimeOnly(node.createdAt),
            "filecreateage": L10n.formatAge(from: node.createdAt, now: now),
            "filemodifydate": L10n.formatDateOnly(node.modifiedAt),
            "filemodifytime": L10n.formatTimeOnly(node.modifiedAt),
            "filemodifyage": L10n.formatAge(from: node.modifiedAt, now: now),
            "fileaccessdate": L10n.formatDateOnly(node.accessedAt),
            "fileaccesstime": L10n.formatTimeOnly(node.accessedAt),
            "fileaccessage": L10n.formatAge(from: node.accessedAt, now: now),
            "isfile": node.isDirectory ? "false" : "true",
            "isfolder": node.isDirectory ? "true" : "false",
            "iscontainer": node.isDirectory ? "true" : "false",
            "containsfiles": containsFiles ? "true" : "false",
            "containsfolders": containsFolders ? "true" : "false",
            "containscontainers": containsFolders ? "true" : "false",
            "nestinglevel": String(nestingLevel),
            "count": String(counters.count),
            "localcount": String(counters.localCount),
            "filecount": String(counters.fileCount),
            "localfilecount": String(counters.localFileCount),
            "foldercount": String(counters.folderCount),
            "localfoldercount": String(counters.localFolderCount),
            "containercount": String(counters.containerCount),
            "localcontainercount": String(counters.localContainerCount),
            "tag": node.effectiveTag.localizedName
        ]
        return TemplateContext(tags: dict, nestingLevel: nestingLevel)
    }

    // MARK: - Recursive Template Evaluator

    private static func evaluateTemplate(_ template: String, context: TemplateContext) -> String {
        var source = template
        var scriptMode = false
        if source.contains("{script}") {
            scriptMode = true
            source = source.replacingOccurrences(of: "{script}", with: "")
            source = source.replacingOccurrences(of: "\r\n", with: "")
            source = source.replacingOccurrences(of: "\n", with: "")
            source = source.replacingOccurrences(of: "\t", with: "")
        }
        _ = scriptMode
        return evalSegment(source, context: context)
    }

    private static func evalSegment(_ input: String, context: TemplateContext) -> String {
        let chars = Array(input)
        var out = ""
        var i = 0

        while i < chars.count {
            // 1. Tag <%...%>
            if chars[i] == "<", i + 1 < chars.count, chars[i + 1] == "%" {
                if let closeIdx = findTagClose(chars, from: i + 2) {
                    let key = String(chars[(i + 2)..<closeIdx]).lowercased()
                    out.append(context.tags[key] ?? "")
                    i = closeIdx + 2
                    continue
                }
            }

            // 2. Command {...}
            if chars[i] == "{" {
                if let closeIdx = findMatchingBrace(chars, openIndex: i) {
                    let body = String(chars[(i + 1)..<closeIdx])
                    out.append(evalCommand(body, context: context))
                    i = closeIdx + 1
                    continue
                }
            }

            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func evalCommand(_ body: String, context: TemplateContext) -> String {
        switch body {
        case "&br": return "\n"
        case "&tab": return "\t"
        case "&curlyop": return "{"
        case "&curlycl": return "}"
        case "&angleop": return "<"
        case "&anglecl": return ">"
        case "script": return ""
        default: break
        }

        if body.hasPrefix("nest{") {
            let args = extractBraceArgs(from: String(body.dropFirst("nest".count)))
            if let text = args.first {
                let evalText = evalSegment(text, context: context)
                return String(repeating: evalText, count: max(0, context.nestingLevel))
            }
            return ""
        }

        if body.hasPrefix("leftpad{") {
            let args = extractBraceArgs(from: String(body.dropFirst("leftpad".count)))
            if args.count >= 3, let len = Int(evalSegment(args[2], context: context)) {
                let text = evalSegment(args[0], context: context)
                let pad = evalSegment(args[1], context: context)
                return padString(text, pad: pad.isEmpty ? " " : pad, length: len, left: true)
            }
            return ""
        }

        if body.hasPrefix("rightpad{") {
            let args = extractBraceArgs(from: String(body.dropFirst("rightpad".count)))
            if args.count >= 3, let len = Int(evalSegment(args[2], context: context)) {
                let text = evalSegment(args[0], context: context)
                let pad = evalSegment(args[1], context: context)
                return padString(text, pad: pad.isEmpty ? " " : pad, length: len, left: false)
            }
            return ""
        }

        if body.hasPrefix("if{") {
            return evalIfCommand(String(body.dropFirst("if".count)), context: context)
        }

        return "{\(body)}"
    }

    /// Evaluates `{v1}(==|!=|<=|>=|<|>){v2}?{then}[:{else}]`
    private static func evalIfCommand(_ expr: String, context: TemplateContext) -> String {
        let chars = Array(expr)
        guard !chars.isEmpty, chars[0] == "{",
              let end1 = findMatchingBrace(chars, openIndex: 0) else { return "" }
        let lhs = evalSegment(String(chars[1..<end1]), context: context)

        var idx = end1 + 1
        var op = ""
        while idx < chars.count && chars[idx] != "{" {
            op.append(chars[idx])
            idx += 1
        }
        op = op.trimmingCharacters(in: .whitespaces)
        guard idx < chars.count, chars[idx] == "{",
              let end2 = findMatchingBrace(chars, openIndex: idx) else { return "" }
        let rhs = evalSegment(String(chars[(idx + 1)..<end2]), context: context)

        idx = end2 + 1
        guard idx < chars.count, chars[idx] == "?" else { return "" }
        idx += 1
        guard idx < chars.count, chars[idx] == "{",
              let endThen = findMatchingBrace(chars, openIndex: idx) else { return "" }
        let thenBranch = String(chars[(idx + 1)..<endThen])

        var elseBranch = ""
        idx = endThen + 1
        if idx < chars.count, chars[idx] == ":" {
            idx += 1
            if idx < chars.count, chars[idx] == "{",
               let endElse = findMatchingBrace(chars, openIndex: idx) {
                elseBranch = String(chars[(idx + 1)..<endElse])
            }
        }

        let condition = compareValues(lhs, op: op, rhs)
        return evalSegment(condition ? thenBranch : elseBranch, context: context)
    }

    private static func compareValues(_ lhs: String, op: String, _ rhs: String) -> Bool {
        if let n1 = Double(lhs), let n2 = Double(rhs) {
            switch op {
            case "==": return n1 == n2
            case "!=": return n1 != n2
            case "<":  return n1 < n2
            case "<=": return n1 <= n2
            case ">":  return n1 > n2
            case ">=": return n1 >= n2
            default:   return false
            }
        }
        switch op {
        case "==": return lhs == rhs
        case "!=": return lhs != rhs
        case "<":  return lhs < rhs
        case "<=": return lhs <= rhs
        case ">":  return lhs > rhs
        case ">=": return lhs >= rhs
        default:   return false
        }
    }

    private static func padString(_ text: String, pad: String, length: Int, left: Bool) -> String {
        guard length > 0 else { return "" }
        if text.count >= length {
            if left {
                return String(text.suffix(length))
            } else {
                return String(text.prefix(length))
            }
        }
        let needed = length - text.count
        var filler = ""
        while filler.count < needed {
            filler.append(pad)
        }
        let exactFiller = String(filler.prefix(needed))
        return left ? (exactFiller + text) : (text + exactFiller)
    }

    private static func extractBraceArgs(from s: String) -> [String] {
        let chars = Array(s)
        var args: [String] = []
        var i = 0
        while i < chars.count {
            if chars[i] == "{", let close = findMatchingBrace(chars, openIndex: i) {
                args.append(String(chars[(i + 1)..<close]))
                i = close + 1
            } else {
                i += 1
            }
        }
        return args
    }

    private static func findTagClose(_ chars: [Character], from start: Int) -> Int? {
        var i = start
        while i + 1 < chars.count {
            if chars[i] == "%" && chars[i + 1] == ">" { return i }
            i += 1
        }
        return nil
    }

    private static func findMatchingBrace(_ chars: [Character], openIndex: Int) -> Int? {
        var depth = 0
        var i = openIndex
        while i < chars.count {
            if chars[i] == "{" {
                depth += 1
            } else if chars[i] == "}" {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }
}
