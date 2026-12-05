import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public struct ProcessCaptureResult: Equatable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool

    public init(status: Int32, stdout: Data, stderr: Data, timedOut: Bool = false) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var succeeded: Bool { !timedOut && status == 0 }
}

/// Runs a child while draining both output pipes from one non-blocking poll
/// loop. This prevents either full pipe from deadlocking the child.
///
/// A timeout covers both the direct child and EOF on its output pipes. If the
/// child exits but a descendant keeps those pipes open, the capture still
/// times out and returns the bytes seen so far.
///
/// Linux/Foundation quirk (#91 review): `Process` watches its internal exit
/// socket pair, whose child end is inherited by the child *and every
/// descendant*; Foundation only waitpids and fires `terminationHandler` after
/// the last holder closes it. The loop therefore observes the direct child
/// independently with `waitid(WNOWAIT)` (never reaping, so Foundation's own
/// waitpid stays intact).
///
/// Timeout cleanup signals the whole spawned process group. Foundation launches
/// every `Process` with `POSIX_SPAWN_SETPGROUP` and no explicit pgid, so the
/// child is a group leader with pgid equal to its pid on both Darwin and
/// corelibs-foundation (verified on macOS and Ubuntu 22.04/Swift 6.1);
/// descendants inherit that group. `kill(-pid, ...)` thus reaps the direct
/// child and escaping descendants together without signalling the caller's own
/// group. After the group is gone the inherited exit-socket holders close and
/// Foundation reaps the child; the run waits briefly for that so
/// `Process.isRunning` is accurate on return.
public enum ProcessCapture {
    private struct PipeDrain {
        let pipe: Pipe
        let fd: Int32
        var isOpen = true
        var bytes = Data()
    }

    private static let pollMilliseconds: Int32 = 25
    private static let cleanupGrace: TimeInterval = 0.25
    private static let terminationGrace: TimeInterval = 0.5
    private static let killGrace: TimeInterval = 1
    // After a group SIGKILL, wait for Foundation's own waitpid/socket callback
    // to mark the Process finished so `process.isRunning` is false on return.
    private static let foundationReapGrace: TimeInterval = 0.5
    private static let readBufferSize = 64 * 1024

