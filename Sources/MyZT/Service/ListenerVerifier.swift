// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Andrey Sichevoy (aka Andrew Sichevoi)

import Darwin
import Foundation

/// Outcome of looking at whoever listens on the service port, before the token is sent to it.
enum ListenerCheck: Equatable {
    /// Every listener on the port runs as root or as the current user.
    case trusted
    /// Nothing listens: an ordinary "service not running", not a trust problem.
    case nobody
    /// A listener runs as someone else, or could not be identified. The token must not be sent.
    case refused(String)
}

protocol ListenerVerifier: Sendable {
    func verify(port: UInt16) async -> ListenerCheck
}

struct Listener: Equatable {
    var pid: Int32
    var process: String
    var address: String
}

/// Reads `netstat -anv -p tcp`, which lists the owning pid of every socket (root's included)
/// without needing root. `lsof` shows nothing for sockets of other users, so it cannot be used.
enum NetstatParser {
    // After the state column: rxbytes txbytes rhiwat shiwat `name:pid` then the 5-digit flags.
    // swiftlint:disable:next force_try
    private static let owner = try! NSRegularExpression( // literal pattern: a failure is a programmer error
        pattern: #"LISTEN\s+\d+\s+\d+\s+\d+\s+\d+\s+(.+?):(\d+)\s+[0-9a-fA-F]{5}\s"#)

    /// LISTEN rows whose local address ends in `.port`. Returns nil when such a row cannot be
    /// read, so the caller fails closed instead of treating "could not parse" as "nobody there".
    /// The output may contain non-UTF-8 bytes; they are replaced, not fatal.
    static func listeners(in output: Data, port: UInt16) -> [Listener]? {
        // swiftlint:disable:next optional_data_string_conversion
        let text = String(decoding: output, as: UTF8.self) // lossy on purpose, see above
        var found: [Listener] = []
        for line in text.split(whereSeparator: \.isNewline) where line.contains("LISTEN") {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard tokens.count > 5, tokens[0].hasPrefix("tcp"), tokens[5] == "LISTEN",
                tokens[3].hasSuffix(".\(port)")
            else { continue }
            let row = String(line)
            guard let m = owner.firstMatch(in: row, range: NSRange(row.startIndex..., in: row)),
                let nameRange = Range(m.range(at: 1), in: row),
                let pidRange = Range(m.range(at: 2), in: row),
                let pid = Int32(row[pidRange])
            else { return nil }
            found.append(Listener(pid: pid, process: String(row[nameRange]), address: String(tokens[3])))
        }
        return found
    }

    /// Every listener must run as root or as `me`; one foreign listener (for example a loopback
    /// bind next to the real wildcard one) is enough to refuse.
    static func decide(
        _ listeners: [Listener]?, me: uid_t, uidOf: (Int32) -> uid_t?
    ) -> ListenerCheck {
        guard let listeners else { return .refused("could not read the listener list") }
        if listeners.isEmpty { return .nobody }
        for l in listeners {
            guard let uid = uidOf(l.pid) else { return .refused("could not identify the listener's owner") }
            if uid != 0 && uid != me { return .refused("the listener runs as another user") }
        }
        return .trusted
    }
}

struct LiveListenerVerifier: ListenerVerifier {
    func verify(port: UInt16) async -> ListenerCheck {
        guard let output = await Self.runNetstat() else { return .refused("netstat did not run") }
        return NetstatParser.decide(
            NetstatParser.listeners(in: output, port: port), me: getuid(), uidOf: Self.uid(ofPID:))
    }

    /// Effective uid of any process. `proc_pidinfo` is refused for other users' processes, but
    /// the process table behind `ps` (`KERN_PROC_PID`) is readable by everyone.
    static func uid(ofPID pid: Int32) -> uid_t? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
            size == MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid
        else { return nil }
        return info.kp_eproc.e_ucred.cr_uid
    }

    /// Absolute path and a fixed locale: nothing from the environment decides what runs or how
    /// it prints. A watchdog ends a hung child so a sync can never wait on it forever.
    private static func runNetstat() async -> Data? {
        await Task.detached(priority: .utility) { () -> Data? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
            process.arguments = ["-anv", "-p", "tcp"]
            process.environment = ["LC_ALL": "C"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: watchdog)
            // Read before waiting: the output is larger than a pipe buffer.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            watchdog.cancel()
            return process.terminationStatus == 0 ? data : nil
        }.value
    }
}
