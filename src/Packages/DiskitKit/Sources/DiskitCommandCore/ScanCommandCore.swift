import DiskitScanner

public struct ScanCommandOptions: Equatable, Sendable {
    public let path: String
    public let linkPolicy: LinkPolicy
    public let mountPolicy: MountPolicy

    public init(path: String, linkPolicy: LinkPolicy, mountPolicy: MountPolicy) {
        self.path = path
        self.linkPolicy = linkPolicy
        self.mountPolicy = mountPolicy
    }
}

public enum ScanCommandArgumentParseResult: Equatable, Sendable {
    case options(ScanCommandOptions)
    case help
    case error(String)
}

public struct ScanCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let standardOutput: String
    public let standardError: String

    public init(exitCode: Int32, standardOutput: String = "", standardError: String = "") {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

public struct ScanCommandIssueReport: Equatable, Sendable {
    public let category: ScanIssueCategory
    public let count: UInt64

    public init(category: ScanIssueCategory, count: UInt64) {
        self.category = category
        self.count = count
    }
}

public struct ScanCommandReport: Equatable, Sendable {
    public let path: String
    public let status: String
    public let metric: String
    public let nodeCount: Int
    public let knownBytes: UInt64
    public let complete: Bool
    public let issueCount: UInt64
    public let issues: [ScanCommandIssueReport]
    public let failure: String?
    public let cancellationReason: String?

    public init(
        path: String,
        status: String,
        metric: String,
        nodeCount: Int,
        knownBytes: UInt64,
        complete: Bool,
        issueCount: UInt64,
        issues: [ScanCommandIssueReport],
        failure: String? = nil,
        cancellationReason: String? = nil
    ) {
        self.path = path
        self.status = status
        self.metric = metric
        self.nodeCount = nodeCount
        self.knownBytes = knownBytes
        self.complete = complete
        self.issueCount = issueCount
        self.issues = issues
        self.failure = failure
        self.cancellationReason = cancellationReason
    }

    public var json: String {
        let sortedIssues = issues.sorted { $0.category.rawValue < $1.category.rawValue }
        let issueJSON = sortedIssues.map {
            "{\"category\":\(jsonString(categoryName($0.category))),\"count\":\($0.count)}"
        }.joined(separator: ",")
        var fields = [
            "\"schemaVersion\":1",
            "\"path\":\(jsonString(path))",
            "\"status\":\(jsonString(status))",
            "\"metric\":\(jsonString(metric))",
            "\"nodeCount\":\(nodeCount)",
            "\"knownBytes\":\(knownBytes)",
            "\"complete\":\(complete ? "true" : "false")",
            "\"issueCount\":\(issueCount)",
            "\"issues\":[\(issueJSON)]",
        ]
        if let failure { fields.append("\"failure\":\(jsonString(failure))") }
        if let cancellationReason {
            fields.append("\"cancellationReason\":\(jsonString(cancellationReason))")
        }
        return "{\(fields.joined(separator: ","))}"
    }

    private func categoryName(_ category: ScanIssueCategory) -> String {
        switch category {
        case .permissionDenied: "permissionDenied"
        case .vanishedOrReplaced: "vanishedOrReplaced"
        case .unsupportedMetadata: "unsupportedMetadata"
        case .mountBoundary: "mountBoundary"
        case .externalSymbolicLink: "externalSymbolicLink"
        case .cycleOrReference: "cycleOrReference"
        case .providerSizeOmitted: "providerSizeOmitted"
        case .materializationRequired: "materializationRequired"
        case .arithmeticOverflow: "arithmeticOverflow"
        case .unexpectedTraversalFailure: "unexpectedTraversalFailure"
        case .recoverableIO: "recoverableIO"
        case .connectionLost: "connectionLost"
        }
    }

    private func jsonString(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x08: result += "\\b"
            case 0x09: result += "\\t"
            case 0x0a: result += "\\n"
            case 0x0c: result += "\\f"
            case 0x0d: result += "\\r"
            case 0x22: result += "\\\""
            case 0x5c: result += "\\\\"
            case 0..<0x20:
                let hex = String(scalar.value, radix: 16, uppercase: false)
                result += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: result.unicodeScalars.append(scalar)
            }
        }
        result += "\""
        return result
    }
}

public struct ScanCommandCancellationRegistration: Sendable {
    private let uninstallValue: @Sendable () -> Void

    public init(uninstall: @escaping @Sendable () -> Void) {
        uninstallValue = uninstall
    }

    public func uninstall() { uninstallValue() }
}

public enum ScanCommandCore {
    public static func usage(executableName: String) -> String {
        "Usage: \(executableName) [--follow-links] [--cross-mounts] [--] PATH"
    }

    public static func parse(arguments: [String]) -> ScanCommandArgumentParseResult {
        var followsLinks = false
        var crossesMounts = false
        var parsesOptions = true
        var paths: [String] = []

        for argument in arguments.dropFirst() {
            if parsesOptions, argument == "--help" { return .help }
            if parsesOptions, argument == "--" {
                parsesOptions = false
            } else if parsesOptions, argument == "--follow-links" {
                followsLinks = true
            } else if parsesOptions, argument == "--cross-mounts" {
                crossesMounts = true
            } else if parsesOptions, argument.hasPrefix("-") {
                return .error("unknown option: \(argument)")
            } else {
                paths.append(argument)
            }
        }
        guard paths.count == 1 else {
            return .error(paths.isEmpty ? "missing PATH" : "expected exactly one PATH")
        }
        return .options(ScanCommandOptions(
            path: paths[0],
            linkPolicy: followsLinks ? .followWithinRoot : .doNotFollow,
            mountPolicy: crossesMounts ? .crossMountedVolumes : .stayInRootScope
        ))
    }