    public static func run(_ process: Process, timeout: TimeInterval? = nil) throws -> ProcessCaptureResult {
        let started = DispatchTime.now()
        let deadline = timeout.flatMap { $0 > 0 ? started + $0 : nil }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()

        var drains = [
            PipeDrain(pipe: stdout, fd: stdout.fileHandleForReading.fileDescriptor),
            PipeDrain(pipe: stderr, fd: stderr.fileHandleForReading.fileDescriptor),
        ]
        for index in drains.indices {
            makeNonBlocking(drains[index].fd)
        }

        var processDone = false
        var processReaped = true
        // Set by Process's own terminationHandler, i.e. once Foundation has waitpid-reaped the child. On Linux that
        // handler can be delayed by descendants inheriting its internal exit socket; the waitid probe below observes
        // the direct child independently (WNOWAIT, so Foundation still reaps it).
        var foundationReaped = false
        var observedExitStatus: Int32?
        var timedOut = false
        var terminationRequested = false
        var escalationRequested = false
        var terminationDeadline: DispatchTime?
        var killDeadline: DispatchTime?
        var readerDeadline: DispatchTime?

        while true {
            if !processDone, finished.wait(timeout: .now()) == .success {
                processDone = true
                foundationReaped = true
                if let deadline, hasReached(deadline) {
                    timedOut = true
                }
                readerDeadline = makeReaderDeadline(after: deadline)
            }

            drainReadyPipes(&drains)

            if !processDone, finished.wait(timeout: .now()) == .success {
                processDone = true
                foundationReaped = true
                if let deadline, hasReached(deadline) {
                    timedOut = true
                }
                readerDeadline = makeReaderDeadline(after: deadline)
            }

            // Linux-only Foundation quirk (#91 review): Process's terminationHandler fires only after every holder of
            // its internal exit socket (the child and all descendants) closes it. A grandchild that outlives the direct
            // child keeps that socket open, so the semaphore never signals even though the direct child is a zombie.
            // Observe the direct child with waitid(P_PID, WEXITED|WNOHANG|WNOWAIT): it never waits on descendants and
            // does not reap, leaving Foundation's own waitpid intact. One code path covers macOS and Linux.
            if !processDone, let observedStatus = observeDirectChildExit(process.processIdentifier) {
                processDone = true
                observedExitStatus = observedStatus
                if let deadline, hasReached(deadline) {
                    timedOut = true
                }
                readerDeadline = makeReaderDeadline(after: deadline)
            }

            if processDone, drains.allSatisfy({ !$0.isOpen }) {
                break
            }

            if let readerDeadline, hasReached(readerDeadline) {
                timedOut = true
                // The direct child has exited (or was never observed) but a descendant still holds the output pipes
                // (and, on Linux, Foundation's exit socket). Tear down the whole spawned group so the orphan cannot
                // outlive the capture and keep `Process.isRunning` true; the observed direct-child status is retained.
                // At this point processDone is true and Foundation has (or is about to) reap the direct child, so the
                // group kill must NOT fall back to signalling the recycled direct pid (s546126 review on #91).
                signalProcessGroup(process.processIdentifier, SIGKILL, fallbackToDirectPid: false)
                closeOpenPipes(&drains)
                break
            }

            let now = DispatchTime.now()
            if !processDone, let deadline, !terminationRequested, hasReached(deadline, now: now) {
                timedOut = true
                terminationRequested = true
                terminationDeadline = now + terminationGrace
                // Signal the whole group: `/bin/sh -c "sleep 30"` on Linux dash forks `sleep` instead of exec'ing it,
                // and that descendant inherits the pipes and Foundation's exit socket. Signalling only the direct child
                // leaves the orphan alive and the Foundation completion path stalled. The direct child is still known
                // not-done here, so a direct-pid fallback is safe.
                signalProcessGroup(process.processIdentifier, SIGTERM)
                continue
            }

            if !processDone, terminationRequested, !escalationRequested,
               let terminationDeadline, hasReached(terminationDeadline, now: now) {
                escalationRequested = true
                killDeadline = now + killGrace
                signalProcessGroup(process.processIdentifier, SIGKILL)
                continue
            }

            if !processDone, escalationRequested, let killDeadline, hasReached(killDeadline, now: now) {
                processReaped = false
                timedOut = true
                closeOpenPipes(&drains)
                break
            }

            if !processDone || drains.contains(where: { $0.isOpen }) {
                waitForNextPoll(processDone: processDone, hasPipes: drains.contains(where: { $0.isOpen }))
            }
        }

        // When completion was observed via waitid rather than Foundation's own handler, give Foundation's socket
        // callback (and its asynchronous terminationHandler thread) a bounded moment to reap the child and clear
        // `Process.isRunning`. After a group kill every inherited socket holder is gone, so this normally wakes in
        // milliseconds. The semaphore is only waited on when the handler has not already fired, so successful runs
        // pay no extra latency.
        if !foundationReaped {
            _ = finished.wait(timeout: .now() + foundationReapGrace)
        }

        return ProcessCaptureResult(
            status: resultStatus(processDone: processDone, processReaped: processReaped, foundationReaped: foundationReaped, observedStatus: observedExitStatus, process: process),
            stdout: drains[0].bytes,
            stderr: drains[1].bytes,
            timedOut: timedOut
        )
    }

    /// Signals the spawned process group (`kill(-pid, sig)`), which Foundation creates with pgid == child pid on
    /// both Darwin and Linux and which descendants inherit. Falls back to signalling the direct child alone only when
    /// `fallbackToDirectPid` is true (the child is still known to be running at the call site). Never signals the
    /// caller's own group, and never sends a direct-pid signal after the direct child has exited and been reaped:
    /// that pid may already be recycled by an unrelated process (s546126 review on #91).
    private static func signalProcessGroup(_ pid: pid_t, _ signal: Int32, fallbackToDirectPid: Bool = true) {
        // A pid of 1 (init/launchd) or our own process group id must never be negated into a group kill.
        guard pid > 1, pid != getpgrp() else { return }
        if kill(-pid, signal) == 0 { return }
        guard fallbackToDirectPid else { return }
        // The group no longer exists (e.g. a pipe-holding descendant detached into its own session): the direct child
        // is still alive at the call sites that opt into the fallback, so a direct signal is the best-effort cleanup
        // matching the pre-group behaviour.
        _ = kill(pid, signal)
    }

