import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Finds and ends a server's descendant processes. `sourcekit-lsp` starts
/// `swift-package experimental-build-server` (and compilers under it) in their own
/// process groups, so ending the server — or the client's own process group —
/// leaves them running. Teardown snapshots the tree while the server is alive
/// (once it exits, its children are reparented and can no longer be found), then
/// ends each survivor's group.
enum LSPProcessTree {
    /// One process, identified by pid *and* start time so a recycled pid is never
    /// signalled.
    struct Member: Hashable, Sendable {
        var pid: pid_t
        var parent: pid_t
        var group: pid_t
        var started: TimeInterval
    }

    /// Every live descendant of `root` (children, grandchildren, …), parents first.
    static func descendants(of root: pid_t) -> [Member] {
        let all = snapshot()
        var children: [pid_t: [Member]] = [:]
        for member in all { children[member.parent, default: []].append(member) }
        var result: [Member] = []
        var queue = children[root] ?? []
        while !queue.isEmpty {
            let member = queue.removeFirst()
            result.append(member)
            queue += children[member.pid] ?? []
        }
        return result
    }

    /// SIGTERM each surviving member — its whole process group when it leads one
    /// that isn't ours — then SIGKILL whatever is left after `grace`.
    static func terminate(_ members: [Member], grace: Duration = .seconds(2)) async {
        guard !members.isEmpty else { return }
        signal(alive(members), SIGTERM)
        let deadline = ContinuousClock.now + grace
        while ContinuousClock.now < deadline, !alive(members).isEmpty {
            try? await Task.sleep(for: .milliseconds(50))
        }
        signal(alive(members), SIGKILL)
    }

    /// SIGKILL one process (the server itself, when it ignored SIGTERM).
    static func forceKill(_ pid: pid_t) {
        #if canImport(Darwin)
        if pid > 0 { kill(pid, SIGKILL) }
        #endif
    }

    /// The members still running under the same identity.
    static func alive(_ members: [Member]) -> [Member] {
        let current = Set(snapshot())
        return members.filter { member in
            current.contains { $0.pid == member.pid && $0.started == member.started }
        }
    }

    private static func signal(_ members: [Member], _ signal: Int32) {
        #if canImport(Darwin)
        let ownGroup = getpgrp()
        for member in members {
            if member.group == member.pid && member.group != ownGroup {
                killpg(member.group, signal)
            } else {
                kill(member.pid, signal)
            }
        }
        #endif
    }

    /// The process table (pid, parent, group, start time).
    static func snapshot() -> [Member] {
        #if canImport(Darwin)
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        // Headroom for processes started between the size query and the read.
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        size = table.count * stride
        guard sysctl(&mib, 3, &table, &size, nil, 0) == 0 else { return [] }
        return table.prefix(size / stride).map { info in
            let start = info.kp_proc.p_un.__p_starttime
            return Member(
                pid: info.kp_proc.p_pid,
                parent: info.kp_eproc.e_ppid,
                group: info.kp_eproc.e_pgid,
                started: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
        }
        #else
        return []
        #endif
    }
}
