import Compression
import Foundation
import IPSWKit

/// The guest's own audio device: the HAL plug-in in guest/IOSEmulAudio (built by
/// scripts/build-guest-audio.sh, committed as Resources/IOSEmulAudio.bin with its CDHash).
///
/// iOS's audio server mixes into it and it hands each mix to the emulator with a hypercall
/// (IOS_HCALL_AUDIO_WRITE, qemu/patches/inferno/0146), so no sound waits on the emulated codec's
/// DMA timing.
///
/// A direct install cannot add files to the system volume, so the plug-in takes the place of the
/// executable of CarPlayHalogen.driver, a HAL plug-in the emulated phone never uses (its Info.plist
/// stays; the plug-in exports the factory it names). The executable is APFS-compressed: its
/// resource fork is rewritten as LZFSE chunks in the fork's own space and the decmpfs header (type,
/// size) is changed in place. The kernel runs the plug-in because its CDHash is added to the static
/// trust cache at boot (`trustCache(_:)`).
///
/// The device's UID is "Speake": VirtualAudio treats the device whose UID is "Speaker" as the
/// built-in speaker, and the codec publishes one with that UID too. Two devices with one UID left
/// the speaker route on the codec's (the HAL builds its aggregate from the first device with the
/// UID) with VirtualAudio's layout taken from the plug-in's, and the route failed. So VirtualAudio's
/// "Speaker" is shortened to "Speake" (`virtualAudioPatches`), only when the plug-in is in place.
public enum GuestAudio {
    static let target = "Library/Audio/Plug-Ins/HAL/CarPlayHalogen.driver/CarPlayHalogen"
    /// Next to the disk: written when the plug-in is in place, so the boot adds its CDHash.
    static let marker = "guest-audio.txt"
    static let virtualAudio = ["Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio",
                               "System/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio"]

    /// VirtualAudio's "Speaker": the constant CFString its PhysicalDevice factory and is-speaker
    /// test compare device UIDs with (its length), and the C string the speaker-protection setup
    /// and the receiver port look the device up by (also the port's name), both cut to "Speake".
    static let virtualAudioPatches: [String: [SharedCachePatches.Patch]] = [
        "18A373": [
            SharedCachePatches.Patch(
                address: 0x5F_A3F8, original: 7, replacement: 6,
                reason: "VirtualAudio: the built-in speaker is the device with UID \"Speake\" (CFSTR(\"Speaker\") length 7 -> 6)"),
            SharedCachePatches.Patch(
                address: 0x57_5694, original: 0x4100_7265, replacement: 0x4100_0065,
                reason: "VirtualAudio: speaker protection finds the speaker by UID \"Speake\" (\"Speaker\" -> \"Speake\")"),
            // The HAL adds an input stream of its own to the device once VirtualAudio has counted
            // its streams, so the route aggregate has one more than VirtualAudio's usage template.
            // The template only sets the streams it has, so the check need not throw (the extra
            // stream keeps the usage the HAL reported).
            SharedCachePatches.Patch(
                address: 0x2D_427C, original: 0x5400_6A81, replacement: 0xD503_201F,
                reason: "VirtualAudio: a route aggregate with more streams than the usage template is fine (b.ne throw -> nop)"),
            SharedCachePatches.Patch(
                address: 0x39_4AB0, original: 0x5400_27A1, replacement: 0xD503_201F,
                reason: "VirtualAudio: the same stream-count check in the other aggregate's usage (b.ne throw -> nop)"),
            // Whether VirtualAudio sees the device before or after the HAL's extra input stream is
            // a race: the speaker must then have two or three input streams, the tap the last.
            SharedCachePatches.Patch(
                address: 0x36_95BC, original: 0x7100_0C1F, replacement: 0x7100_101F,
                reason: "VirtualAudio: the speaker may have three input streams (cmp w0, #3 -> #4)"),
            SharedCachePatches.Patch(
                address: 0x36_AB70, original: 0xAA00_03E8, replacement: 0xAA00_03F4,
                reason: "VirtualAudio: tap check keeps the input stream count (mov x20, x0)"),
            SharedCachePatches.Patch(
                address: 0x36_AB78, original: 0x7100_091F, replacement: 0x7100_0A9F,
                reason: "VirtualAudio: tap check wants at least two input streams (cmp w20, #2)"),
            SharedCachePatches.Patch(
                address: 0x36_AB7C, original: 0x5400_0421, replacement: 0x5400_0423,
                reason: "VirtualAudio: tap check wants at least two input streams (b.ne -> b.lo)"),
            SharedCachePatches.Patch(
                address: 0x36_AB94, original: 0x5280_0022, replacement: 0x5100_0682,
                reason: "VirtualAudio: the tap is the last input stream (mov w2, #1 -> sub w2, w20, #1)"),
            SharedCachePatches.Patch(
                address: 0x2A_A2E8, original: 0x7100_041F, replacement: 0x7100_0402,
                reason: "VirtualAudio: the speaker's tap listener takes the last input stream (cmp w0, #1 -> subs w2, w0, #1)"),
            SharedCachePatches.Patch(
                address: 0x2A_A304, original: 0x5280_0022, replacement: 0xD503_201F,
                reason: "VirtualAudio: the speaker's tap listener takes the last input stream (mov w2, #1 -> nop)"),
        ],
    ]