    /// Status to report: prefer the direct-child exit observed via `waitid(WNOWAIT)` (available even when Foundation’s
    /// terminationHandler is delayed by descendants holding its exit socket on Linux); fall back to Foundation’s
    /// reaped `terminationStatus`. The conservative escalation path that could not confirm the kill reports -1.
    private static func resultStatus(processDone: Bool, processReaped: Bool, foundationReaped: Bool, observedStatus: Int32?, process: Process) -> Int32 {
        guard processDone, processReaped else { return -1 }
        if let observedStatus { return observedStatus }
        return process.terminationStatus
    }

    /// Observes the direct child’s exit without reaping it (`WNOHANG | WNOWAIT`), so Foundation’s own `waitpid` still
    /// reaps the process and its `terminationHandler` fires normally. Returns nil while the child is still running or
    /// after Foundation has already reaped it (then the semaphore path owns completion). Never waits on descendants.
    private static func observeDirectChildExit(_ pid: pid_t) -> Int32? {
        var info = siginfo_t()
        let rc = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        if rc != 0 { return nil }
        // With WNOHANG a still-running child leaves the exit pid at 0.
        //
        // The POSIX `si_pid` / `si_status` spellings are C macros/accessors in
        // glibc and are not imported as Swift members of `siginfo_t`; the
        // SIGCHLD waitid payload is `_sifields._sigchld`. On Darwin they are
        // real struct fields. Using the wrong spelling fails Linux Swift 6.1
        // compilation (the CI matrix the upstream review targets).
        #if canImport(Glibc)
        // glibc spells the SIGCHLD payload fields `si_pid`/`si_status` inside
        // `_sifields._sigchld`; the top-level `si_pid`/`si_status` names are
        // function-like/object macros that Swift's Clang importer does not
        // expose as members (verified against Swift 6.1 on Ubuntu 22.04).
        let observedPid = info._sifields._sigchld.si_pid
        let observedStatus = info._sifields._sigchld.si_status
        #else
        let observedPid = info.si_pid
        let observedStatus = info.si_status
        #endif
        if observedPid != pid { return nil }
        return observedStatus
    }

    private static func makeReaderDeadline(after deadline: DispatchTime?) -> DispatchTime? {
        guard let deadline else { return nil }
        let now = DispatchTime.now()
        return (now > deadline ? now : deadline) + cleanupGrace
    }

    private static func hasReached(_ deadline: DispatchTime, now: DispatchTime = .now()) -> Bool {
        now >= deadline
    }

    private static func waitForNextPoll(processDone: Bool, hasPipes: Bool) {
        if !processDone && !hasPipes {
            Thread.sleep(forTimeInterval: Double(pollMilliseconds) / 1_000)
        }
    }

    private static func makeNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func drainReadyPipes(_ drains: inout [PipeDrain]) {
        var descriptors: [pollfd] = []
        var indices: [Int] = []
        for (index, drain) in drains.enumerated() where drain.isOpen {
            descriptors.append(pollfd(
                fd: drain.fd,
                events: Int16(POLLIN),
                revents: 0
            ))
            indices.append(index)
        }

        guard !descriptors.isEmpty else { return }
        let ready = descriptors.withUnsafeMutableBufferPointer {
            poll($0.baseAddress, nfds_t($0.count), pollMilliseconds)
        }
        if ready < 0 {
            if errno == EINTR { return }
            closeOpenPipes(&drains)
            return
        }
        guard ready > 0 else { return }

        let events = Int32(POLLIN | POLLHUP | POLLERR | POLLNVAL)
        for slot in descriptors.indices where descriptors[slot].revents != 0 {
            let index = indices[slot]
            guard Int32(descriptors[slot].revents) & events != 0 else { continue }
            readAvailable(from: &drains[index])
        }
    }

    private static func readAvailable(from drain: inout PipeDrain) {
        guard drain.isOpen else { return }
        var buffer = [UInt8](repeating: 0, count: readBufferSize)
        let count = buffer.withUnsafeMutableBytes {
            read(drain.fd, $0.baseAddress, $0.count)
        }
        if count > 0 {
            drain.bytes.append(contentsOf: buffer[0..<count])
            return
        }
        if count == 0 {
            close(&drain)
            return
        }
        if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
            return
        }
        close(&drain)
    }

    private static func closeOpenPipes(_ drains: inout [PipeDrain]) {
        for index in drains.indices {
            close(&drains[index])
        }
    }

    private static func close(_ drain: inout PipeDrain) {
        guard drain.isOpen else { return }
        drain.isOpen = false
        try? drain.pipe.fileHandleForReading.close()
    }
}
