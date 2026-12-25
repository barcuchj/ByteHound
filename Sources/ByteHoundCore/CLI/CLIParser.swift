import Foundation

public struct CLIExportJob: Equatable, Sendable {
    public let profileName: String
    public let outputPath: String
}

public struct CLIViewJob: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case scan(path: String)
        case loadSnapshot(path: String)
    }

    public let source: Source
    public var filter: String?
    public var saveSnapshotPaths: [String]
    public var exports: [CLIExportJob]

    public init(
        source: Source,
        filter: String? = nil,
        saveSnapshotPaths: [String] = [],
        exports: [CLIExportJob] = []
    ) {
        self.source = source
        self.filter = filter
        self.saveSnapshotPaths = saveSnapshotPaths
        self.exports = exports
    }
}

public struct CLICommandPlan: Equatable, Sendable {
    public var showHelp: Bool = false
    public var jobs: [CLIViewJob] = []
    public var autoClose: Bool = false
}

/// Parses SpaceSniffer-compatible CLI arguments:
/// `ByteHound scan "/path1;/path2" filter "*.mp4;>100mb" export "CSV" "/tmp/out.csv" save "/tmp/s.bhs" autoclose`
public enum CLIParser {
    public static func parse(arguments: [String]) -> CLICommandPlan {
        var plan = CLICommandPlan()
        // Drop executable name (index 0) and filter out macOS Finder launch flags like `-psn_...`
        let args = arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
        let list = Array(args)

        var i = 0
        var lastJobRange: Range<Int>? = nil

        while i < list.count {
            let token = list[i]
            let lower = token.lowercased()

            if lower == "help" || lower == "--help" || lower == "-h" {
                plan.showHelp = true
                i += 1
                continue
            }

            if lower == "autoclose" || lower == "--autoclose" {
                plan.autoClose = true
                i += 1
                continue
            }

            if lower == "scan" || lower == "--scan" {
                guard i + 1 < list.count else { break }
                let rawPaths = list[i + 1]
                let paths = rawPaths.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let startIdx = plan.jobs.count
                for p in paths {
                    plan.jobs.append(CLIViewJob(source: .scan(path: p)))
                }
                lastJobRange = startIdx..<plan.jobs.count
                i += 2
                continue
            }

            if lower == "load" || lower == "--load" {
                guard i + 1 < list.count else { break }
                let rawPaths = list[i + 1]
                let paths = rawPaths.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let startIdx = plan.jobs.count
                for p in paths {
                    plan.jobs.append(CLIViewJob(source: .loadSnapshot(path: p)))
                }
                lastJobRange = startIdx..<plan.jobs.count
                i += 2
                continue
            }

            if lower == "filter" || lower == "--filter" {
                guard i + 1 < list.count else { break }
                let expr = list[i + 1]
                if let range = lastJobRange {
                    for idx in range {
                        plan.jobs[idx].filter = expr
                    }
                }
                i += 2
                continue
            }

            if lower == "save" || lower == "--save" {
                guard i + 1 < list.count else { break }
                let outPath = list[i + 1]
                if let range = lastJobRange {
                    for idx in range {
                        plan.jobs[idx].saveSnapshotPaths.append(outPath)
                    }
                }
                i += 2
                continue
            }

            if lower == "export" || lower == "--export" {
                guard i + 2 < list.count else { break }
                let profile = list[i + 1]
                let outPath = list[i + 2]
                if let range = lastJobRange {
                    for idx in range {
                        plan.jobs[idx].exports.append(CLIExportJob(profileName: profile, outputPath: outPath))
                    }
                }
                i += 3
                continue
            }

            // Direct path argument (e.g. from Finder "Open With" or dragging onto binary)
            if FileManager.default.fileExists(atPath: token) {
                let startIdx = plan.jobs.count
                if token.lowercased().hasSuffix(".\(SnapshotCodec.fileExtension)") {
                    plan.jobs.append(CLIViewJob(source: .loadSnapshot(path: token)))
                } else {
                    plan.jobs.append(CLIViewJob(source: .scan(path: token)))
                }
                lastJobRange = startIdx..<plan.jobs.count
            }

            i += 1
        }

        return plan
    }
}
