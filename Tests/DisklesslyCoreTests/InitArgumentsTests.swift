import XCTest
import DisklesslyCore

final class InitArgumentsTests: XCTestCase {
    func testParsesSupportedOptions() throws {
        XCTAssertEqual(
            try InitArguments.parse(["--backend", "local", "--root", "/Volumes/NAS/Disklessly", "--cache-dir", "/tmp/cache", "--quota", "200M"]),
            InitArguments(backend: "local", root: "/Volumes/NAS/Disklessly", cacheDir: "/tmp/cache", quotaBytes: 200 * 1024 * 1024)
        )
    }

    func testHelpTokenIsAHelpRequestNotAnUnknownOption() throws {
        // The CLI prints usage and exits 0 for `init --help` / `init -h`; the parser signals it instead of throwing.
        XCTAssertTrue(try InitArguments.parse(["--help"]).helpRequested)
        XCTAssertTrue(try InitArguments.parse(["-h"]).helpRequested)
        // Help after real options still wins.
        let parsed = try InitArguments.parse(["--backend", "local", "--quota", "64G", "-h"])
        XCTAssertTrue(parsed.helpRequested)
        XCTAssertEqual(parsed.backend, "local")
        XCTAssertEqual(parsed.quotaBytes, 64 * 1024 * 1024 * 1024)
    }

    func testHelpTokenUsedAsAnOptionValueIsAMissingValueError() {
        // Review nit on #92: `init --root -h` must report "--root requires a value" (exit 2), not print help exit 0,
        // because `-h` is consumed as --root's value by the value guard before the flag loop reaches it.
        let rejected: [([String], String)] = [
            (["--root", "-h"], "--root requires a value"),
            (["--root", "--help"], "--root requires a value"),
            (["--backend", "-h"], "--backend requires a value"),
            (["--cache-dir", "-h"], "--cache-dir requires a value"),
        ]
        for (arguments, message) in rejected {
            XCTAssertThrowsError(try InitArguments.parse(arguments), "\(arguments)") { error in
                XCTAssertEqual(error as? DisklesslyError, .usage(message))
            }
        }
    }

    func testZeroQuotaIsRejectedBecauseItWouldEmptyTheCache() {
        // Review decision on #92: `--quota 0` (and unit-spelled `0G`) parses to zero, under which eviction drops
        // every cached image except the just-used one. The explicit env override DISKLESSLY_QUOTA_BYTES=0 remains the
        // no-cache escape hatch; the documented CLI flag must not accept the footgun.
        let rejected: [String] = ["0", "00", "0G", "0M", "0KiB", "0.0GiB"]
        for raw in rejected {
            XCTAssertThrowsError(try InitArguments.parse(["--quota", raw]), "--quota \(raw)") { error in
                guard case .usage(let message) = error as? DisklesslyError else {
                    XCTFail("--quota \(raw) should be a usage error, got \(error)")
                    return
                }
                XCTAssertTrue(message.contains("--quota"), message)
                XCTAssertTrue(message.contains("positive"), message)
            }
        }
        // A positive fractional size that floors to a nonzero byte count is still accepted.
        let parsed = try? InitArguments.parse(["--quota", "0.00000095367431640625GiB"])
        XCTAssertEqual(parsed?.quotaBytes, 1024)
    }

    func testRejectsMissingUnknownPositionalAndEqualsSyntax() {
        let rejected: [([String], String)] = [
            (["--backend"], "--backend requires a value"),
            (["--root"], "--root requires a value"),
            (["--cache-dir"], "--cache-dir requires a value"),
            (["--quota"], "--quota requires a value"),
            (["--root", "--cache-dir", "/tmp/cache"], "--root requires a value"),
            (["--repo", "/tmp/repo"], "Unknown option: --repo"),
            (["/tmp/repo"], "init does not take a positional argument: /tmp/repo"),
            (["--root=/Volumes/NAS/Disklessly"], "Unknown option: --root=/Volumes/NAS/Disklessly"),
            (["--quota", "soon"], "invalid size: soon"),
            (["--quota", "-1"], "invalid size: -1"),
        ]
        for (arguments, message) in rejected {
            XCTAssertThrowsError(try InitArguments.parse(arguments), "\(arguments)") { error in
                XCTAssertEqual(error as? DisklesslyError, .usage(message))
            }
        }
    }
}
