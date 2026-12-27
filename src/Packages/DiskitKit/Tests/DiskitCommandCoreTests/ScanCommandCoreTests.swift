import DiskitCommandCore
import DiskitScanner
import XCTest

final class ScanCommandCoreTests: XCTestCase {
    func testParserAcceptsPoliciesAndRejectsInvalidArguments() {
        XCTAssertEqual(
            ScanCommandCore.parse(arguments: [
                "tool", "--follow-links", "--cross-mounts", "C:\\scan root",
            ]),
            .options(ScanCommandOptions(
                path: "C:\\scan root",
                linkPolicy: .followWithinRoot,
                mountPolicy: .crossMountedVolumes
            ))
        )
        XCTAssertEqual(
            ScanCommandCore.parse(arguments: ["tool", "--", "-fixture"]),
            .options(ScanCommandOptions(
                path: "-fixture",
                linkPolicy: .doNotFollow,
                mountPolicy: .stayInRootScope
            ))
        )
        XCTAssertEqual(
            ScanCommandCore.parse(arguments: ["tool", "--unknown"]),
            .error("unknown option: --unknown")
        )
        XCTAssertEqual(ScanCommandCore.parse(arguments: ["tool"]), .error("missing PATH"))
        XCTAssertEqual(
            ScanCommandCore.parse(arguments: ["tool", "a", "b"]),
            .error("expected exactly one PATH")
        )
    }

    func testJSONIsStableEscapedAndCategorySortedForWindowsPath() {
        let report = ScanCommandReport(
            path: "C:\\Tést Folder\\a\"b\n",
            status: "finished",
            metric: "allocatedBytes",
            nodeCount: 3,
            knownBytes: 4_096,
            complete: false,
            issueCount: 3,
            issues: [
                ScanCommandIssueReport(category: .mountBoundary, count: 1),
                ScanCommandIssueReport(category: .permissionDenied, count: 2),
            ]
        )
        XCTAssertEqual(
            report.json,
            "{\"schemaVersion\":1,\"path\":\"C:\\\\Tést Folder\\\\a\\\"b\\n\","
                + "\"status\":\"finished\",\"metric\":\"allocatedBytes\","
                + "\"nodeCount\":3,\"knownBytes\":4096,\"complete\":false,"
                + "\"issueCount\":3,\"issues\":[{\"category\":\"permissionDenied\","
                + "\"count\":2},{\"category\":\"mountBoundary\",\"count\":1}]}"
        )
    }

    func testRunnerUsesInjectedRootAndExecutableName() async {
        let success = await ScanCommandCore.execute(
            arguments: ["diskit-test", "fixture"],
            executableName: "diskit-test",
            rootToken: { _ in Self.fixtureRoot() }
        )
        XCTAssertEqual(success.exitCode, 0)
        XCTAssertTrue(success.standardError.isEmpty)
        XCTAssertTrue(success.standardOutput.contains("\"status\":\"finished\""))
        XCTAssertTrue(success.standardOutput.contains("\"nodeCount\":2"))

        let missing = await ScanCommandCore.execute(
            arguments: ["diskit-test", "missing"],
            executableName: "diskit-test",
            rootToken: { _ in ScanRootToken { throw ScanStartError.unavailableRoot } }
        )
        XCTAssertEqual(missing.exitCode, 2)
        XCTAssertTrue(missing.standardOutput.isEmpty)
        XCTAssertEqual(missing.standardError, "diskit-test: unavailableRoot\n")

        let usage = await ScanCommandCore.execute(
            arguments: ["diskit-test", "--unknown"],
            executableName: "diskit-test",
            rootToken: { _ in Self.fixtureRoot() }
        )
        XCTAssertEqual(usage.exitCode, 2)
        XCTAssertEqual(
            usage.standardError,
            "diskit-test: unknown option: --unknown\n"
                + "Usage: diskit-test [--follow-links] [--cross-mounts] [--] PATH\n"
        )
    }

    private static func fixtureRoot() -> ScanRootToken {
        ScanRootToken {
            ResolvedScanRoot(
                record: DiscoveredEntry(
                    displayName: "fixture",
                    kind: .directory,
                    reportedBytes: 1
                ),
                directory: TraversalDirectory { _, _ in
                    TraversalEnumeration(entries: [
                        TraversalEntry(record: DiscoveredEntry(
                            displayName: "file.bin",
                            kind: .regularFile,
                            reportedBytes: 4_095
                        )),
                    ])
                },
                metric: .allocatedBytes,
                mediaClass: .localUnknown
            )
        }
    }
}
