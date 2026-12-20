// Build with swiftc -O delay.swift -o "$HOME/Library/Application Support/DesktopAudio/delay"
// With no argument, report the current offset. A single argument sets it in milliseconds.
import CoreAudio
import Foundation

struct Profile: Decodable {
    let group: String
    let speaker: String
    let peer: String
    let rate: Double
    let previewTrim: Int?
}

let system = AudioObjectID(kAudioObjectSystemObject)
let output = kAudioDevicePropertyScopeOutput
func address(_ key: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: key, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func read<T>(_ id: AudioObjectID, _ property: AudioObjectPropertyAddress, _ initial: T) -> T {
    var p = property, value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutableBytes(of: &value) { bytes in
        AudioObjectGetPropertyData(id, &p, 0, nil, &size, bytes.baseAddress!)
    }
    guard status == noErr, size == MemoryLayout<T>.size else { exit(2) }
    return value
}

func uid(_ id: AudioObjectID) -> String {
    let value = read(id, address(kAudioDevicePropertyDeviceUID), Optional<Unmanaged<CFString>>.none)
    guard let value else { exit(2) }
    return value.takeRetainedValue() as String
}

func ids(_ id: AudioObjectID, _ key: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var p = address(key, scope), size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &p, 0, nil, &size) == noErr, size > 0 else { exit(2) }
    var values = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(id, &p, 0, nil, &size, &values) == noErr,
          size == values.count * 4 else { exit(2) }
    return values
}

let path = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/DesktopAudio/delay.plist")
guard let data = try? Data(contentsOf: path),
      let profile = try? PropertyListDecoder().decode(Profile.self, from: data) else { exit(2) }
let group = read(system, address(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0))
guard uid(group) == profile.group,
      Set(ids(group, kAudioAggregateDevicePropertyActiveSubDeviceList).map(uid)) ==
        Set([profile.speaker, profile.peer]) else { exit(3) }

// ExtraLatency belongs to the aggregate's owned subdevice, not the physical USB device.
let children = ids(group, kAudioObjectPropertyOwnedObjects).filter {
    read($0, address(kAudioObjectPropertyClass), UInt32(0)) == kAudioSubDeviceClassID
}
guard children.count == 2, let speaker = children.first(where: { uid($0) == profile.speaker }),
      let peer = children.first(where: { uid($0) == profile.peer }) else { exit(3) }
let rate = read(group, address(kAudioDevicePropertyNominalSampleRate), 0.0)
let latency = address(kAudioSubDevicePropertyExtraLatency, output)
guard rate == profile.rate, rate > 0, read(peer, latency, Double(0)) == 0 else { exit(3) }

// A short, opt-in metronome. Both real outputs use the same host clock.
// No microphone or system-audio capture. The current music route stays intact.
import Synchronization

