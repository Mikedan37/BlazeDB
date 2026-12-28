//
//  TestSize.swift
//  How large the heavy tests run.
//

import Foundation

enum TestSize {
    /// Full size only on request: `RUN_HEAVY_STRESS=1`. Everything else, a developer's Mac included, runs the small
    /// size. It checks the same behaviour on less data.
    ///
    /// GitHub's machines have 7 to 16 GB, and whole suites at full size in one process ran out of memory there. So a
    /// GitHub job must also set `BLAZEDB_FULL_SIZE=1`, and run each test in a process of its own
    /// (`Scripts/run-full-size.sh`).
    static let isFull: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["RUN_HEAVY_STRESS"] == "1" && (env["GITHUB_ACTIONS"] != "true" || env["BLAZEDB_FULL_SIZE"] == "1")
    }()
}
