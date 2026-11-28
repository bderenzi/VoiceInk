// mic-in-use [pid]: exit 0 and print "in use" when the process (or, without a pid, any
// process) is capturing audio input; exit 1 and print "idle" otherwise. voiceink-update.sh
// uses it so VoiceInk Local is never replaced while it records. macOS 14+ (process objects).
import CoreAudio
import Foundation

func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ zero: T) -> [T] {
    var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    var values = [T](repeating: zero, count: Int(size) / MemoryLayout<T>.stride)
    let status = values.withUnsafeMutableBytes { buffer in
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, buffer.baseAddress!)
    }
    return status == noErr ? values : []
}

let wanted = CommandLine.arguments.count > 1 ? pid_t(CommandLine.arguments[1]) : nil
let processes: [AudioObjectID] = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, 0)
for process in processes {
    let pid: [pid_t] = read(process, kAudioProcessPropertyPID, 0)
    let capturing: [UInt32] = read(process, kAudioProcessPropertyIsRunningInput, 0)
    guard capturing.first == 1, let pid = pid.first else { continue }
    if wanted == nil || wanted == pid {
        print("in use (pid \(pid))")
        exit(0)
    }
}
print("idle")
exit(1)