func audition(_ devices: [AudioObjectID], _ first: Int) {
    let offset = Atomic<Int>(first)
    let epoch = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) + 380_000_000
    var running = [(AudioObjectID, AudioDeviceIOProcID)]()
    defer {
        for (id, proc) in running {
            AudioDeviceStop(id, proc)
            AudioDeviceDestroyIOProcID(id, proc)
        }
    }
    for id in devices {
        let usb = uid(id) == profile.speaker
        let trim = profile.previewTrim ?? 0
        let hz = read(id, address(kAudioDevicePropertyNominalSampleRate), Double(0))
        let streams = ids(id, kAudioDevicePropertyStreams, output)
        guard streams.count == 1, hz == 48000 || hz == 44100 else { exit(6) }
        let fmt = read(streams[0], address(kAudioStreamPropertyVirtualFormat), AudioStreamBasicDescription())
        guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              fmt.mChannelsPerFrame == 2, fmt.mBytesPerFrame == 8, fmt.mSampleRate == hz else { exit(6) }
        let click: [Float] = (0..<Int(hz * 0.036)).map { n in
            let t = Double(n) / hz
            let envelope = min(1, t * 1000) * exp(-t * 70)
            return Float(0.095 * envelope * sin(2 * Double.pi * t * (3900 - 44000 * t)))
        }
        var proc: AudioDeviceIOProcID?
        let code = AudioDeviceCreateIOProcIDWithBlock(&proc, id, nil) { _, _, _, output, time in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            guard buffers.count == 1, buffers[0].mNumberChannels == 2, let raw = buffers[0].mData else { return }
            let samples = raw.assumingMemoryBound(to: Float.self)
            let now = AudioConvertHostTimeToNanos(time.pointee.mHostTime)
            let delta = usb ? offset.load(ordering: .relaxed) + trim : 0
            let start = (Double(now) - Double(epoch)) * 1e-9 - Double(delta) / 1000
            let period = Int(hz * 0.48)
            let pos = Int((start * hz).rounded())
            for n in 0..<(Int(buffers[0].mDataByteSize) / 8) {
                let index = (pos + n) % period
                let v: Float = index >= 0 && index < click.count ? click[index] : 0
                samples[2*n] = v
                samples[2*n+1] = v
            }
        }
        guard code == noErr, let proc, AudioDeviceStart(id, proc) == noErr else { exit(6) }
        running.append((id, proc))
    }
    let until = ProcessInfo.processInfo.systemUptime + 15
    var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    while ProcessInfo.processInfo.systemUptime < until {
        guard read(system, address(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0)) == group else { break }
        let available = poll(&input, 1, 200)
        if available < 0 { break }
        if available > 0 {
            let data = FileHandle.standardInput.availableData
            guard !data.isEmpty else { break }
            if let last = String(decoding: data, as: UTF8.self).split(separator: "\n").last,
               let ms = Int(last), (0...100).contains(ms) {
                offset.store(ms, ordering: .relaxed)
            }
        }
    }
}
if CommandLine.arguments.dropFirst().first == "--preview" {
    let initial = Int((read(speaker, latency, Double(0)) * 1000 / rate).rounded())
    guard (0...100).contains(initial) else { exit(4) }
    audition(ids(group, kAudioAggregateDevicePropertyActiveSubDeviceList), initial)
    exit(0)
}


let reporting = CommandLine.arguments.dropFirst().first == "--state"
let args = CommandLine.arguments.dropFirst(reporting ? 2 : 1)
if !args.isEmpty {
    guard args.count == 1,
          let ms = Int(args.first!), (0...100).contains(ms) else { exit(4) }
    var frames = (Double(ms) * rate / 1000).rounded()
    if read(speaker, latency, 0.0) != frames {
        var p = latency
        guard AudioObjectSetPropertyData(speaker, &p, 0, nil, 8, &frames) == noErr else { exit(5) }
        for _ in 0..<20 {
            usleep(25000)
            if read(speaker, latency, 0.0) == frames { break }
        }
        guard read(speaker, latency, 0.0) == frames else { exit(5) }
    }
}
let ms = read(speaker, latency, 0.0) * 1000 / rate
guard (0...100).contains(ms) else { exit(5) }
if reporting {
    // This particular stack reports its buffering change in the safety offset.
    // Treat that as a pending-change indicator only, never as an acoustic measurement.
    let active = ids(group, kAudioAggregateDevicePropertyActiveSubDeviceList)
    guard let usb = active.first(where: { uid($0) == profile.speaker }),
          let bt = active.first(where: { uid($0) == profile.peer }) else { exit(3) }
    let deviceLatency = address(kAudioDevicePropertyLatency, output)
    let peerRate = read(bt, address(kAudioDevicePropertyNominalSampleRate), Double(0))
    guard peerRate > 0 else { exit(3) }
    let base = Double(read(bt, deviceLatency, UInt32(0))) * rate / peerRate
        - Double(read(usb, deviceLatency, UInt32(0)))
    let safety = read(group, address(kAudioDevicePropertySafetyOffset, output), UInt32(0))
    let buffered = (Double(safety) - base) * 1000 / rate
    print(Int(ms.rounded()), Int(buffered.rounded()))
} else {
    print(Int(ms.rounded()))
}