    /// Whether `install`'s report says the plug-in is in place and VirtualAudio routes to it.
    static func inPlace(_ report: String) -> Bool {
        report.contains("guest audio: plug-in in place") || report.contains("guest audio: already in place")
    }

    static var binary: Data? {
        Bundle.module.url(forResource: "IOSEmulAudio", withExtension: "bin").flatMap { try? Data(contentsOf: $0) }
    }

    /// The plug-in's 20-byte CDHash (SHA-256, truncated), as the trust cache keeps it.
    static var cdhash: Data? {
        guard let url = Bundle.module.url(forResource: "IOSEmulAudio", withExtension: "cdhash"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let hex = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hex.count == 40 else { return nil }
        var out = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let byte = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(byte)
            i = j
        }
        return out
    }

    /// Puts the plug-in in place. Returns report lines; a failure leaves the file as it was where
    /// it can (the checks run before anything is written).
    static func install(container: APFSContainer, build: String) -> [String] {
        guard let patches = virtualAudioPatches[build] else { return ["guest audio: no VirtualAudio patch for \(build)"] }
        let lines = installPlugIn(container: container)
        guard let first = lines.first, inPlace(first) else { return lines }
        // The plug-in is inert until its CDHash is trusted, so a VirtualAudio that cannot be
        // patched leaves the codec's speaker as it was.
        do {
            let volumes = try container.volumes()
            guard let system = volumes.first(where: { $0.role == 0x1 }) ?? volumes.first,
                  let found = virtualAudio.lazy.compactMap({ p in
                      (try? container.compressedFile(volume: system.oid, path: p)).map { (path: p, file: $0) }
                  }).first else {
                return ["guest audio: VirtualAudio not found compressed; plug-in not used"]
            }
            let path = found.path, file = found.file
            let report = try CompressedFilePatch.apply(patches, to: file, path: path, container: container)
            let applied = ["patched in place", "chunk recompressed", "already patched"]
            guard report.count == patches.count,
                  report.allSatisfy({ line in applied.contains { line.contains($0) } }) else {
                return ["guest audio: VirtualAudio not patched; plug-in not used"] + report
            }
            return lines + report
        } catch {
            return ["guest audio: VirtualAudio not patched (\(error)); plug-in not used"]
        }
    }

