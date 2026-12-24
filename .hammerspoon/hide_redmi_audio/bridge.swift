import Foundation
import IOKit
import AppKit
import CryptoKit

// IOAVService is private. Resolve at runtime so an OS update can fail closed.
typealias AV = CFTypeRef
typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<AV>?
typealias ReadEDID = @convention(c) (AV, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
typealias Override = @convention(c) (AV, UInt32, CFData?) -> IOReturn
func fail(_ reason: String) -> Never { fputs(reason + "\n", stderr); exit(1) }
func api<T>(_ name: String) -> T {
    guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { fail("missing_" + name) }
    return unsafeBitCast(address, to: T.self)
}
func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format:"%02x", $0) }.joined()
}
let root = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Redmi27U/hdmi")
func file(_ name: String) -> URL { root.appendingPathComponent(name) }
func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: file(name).path) }
let cmd = CommandLine.arguments.dropFirst().first ?? "check"
guard ["check","apply","restore"].contains(cmd) else { fail("invalid_command") }
let lock = open(file("lock").path, O_CREAT | O_RDWR, 0o600)
guard lock >= 0, flock(lock, LOCK_EX) == 0 else { fail("lock_failed") }
guard let pins = try? String(contentsOf: file("pins"), encoding: .utf8).split(separator:"\n").map(String.init),
      pins.count == 2, pins[0] != pins[1] else { fail("pins_missing") }
let create: Create = api("IOAVServiceCreateWithService")
let readEDID: ReadEDID = api("IOAVServiceCopyEDID")
let override: Override = api("IOAVServiceSetVirtualEDIDMode")
var iterator: io_iterator_t = 0
guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator) == 0
else { fail("enumeration_failed") }
var matches: [(AV,String)] = []
while true {
    let service = IOIteratorNext(iterator)
    if service == 0 { break }
    defer { IOObjectRelease(service) }
    guard IORegistryEntryCreateCFProperty(service, "Location" as CFString, nil, 0)?.takeRetainedValue() as? String == "External",
          let av = create(nil, service)?.takeRetainedValue() else { continue }
    var ref: Unmanaged<CFData>?
    let result = readEDID(av, &ref)
    guard let raw = ref?.takeRetainedValue(), result == 0 else { continue }
    let hash = digest(raw as Data)
    if pins.contains(hash) { matches.append((av,hash)) }
}
IOObjectRelease(iterator)
guard matches.count == 1 else { fail(matches.isEmpty ? "no_match" : "ambiguous") }
let (av,hash) = matches[0]
if cmd == "check" { print(hash == pins[0] ? "factory" : "video"); exit(0) }
if cmd == "restore" {
    guard exists("owned") else { print("idle"); exit(0) }
    let r = override(av, 0, nil)
    guard r == 0 else { fail(String(format:"reset_%08x", r)) }
    try FileManager.default.removeItem(at: file("owned"))
    print("restored")
} else {
    guard exists("enabled") else { fail("disabled") }
    guard NSRunningApplication.runningApplications(withBundleIdentifier:"com.eoleedi.cowl").isEmpty
    else { fail("other_app_running") }
    guard hash == pins[0] else { print("already_set"); exit(0) }
    guard let video = try? Data(contentsOf: file("video.bin")), digest(video) == pins[1],
          let original = try? Data(contentsOf: file("factory.bin")), digest(original) == hash,
          original.count == video.count, original.prefix(128) == video.prefix(128)
    else { fail("profile_mismatch") }
    let owned = exists("owned")
    try Data().write(to: file("owned"), options: .atomic)
    let r = override(av, 1, video as CFData)
    if r != 0 {
        if !owned { try? FileManager.default.removeItem(at: file("owned")) }
        fail(String(format:"apply_%08x", r))
    }
    print("requested")
}
