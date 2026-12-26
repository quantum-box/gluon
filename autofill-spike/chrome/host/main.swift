import Foundation
import LocalAuthentication

// Dummy values only. One request per process: check the caller, verify the person, return one item.
// The site is checked again here so a broken extension cannot widen access by itself.
let allowedOrigins: Set<String> = ["http://localhost:8765"]
let allowedCaller = "chrome-extension://cgkencnmkhdakmkcmkfhmhihkloodbcp/"

func reply(_ object: [String: String]) -> Never {
    let body = try! JSONSerialization.data(withJSONObject: object)
    var length = UInt32(body.count)
    FileHandle.standardOutput.write(Data(bytes: &length, count: 4) + body)
    exit(0)
}

func readRequest() -> [String: Any]? {
    let input = FileHandle.standardInput
    guard let header = try? input.read(upToCount: 4), header.count == 4 else { return nil }
    let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    guard length > 0, length <= 4096,
          let body = try? input.read(upToCount: Int(length)), body.count == Int(length) else { return nil }
    return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
}

guard CommandLine.arguments.dropFirst().first == allowedCaller,
      let request = readRequest(),
      let origin = request["origin"] as? String, allowedOrigins.contains(origin),
      let kind = request["kind"] as? String, ["password", "otp"].contains(kind) else {
    reply(["error": "denied"])
}

let done = DispatchSemaphore(value: 0)
var verified = false
LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                           localizedReason: "\(origin) にダミーの値を入力") { ok, _ in
    verified = ok
    done.signal()
}
guard done.wait(timeout: .now() + 60) == .success, verified else { reply(["error": "not-verified"]) }

reply(kind == "otp" ? ["code": "123456"] : ["user": "spike-user", "password": "dummy-password-not-secret"])