    static func installPlugIn(container: APFSContainer) -> [String] {
        do {
            guard let plugin = binary, cdhash != nil else { return ["guest audio: plug-in not bundled"] }
            let volumes = try container.volumes()
            guard let system = volumes.first(where: { $0.role == 0x1 }) ?? volumes.first else {
                return ["guest audio: no system volume"]
            }
            guard let file = try container.compressedFile(volume: system.oid, path: target) else {
                return ["guest audio: \(target) is not compressed; not handled"]
            }
            guard !file.fork.isEmpty else { return ["guest audio: \(target) has no resource fork (type \(file.type))"] }
            var forkLength: UInt64 = 0
            for extent in file.fork {
                guard extent.logical == forkLength else { return ["guest audio: \(target)'s fork has a hole"] }
                forkLength += extent.length
            }
            if file.type == 12, file.size == UInt64(plugin.count),
               (try? CompressedFilePatch.contents(of: file, container: container)) == plugin {
                return ["guest audio: already in place"]
            }

            // LZFSE resource fork: (chunks + 1) little-endian offsets, then each 64 KiB chunk
            // compressed, or stored after a 0xFF marker when that is not smaller.
            let chunkSize = CompressedFilePatch.chunkSize
            let chunks = (plugin.count + chunkSize - 1) / chunkSize
            var body = Data()
            var offsets: [UInt32] = []
            let tableSize = (chunks + 1) * 4
            for i in 0..<chunks {
                let raw = plugin.subdata(in: i * chunkSize..<min(plugin.count, (i + 1) * chunkSize))
                offsets.append(UInt32(tableSize + body.count))
                if let packed = CompressedFilePatch.encode(raw, type: 12), packed.count < raw.count,
                   CompressedFilePatch.decode(packed, type: 12, rawSize: raw.count) == raw {
                    body += packed
                } else {
                    body += Data([0xFF]) + raw
                }
            }
            offsets.append(UInt32(tableSize + body.count))
            var fork = Data()
            for o in offsets { withUnsafeBytes(of: o.littleEndian) { fork.append(contentsOf: $0) } }
            fork += body
            guard UInt64(fork.count) <= forkLength else {
                return ["guest audio: needs \(fork.count) bytes, \(target)'s fork has \(forkLength)"]
            }
            // The kernel wants the fork's size to end where the last chunk does, so the resource
            // fork's data-stream size changes too (below); its blocks stay, the rest is zeros.
            let forkSize = UInt64(fork.count)
            fork += Data(count: Int(forkLength) - fork.count)
            let check = APFSContainer.CompressedFile(type: 12, size: UInt64(plugin.count), fork: file.fork, inline: Data())

            // The decmpfs header (type and size) and the inode's uncompressed size, both in place.
            let id = try container.objectID(volume: system.oid, path: target)
            var headerChanged = 0, forkChanged = 0
            try container.changeRecords(volume: system.oid, id: id, type: 4) { key, value in
                let nameLength = Int(key.dropFirst(8).prefix(2).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) })
                let name = String(decoding: key.dropFirst(10).prefix(max(0, nameLength - 1)), as: UTF8.self)
                if name == "com.apple.ResourceFork" {
                    // j_xattr_dstream_t after flags and length: the stream's id, then its size.
                    let flags = value.prefix(2).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
                    guard flags & 0x1 != 0, value.count >= 4 + 16 else { return false }
                    let at = value.startIndex + 4 + 8
                    withUnsafeBytes(of: forkSize.littleEndian) { value.replaceSubrange(at..<at + 8, with: $0) }
                    forkChanged += 1
                    return true
                }
                guard name == "com.apple.decmpfs", value.count >= 4 + 16 else { return false }
                let flags = value.prefix(2).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
                guard flags & 0x2 != 0 else { return false }                     // embedded
                let base = value.startIndex + 4
                guard value[base..<base + 4] == Data("fpmc".utf8) else { return false }
                withUnsafeBytes(of: UInt32(12).littleEndian) { value.replaceSubrange(base + 4..<base + 8, with: $0) }
                withUnsafeBytes(of: UInt64(plugin.count).littleEndian) { value.replaceSubrange(base + 8..<base + 16, with: $0) }
                headerChanged += 1
                return true
            }
            guard headerChanged == 1, forkChanged == 1 else {
                return ["guest audio: decmpfs header / fork size not found (\(headerChanged), \(forkChanged))"]
            }
            try container.changeRecords(volume: system.oid, id: id, type: 3) { _, value in
                guard value.count >= 92 else { return false }
                let at = value.startIndex + 84
                withUnsafeBytes(of: UInt64(plugin.count).littleEndian) { value.replaceSubrange(at..<at + 8, with: $0) }
                return true
            }
            var written = 0
            for extent in file.fork {
                let n = Int(extent.length)
                try container.writeBytes(fork.subdata(in: written..<written + n), at: extent.offset)
                written += n
            }
            let readBack = try CompressedFilePatch.contents(of: check, container: container)
            guard readBack == plugin else { return ["guest audio: written, but reads back different"] }
            return ["guest audio: plug-in in place of \(target) (\(plugin.count) bytes, fork \(offsets.last!) of \(forkLength))"]
        } catch {
            return ["guest audio: not installed: \(error)"]
        }
    }

    /// A trust cache (raw v1/v2 body) from `data` (an IM4P or a raw body) with the plug-in's CDHash
    /// added in order, or nil when it cannot be read.
    static func trustCache(_ data: Data) -> Data? {
        guard let hash = cdhash else { return nil }
        var body = (try? IM4P(data).decodedPayload()) ?? data
        guard body.count >= 24 else { return nil }
        func u32(_ at: Int) -> UInt32 { body.subdata(in: body.startIndex + at..<body.startIndex + at + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
        let version = u32(0), count = Int(u32(20))
        let entrySize: Int
        switch version {
        case 1: entrySize = 22
        case 2: entrySize = 24
        default: return nil
        }
        guard body.count == 24 + count * entrySize else { return nil }
        var index = count
        for i in 0..<count {
            let at = body.startIndex + 24 + i * entrySize
            let entry = body.subdata(in: at..<at + 20)
            if entry == hash { return body }
            if entry.lexicographicallyPrecedes(hash) { continue }
            index = i
            break
        }
        // hash type 2 (SHA-256, truncated), flags 0; v2 adds a constraint category.
        var entry = hash + Data([2, 0])
        if version == 2 { entry += Data([0, 0]) }
        body.insert(contentsOf: entry, at: body.startIndex + 24 + index * entrySize)
        withUnsafeBytes(of: UInt32(count + 1).littleEndian) {
            body.replaceSubrange(body.startIndex + 20..<body.startIndex + 24, with: $0)
        }
        return body
    }
}