    public static func execute(
        arguments: [String],
        executableName: String,
        rootToken: @escaping @Sendable (String) -> ScanRootToken,
        installCancellation: (@Sendable (
            ScanService, ScanID
        ) -> ScanCommandCancellationRegistration?)? = nil
    ) async -> ScanCommandResult {
        let usage = usage(executableName: executableName)
        switch parse(arguments: arguments) {
        case .help:
            return ScanCommandResult(exitCode: 0, standardOutput: usage + "\n")
        case let .error(message):
            return ScanCommandResult(
                exitCode: 2,
                standardError: "\(executableName): \(message)\n\(usage)\n"
            )
        case let .options(options):
            return await scan(
                options,
                executableName: executableName,
                rootToken: rootToken,
                installCancellation: installCancellation
            )
        }
    }

    private static func scan(
        _ options: ScanCommandOptions,
        executableName: String,
        rootToken: @escaping @Sendable (String) -> ScanRootToken,
        installCancellation: (@Sendable (
            ScanService, ScanID
        ) -> ScanCommandCancellationRegistration?)?
    ) async -> ScanCommandResult {
        let service = ScanService()
        let handle: ScanHandle
        do {
            handle = try await service.startScan(ScanRequest(
                root: rootToken(options.path),
                linkPolicy: options.linkPolicy,
                mountPolicy: options.mountPolicy,
                progress: ProgressPolicy(emitsChangeNotices: false),
                // The command reports no stages.
                measuresStageTimings: false
            ))
        } catch let error as ScanStartError {
            return ScanCommandResult(
                exitCode: 2,
                standardError: "\(executableName): \(startErrorName(error))\n"
            )
        } catch {
            return ScanCommandResult(
                exitCode: 2,
                standardError: "\(executableName): unavailableRoot\n"
            )
        }

        let cancellation = installCancellation?(service, handle.id)
        defer { cancellation?.uninstall() }

        var metric = ScanMetric.allocatedBytes
        for await event in handle.events {
            switch event {
            case let .started(started):
                metric = started.metric
            case let .finished(finished):
                return await result(
                    path: options.path,
                    status: "finished",
                    metric: metric,
                    scan: handle.id,
                    progress: finished.progress,
                    completeness: finished.completeness,
                    service: service,
                    exitCode: 0
                )
            case let .cancelled(cancelled):
                return await result(
                    path: options.path,
                    status: "cancelled",
                    metric: metric,
                    scan: handle.id,
                    progress: cancelled.progress,
                    completeness: cancelled.completeness,
                    service: service,
                    exitCode: 130,
                    cancellationReason: cancellationName(cancelled.reason)
                )
            case let .failed(failed):
                return await result(
                    path: options.path,
                    status: "failed",
                    metric: metric,
                    scan: handle.id,
                    progress: failed.progress,
                    completeness: failed.completeness,
                    service: service,
                    exitCode: 3,
                    failure: fatalErrorName(failed.error)
                )
            case .changed, .snapshotInvalidated:
                continue
            }
        }
        return ScanCommandResult(
            exitCode: 3,
            standardError: "\(executableName): eventStreamEndedWithoutTerminal\n"
        )
    }

    private static func result(
        path: String,
        status: String,
        metric: ScanMetric,
        scan: ScanID,
        progress: ScanProgress,
        completeness: AggregateCompleteness,
        service: ScanService,
        exitCode: Int32,
        failure: String? = nil,
        cancellationReason: String? = nil
    ) async -> ScanCommandResult {
        let summary = try? await service.summary(scan)
        let report = ScanCommandReport(
            path: path,
            status: status,
            metric: metricName(metric),
            nodeCount: summary?.nodeCount ?? Int(progress.discoveredNodes),
            knownBytes: summary?.root.aggregateBytes ?? progress.knownBytes,
            complete: isComplete(completeness),
            issueCount: progress.issueCount,
            issues: progress.issueCounts.map {
                ScanCommandIssueReport(category: $0.category, count: $0.count)
            },
            failure: failure,
            cancellationReason: cancellationReason
        )
        return ScanCommandResult(exitCode: exitCode, standardOutput: report.json + "\n")
    }

    private static func metricName(_ metric: ScanMetric) -> String {
        switch metric {
        case .allocatedBytes: "allocatedBytes"
        case .providerReportedBytes: "providerReportedBytes"
        }
    }

    private static func isComplete(_ completeness: AggregateCompleteness) -> Bool {
        if case .complete = completeness { return true }
        return false
    }

    private static func startErrorName(_ error: ScanStartError) -> String {
        switch error {
        case .invalidOrExpiredRootToken: "invalidOrExpiredRootToken"
        case .unsupportedRootKind: "unsupportedRootKind"
        case .authorizationFailure: "authorizationFailure"
        case .unavailableRoot, .unavailableRootDetail: "unavailableRoot"
        case .unsupportedMetricSource: "unsupportedMetricSource"
        case .scanAlreadyActive: "scanAlreadyActive"
        case .replacementRequired: "replacementRequired"
        case .replacementMismatch: "replacementMismatch"
        }
    }

    private static func fatalErrorName(_ error: ScanFatalError) -> String {
        switch error {
        case .rootLost: "rootLost"
        case .adapterInvariant: "adapterInvariant"
        case .corruptInternalState: "corruptInternalState"
        case .unrecoverableRootIO: "unrecoverableRootIO"
        }
    }

    private static func cancellationName(_ reason: CancellationReason) -> String {
        switch reason {
        case .requested: "requested"
        case .insufficientMemory: "insufficientMemory"
        }
    }
}
