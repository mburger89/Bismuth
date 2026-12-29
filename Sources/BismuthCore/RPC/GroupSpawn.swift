import Foundation

/// Launches a child as the leader of its own process group, and reaps it. Shared by `ServerProcess` and the shell
/// tool, so both signal a whole group with `killpg`.
enum GroupSpawn {
    /// `posix_spawn` with `POSIX_SPAWN_SETPGROUP` (the group id is the child's pid), the three descriptors dup'ed to
    /// 0, 1 and 2, and every other descriptor closed. Every signal is at its default and none is blocked: a child would
    /// otherwise go on ignoring what this process ignores, and not stop on SIGTERM. `parentFDs` are the parent's own pipe
    /// ends, which only the non-macOS branch needs to mark close-on-exec. `inheritFDs` are extra descriptors the child
    /// keeps open at the given numbers. Returns the child's pid.
    static func spawn(executable: String, arguments: [String], environment: [String: String],
                      currentDirectory: URL, stdinFD: Int32, stdoutFD: Int32, stderrFD: Int32,
                      parentFDs: [Int32] = [], inheritFDs: [(source: Int32, target: Int32)] = []) throws -> pid_t {
        #if os(macOS)
        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        for (fd, target) in [(stdinFD, Int32(0)), (stdoutFD, 1), (stderrFD, 2)] {
            posix_spawn_file_actions_adddup2(&actions, fd, target)
        }
        for (source, target) in inheritFDs { posix_spawn_file_actions_adddup2(&actions, source, target) }
        let chdirResult = currentDirectory.path.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) }
        var flags = Int32(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        #if os(macOS)
        flags |= Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
        #else
        // No CLOEXEC_DEFAULT here: mark every pipe end close-on-exec, the parent's ends too, or the child would
        // inherit them (a stdin write end it holds never lets the child see EOF). The dup2'd copies stay open.
        for fd in [stdinFD, stdoutFD, stderrFD] + parentFDs { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        #endif
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var everything = sigset_t()
        sigfillset(&everything)
        var nothing = sigset_t()
        sigemptyset(&nothing)
        posix_spawnattr_setsigdefault(&attributes, &everything)
        posix_spawnattr_setsigmask(&attributes, &nothing)

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for p in argv { free(p) }
            for p in envp { free(p) }
        }
        var pid: pid_t = 0
        let rc = chdirResult == 0 ? posix_spawn(&pid, executable, &actions, &attributes, argv, envp) : chdirResult
        if rc != 0 { throw ServerProcessError.launchFailed(String(cString: strerror(rc))) }
        return pid
    }

    /// Waits for `pid` to exit, reaps it and reports the status (128 + signal when killed by a signal).
    static func reapLeader(_ pid: pid_t, _ done: @escaping @Sendable (Int32) -> Void) {
        func status(_ raw: Int32) -> Int32 {
            let signal = raw & 0x7f
            return signal == 0 ? (raw >> 8) & 0xff : 128 + signal
        }
        #if os(macOS)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler {
            var raw: Int32 = 0
            waitpid(pid, &raw, 0)
            source.cancel()
            done(status(raw))
        }
        source.resume()
        #else
        let thread = Thread {
            var raw: Int32 = 0
            while waitpid(pid, &raw, 0) == -1, errno == EINTR {}
            done(status(raw))
        }
        thread.start()
        #endif
    }
}
