import Foundation
import GluonCore

/// Who asks from outside, as far as macOS says. The names are chosen by the programs themselves, so this is
/// only for the owner to read and never decides anything.
package struct CallerChain: Equatable, Sendable {
    let process: Int32
    /// The caller first, then whoever started it. Git calls `ssh-keygen`, which says little by itself.
    let programs: [String]

    init(process: Int32, programs: [String]) { (self.process, self.programs) = (process, programs) }

    init(process: Int32) {
        var (next, names) = (process, [String]())
        while next > 1, names.count < 5 {
            var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let n = proc_pidpath(next, &path, UInt32(path.count))
            guard n > 0 else { break }
            names.append(PromptText.clean(String(decoding: path[..<Int(n)].split(separator: UInt8(ascii: "/")).last ?? [], as: UTF8.self)))
            var info = proc_bsdinfo()
            let room = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(next, PROC_PIDTBSDINFO, 0, &info, room) == room else { break }
            next = pid_t(info.pbi_ppid)
        }
        self.init(process: process, programs: names)
    }

    /// Nil if it is not a program of the same user.
    init?(_ socket: Int32) {
        var (user, group) = (uid_t.max, gid_t.max)
        guard getpeereid(socket, &user, &group) == 0, user == geteuid() else { return nil }
        var (process, size) = (pid_t(0), socklen_t(MemoryLayout<pid_t>.size))
        getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &process, &size)
        self.init(process: process)
    }
}
