// Build-time fixture for an output-only preflight. No microphone or audio files are read.
// 135 ms of signed 24-bit PCM at a peak of 4 / 8,388,608 (about -126 dBFS).
import Foundation

guard CommandLine.arguments.count == 2 else {
    fatalError("Pass one output WAV path")
}
var wave = Data()
func label(_ name: String) { wave.append(contentsOf: name.utf8) }
func little<T: FixedWidthInteger>(_ n: T) {
    var value = n.littleEndian
    withUnsafeBytes(of: &value) { wave.append(contentsOf: $0) }
}
let cycles = 1620
let payload = UInt32(cycles * 4 * 3)
label("RIFF")
little(payload + 36)
label("WAVEfmt ")
little(UInt32(16))
little(UInt16(1))
little(UInt16(1))
little(UInt32(48000))
little(UInt32(144000))
little(UInt16(3))
little(UInt16(24))
label("data")
little(payload)
let frame: [UInt8] = [0, 0, 0, 4, 0, 0, 0, 0, 0, 252, 255, 255]
for _ in 0..<cycles { wave.append(contentsOf: frame) }
precondition(wave.count == 19484)
try wave.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
