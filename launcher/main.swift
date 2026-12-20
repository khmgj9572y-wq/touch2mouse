// Touch2Mouse launcher: a tiny fixed program that keeps the touchscreen engine running.
// The engine lives outside the app bundle so it can be updated without invalidating the app's macOS permissions.
import Foundation
let enginePath = NSHomeDirectory() + "/Library/Application Support/Touch2Mouse/touch2mouse-engine"
var child: pid_t = 0
func stop(_ sig: Int32) { if child > 0 { kill(child, SIGTERM) }; exit(0) }
signal(SIGTERM, stop); signal(SIGINT, stop)
setvbuf(stdout, nil, _IOLBF, 0)
while true {
    var cargs: [UnsafeMutablePointer<CChar>?] = ([enginePath] + CommandLine.arguments.dropFirst()).map { strdup($0) } + [nil]
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, enginePath, nil, nil, &cargs, environ)
    if rc != 0 { print("launcher: cannot start engine at \(enginePath) (error \(rc))"); sleep(5); continue }
    child = pid
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    child = 0
    let exited = (status & 0x7f) == 0, code = (status >> 8) & 0xff
    if exited && code == 0 { exit(0) }          // clean exit: stop
    print("launcher: engine ended (exit \(exited ? Int(code) : -1)); restarting")
    sleep(code == 75 ? 0 : 1)
}
