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
        focusNodeId: NodeID,
        evaluation: FilterEvaluation,
        maxItems: Int? = nil
    ) -> String {
        var output = ""
        let now = Date().timeIntervalSince1970

        tree.withReadLock {
            guard tree.isValidUnlocked(focusNodeId) else { return }
            var counters = Counters()
            let rootCtx = makeContext(nodeId: focusNodeId, tree: tree, nestingLevel: 0, counters: counters, now: now, evaluation: evaluation)
            if !profile.headerTemplate.isEmpty {
                output.append(evaluateTemplate(profile.headerTemplate, context: rootCtx))
            }

            var emitted = 0
            func visitChildren(of containerId: NodeID, level: Int) {
                var kids: [NodeID] = []
                tree.forEachChildUnlocked(of: containerId) { childId in
                    if evaluation.filter.isEmpty || evaluation.effectiveSize(for: childId, in: tree) > 0 {
                        kids.append(childId)
                    }
                }
                sortNodes(&kids, in: tree, profile: profile, evaluation: evaluation)

                var localIdx = 0
                var localFileIdx = 0
                var localFolderIdx = 0

                for childId in kids {
                    if let limit = maxItems, emitted >= limit { return }

                    var nodeCounters = counters
                    nodeCounters.localCount = localIdx
                    nodeCounters.localFileCount = localFileIdx
                    nodeCounters.localFolderCount = localFolderIdx
                    nodeCounters.localContainerCount = localFolderIdx

                    let ctx = makeContext(nodeId: childId, tree: tree, nestingLevel: level, counters: nodeCounters, now: now, evaluation: evaluation)
                    let rendered = evaluateTemplate(profile.detailTemplate, context: ctx)
                    output.append(rendered)

                    emitted += 1
                    counters.count += 1
                    localIdx += 1
                    let isDir = tree.isDirectoryUnlocked(childId)
                    if isDir {
                        counters.folderCount += 1
                        counters.containerCount += 1
                        localFolderIdx += 1
                    } else {
                        counters.fileCount += 1
                        localFileIdx += 1
                    }

                    if isDir {
                        visitChildren(of: childId, level: level + 1)
                    }
                }
            }

            visitChildren(of: focusNodeId, level: 0)

            let footerCtx = makeContext(nodeId: focusNodeId, tree: tree, nestingLevel: 0, counters: counters, now: now, evaluation: evaluation)
            if !profile.footerTemplate.isEmpty {
                output.append(evaluateTemplate(profile.footerTemplate, context: footerCtx))
            }
        }

        return output
    }

    private static func sortNodes(_ nodes: inout [NodeID], in tree: DiskTree, profile: ExportProfile, evaluation: FilterEvaluation) {
        nodes.sort { lhsId, rhsId in
            let lhs = tree.nodes[Int(lhsId)]
            let rhs = tree.nodes[Int(rhsId)]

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
                asc = tree.nameUnlocked(of: lhsId).localizedCaseInsensitiveCompare(tree.nameUnlocked(of: rhsId)) == .orderedAscending
            case .size:
                let ls = evaluation.filter.isEmpty ? lhs.logicalSize : evaluation.effectiveSize(for: lhsId, in: tree)
                let rs = evaluation.filter.isEmpty ? rhs.logicalSize : evaluation.effectiveSize(for: rhsId, in: tree)
                if ls == rs { return tree.nameUnlocked(of: lhsId) < tree.nameUnlocked(of: rhsId) }
                asc = ls < rs
            case .diskSize:
                let ls = evaluation.filter.isEmpty ? lhs.diskSize : evaluation.effectiveSize(for: lhsId, in: tree)
                let rs = evaluation.filter.isEmpty ? rhs.diskSize : evaluation.effectiveSize(for: rhsId, in: tree)
                if ls == rs { return tree.nameUnlocked(of: lhsId) < tree.nameUnlocked(of: rhsId) }
                asc = ls < rs
            case .modifiedDate:
                if lhs.modifiedAt == rhs.modifiedAt { return tree.nameUnlocked(of: lhsId) < tree.nameUnlocked(of: rhsId) }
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
        nodeId: NodeID,
        tree: DiskTree,
        nestingLevel: Int,
        counters: Counters,
        now: TimeInterval,
        evaluation: FilterEvaluation
    ) -> TemplateContext {
        let rec = tree.nodes[Int(nodeId)]
        let fullPath = tree.fullPathUnlocked(of: nodeId)
        let url = URL(fileURLWithPath: fullPath)
        let parentPath = url.deletingLastPathComponent().path
        let filename = tree.nameUnlocked(of: nodeId)
        let ext = rec.isDirectory ? "" : url.pathExtension
        let fileStem = rec.isDirectory ? filename : url.deletingPathExtension().lastPathComponent

        let diskBytes = evaluation.filter.isEmpty ? rec.diskSize : evaluation.effectiveSize(for: nodeId, in: tree)
        let logicalBytes = rec.logicalSize

        let containsFiles = tree.directFileCountUnlocked(of: nodeId) > 0
        let containsFolders = tree.directFolderCountUnlocked(of: nodeId) > 0

        let created = TimeInterval(rec.createdAt)
        let modified = TimeInterval(rec.modifiedAt)
        let accessed = TimeInterval(rec.accessedAt)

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
            "filecreatedate": L10n.formatDateOnly(created),
            "filecreatetime": L10n.formatTimeOnly(created),
            "filecreateage": L10n.formatAge(from: created, now: now),
            "filemodifydate": L10n.formatDateOnly(modified),
            "filemodifytime": L10n.formatTimeOnly(modified),
            "filemodifyage": L10n.formatAge(from: modified, now: now),
            "fileaccessdate": L10n.formatDateOnly(accessed),
            "fileaccesstime": L10n.formatTimeOnly(accessed),
            "fileaccessage": L10n.formatAge(from: accessed, now: now),
            "isfile": rec.isDirectory ? "false" : "true",
            "isfolder": rec.isDirectory ? "true" : "false",
            "iscontainer": rec.isDirectory ? "true" : "false",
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
            "tag": tree.effectiveTagUnlocked(of: nodeId).localizedName
        ]
        return TemplateContext(tags: dict, nestingLevel: nestingLevel)
    }

    // MARK: - Recursive Template Evaluator

    private static func evaluateTemplate(_ template: String, context: TemplateContext) -> String {
        var source = template
        if source.contains("{script}") {
            source = source.replacingOccurrences(of: "{script}", with: "")
            source = source.replacingOccurrences(of: "\r\n", with: "")
            source = source.replacingOccurrences(of: "\n", with: "")
            source = source.replacingOccurrences(of: "\t", with: "")
        }
        return evalSegment(source, context: context)
    }

    private static func evalSegment(_ input: String, context: TemplateContext) -> String {
        let chars = Array(input)
        var out = ""
        var i = 0

        while i < chars.count {
            if chars[i] == "<", i + 1 < chars.count, chars[i + 1] == "%" {
                if let closeIdx = findTagClose(chars, from: i + 2) {
                    let key = String(chars[(i + 2)..<closeIdx]).lowercased()
                    out.append(context.tags[key] ?? "")
                    i = closeIdx + 2
                    continue
                }
            }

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
