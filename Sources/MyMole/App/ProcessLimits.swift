import Darwin

/// Limits macOS gives the process that the app adjusts for itself at launch.
enum ProcessLimits {
    /// The most open files macOS lets a process ask for (`OPEN_MAX`).
    static let mostOpenFiles: rlim_t = 10_240

    /// The limit on open files to ask for, or nil to leave it. macOS starts
    /// an app with room for 256, and a scan holds a folder open for each of
    /// its walkers: with every pane scanning at once, as Hyperspeed lets
    /// them, that is passed, and folders then read as unreadable.
    static func openFiles(current: rlim_t, most: rlim_t) -> rlim_t? {
        let wanted = min(most, mostOpenFiles)
        return current < wanted ? wanted : nil
    }

    /// Raises the limit on open files as far as the process is allowed. Never lowers it.
    static func raiseOpenFiles() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, let wanted = openFiles(current: limit.rlim_cur, most: limit.rlim_max) else { return }
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }
}
