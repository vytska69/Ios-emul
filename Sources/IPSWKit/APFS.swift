import Foundation

/// Just enough APFS to add a volume to an existing container in place, and to grow the container
/// to the disk it is written to.
///
/// An IPSW's root filesystem image holds a container with one volume, System. A restore adds
/// Preboot, Data, xART and others, and launchd's first mount phase refuses to continue without
/// Preboot (it bind-mounts `/private/preboot/<boot manifest hash>/usr/standalone/firmware`).
/// `APFSContainer.addVolume` writes a new volume with a small directory tree so a direct install
/// has the volumes iOS looks up by role, without a restore and without a computer.
/// `APFSContainer.grow` extends the image's container (8 GB) over the whole emulated disk.
///
/// Writes go into the latest checkpoint in place: free blocks are taken from the space manager's
/// bitmap, the volume is registered in the container object map and superblock, and every touched
/// object gets a new Fletcher-64 checksum. Only flat (single-leaf) object maps are handled, which is
/// what newfs_apfs produces for the one-volume containers in IPSWs.
public final class APFSContainer {
    public enum Error: Swift.Error, CustomStringConvertible {
        case notAPFS
        case unsupported(String)
        case full

        public var description: String {
            switch self {
            case .notAPFS: return "No APFS container superblock found"
            case .unsupported(let s): return "Unsupported APFS layout: \(s)"
            case .full: return "The APFS container has no free blocks left"
            }
        }
    }

    /// Volume roles (`apfs_role`).
    public enum Role: UInt16 {
        case system = 0x0001, user = 0x0002, recovery = 0x0004, vm = 0x0008, preboot = 0x0010
        case installer = 0x0020, data = 0x0040, baseband = 0x0080, update = 0x00C0
        case xart = 0x0100, hardware = 0x0140
    }

    /// A directory tree to create in the new volume, as paths relative to its root.
    public struct Tree {
        public var directories: [String]
        /// Regular files by path; their parent directories are created as needed.
        public var files: [String: Data]
        /// Owner and permissions by path; anything not listed is root:wheel, 0755 or 0644.
        public var attributes: [String: Attributes]
        /// Regular files whose bytes are read one at a time while the volume is written (large
        /// copies that should not all be in memory at once).
        public var lazyFiles: [String: LazyFile] = [:]
        public init(directories: [String], files: [String: Data] = [:], attributes: [String: Attributes] = [:]) {
            self.directories = directories
            self.files = files
            self.attributes = attributes
        }
    }

    /// A file's size and how to read its bytes.
    public struct LazyFile {
        public let size: Int
        public let read: () throws -> Data
        public init(size: Int, read: @escaping () throws -> Data) {
            self.size = size
            self.read = read
        }
    }

    public struct Attributes: Equatable {
        public var uid: UInt32, gid: UInt32
        /// Permission bits only (e.g. 0o755); the file type is added from the entry.
        public var mode: UInt16
        public init(uid: UInt32, gid: UInt32, mode: UInt16) {
            self.uid = uid; self.gid = gid; self.mode = mode
        }
    }

    let handle: FileHandle
    let base: UInt64                     // byte offset of the container on the disk
    public private(set) var blockSize: UInt64 = 4096
    var superblock = Data()              // latest nx_superblock
    var superblockAddress: UInt64 = 0    // its block in the checkpoint descriptor area
    var xid: UInt64 = 0

    public init(handle: FileHandle, offset: UInt64) throws {
        self.handle = handle
        base = offset
        let block0 = try read(block: 0, count: 1, size: 4096)
        let r = ByteReader(block0)
        guard r.u32(at: 32) == 0x4253_584E else { throw Error.notAPFS }       // "NXSB"
        blockSize = UInt64(r.u32(at: 36))
        try findLatestSuperblock(block0)
    }

    // MARK: Block I/O

    func read(block: UInt64, count: Int = 1, size: UInt64? = nil) throws -> Data {
        let bs = size ?? blockSize
        try handle.seek(toOffset: base + block * bs)
        let n = Int(bs) * count
        guard let d = try handle.read(upToCount: n), d.count == n else {
            throw Error.unsupported("short read at block \(block)")
        }
        return d
    }

    func write(_ data: Data, block: UInt64) throws {
        try handle.seek(toOffset: base + block * blockSize)
        handle.write(data)
    }

    /// Fletcher-64 over everything after the checksum field, stored in its first 8 bytes.
    static func checksum(_ data: Data) -> UInt64 {
        var s1: UInt64 = 0, s2: UInt64 = 0
        let mod: UInt64 = 0xFFFF_FFFF
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            var i = 8
            while i + 4 <= buf.count {
                let w = UInt64(buf.loadUnaligned(fromByteOffset: i, as: UInt32.self).littleEndian)
                s1 = (s1 + w) % mod
                s2 = (s2 + s1) % mod
                i += 4
            }
        }
        let c1 = mod - ((s1 + s2) % mod)
        let c2 = mod - ((s1 + c1) % mod)
        return c2 << 32 | c1
    }

    static func seal(_ data: inout Data) {
        data.put64(0, at: 0)
        data.put64(checksum(data), at: 0)
    }

    static func valid(_ data: Data) -> Bool {
        ByteReader(data).u64(at: 0) == checksum(data)
    }

    // MARK: Checkpoint

    private func findLatestSuperblock(_ block0: Data) throws {
        let r = ByteReader(block0)
        let descBlocks = UInt64(r.u32(at: 104) & 0x7FFF_FFFF)
        let descBase = r.u64(at: 112)
        guard r.u32(at: 104) & 0x8000_0000 == 0 else {
            throw Error.unsupported("non-contiguous checkpoint descriptor area")
        }
        var best: (Data, UInt64)?
        for i in 0..<descBlocks {
            let d = try read(block: descBase + i)
            let dr = ByteReader(d)
            guard dr.u32(at: 24) & 0xFFFF == 0x0001, dr.u32(at: 32) == 0x4253_584E, Self.valid(d) else { continue }
            if best == nil || dr.u64(at: 16) > ByteReader(best!.0).u64(at: 16) { best = (d, descBase + i) }
        }
        guard let (sb, addr) = best else { throw Error.notAPFS }
        superblock = sb
        superblockAddress = addr
        xid = ByteReader(sb).u64(at: 16)
    }

    /// Ephemeral objects of the latest checkpoint: (type, oid, paddr, size in bytes).
    func checkpointMappings() throws -> [(type: UInt32, oid: UInt64, paddr: UInt64, size: UInt32)] {
        let r = ByteReader(superblock)
        let descBlocks = UInt64(r.u32(at: 104) & 0x7FFF_FFFF)
        let descBase = r.u64(at: 112)
        let index = UInt64(r.u32(at: 136)), length = UInt64(r.u32(at: 140))
        var out: [(UInt32, UInt64, UInt64, UInt32)] = []
        for i in 0..<max(length, 1) - 1 {
            let d = try read(block: descBase + (index + i) % descBlocks)
            let m = ByteReader(d)
            guard m.u32(at: 24) & 0xFFFF == 0x000C else { continue }              // checkpoint map
            for e in 0..<Int(m.u32(at: 36)) {
                let o = 40 + e * 40
                out.append((m.u32(at: o), m.u64(at: o + 24), m.u64(at: o + 32), m.u32(at: o + 8)))
            }
        }
        return out.map { (type: $0.0, oid: $0.1, paddr: $0.2, size: $0.3) }
    }

    // MARK: Space manager

    /// The space manager of the latest checkpoint: where it is, how many blocks it spans, its bytes.
    func readSpaceman() throws -> (paddr: UInt64, blocks: Int, size: Int, data: Data) {
        let spacemanOID = ByteReader(superblock).u64(at: 152)
        guard let sm = try checkpointMappings().first(where: { $0.oid == spacemanOID }) else {
            throw Error.unsupported("space manager not in checkpoint")
        }
        let blocks = Int((UInt64(sm.size) + blockSize - 1) / blockSize)
        return (sm.paddr, blocks, Int(sm.size), try read(block: sm.paddr, count: blocks))
    }

    /// The main device's chunk-info block addresses, listed in the space manager itself or, on a
    /// large container, in chunk-info address blocks it lists.
    func chunkInfoAddresses(_ spaceman: Data) throws -> [UInt64] {
        let s = ByteReader(spaceman)
        let cibCount = Int(s.u32(at: 48 + 16)), cabCount = Int(s.u32(at: 48 + 20))
        let addrOffset = Int(s.u32(at: 48 + 32))
        guard cabCount > 0 else { return (0..<cibCount).map { s.u64(at: addrOffset + $0 * 8) } }
        var out: [UInt64] = []
        for c in 0..<cabCount {
            let cab = ByteReader(try read(block: s.u64(at: addrOffset + c * 8)))
            out += (0..<Int(cab.u32(at: 36))).map { cab.u64(at: 40 + $0 * 8) }
        }
        guard out.count == cibCount else { throw Error.unsupported("chunk-info address blocks disagree") }
        return out
    }

    /// Takes `count` free blocks from the main device and marks them allocated.
    func allocate(_ count: Int) throws -> [UInt64] {
        guard count > 0 else { return [] }
        let sm = try readSpaceman()
        var spaceman = sm.data
        let s = ByteReader(spaceman)
        let blocksPerChunk = UInt64(s.u32(at: 36))

        var taken: [UInt64] = []
        for cibAddr in try chunkInfoAddresses(spaceman) where taken.count < count {
            var cib = try read(block: cibAddr)
            let cr = ByteReader(cib)
            var cibDirty = false
            for i in 0..<Int(cr.u32(at: 36)) where taken.count < count {
                let o = 40 + i * 32
                let chunkStart = cr.u64(at: o + 8)
                let chunkBlocks = UInt64(cr.u32(at: o + 16))
                let free = cr.u32(at: o + 20)
                let bitmapAddr = cr.u64(at: o + 24)
                guard free > 0, bitmapAddr != 0 else { continue }   // a chunk without bitmap is never written
                var bitmap = try read(block: bitmapAddr)
                var got: UInt32 = 0
                for b in 0..<min(chunkBlocks, blocksPerChunk) where taken.count < count {
                    let byte = Int(b / 8), bit = UInt8(1 << (b % 8))
                    guard bitmap[byte] & bit == 0 else { continue }
                    bitmap[byte] |= bit
                    taken.append(chunkStart + b)
                    got += 1
                }
                guard got > 0 else { continue }
                try write(bitmap, block: bitmapAddr)
                cib.put32(free - got, at: o + 20)
                cib.put64(xid, at: o)
                cibDirty = true
            }
            if cibDirty {
                Self.seal(&cib)
                try write(cib, block: cibAddr)
            }
        }
        guard taken.count == count else { throw Error.full }
        spaceman.put64(s.u64(at: 48 + 24) - UInt64(count), at: 48 + 24)   // sm_dev[main].sm_free_count
        Self.seal(&spaceman)
        try write(spaceman, block: sm.paddr)
        return taken
    }

    /// Grows the container to `blocks` blocks of the partition it sits in, so iOS sees the whole
    /// disk instead of the root filesystem image's size (8 GB for iOS 14). Returns the blocks added
    /// (0 if the container is already that large).
    ///
    /// The space manager keeps its chunk-info blocks and chunk bitmaps in the internal pool, whose
    /// size APFS ties to the container's: 3 blocks per chunk and per chunk-info block, as
    /// newfs_apfs lays it out (183 blocks for the image's 60 chunks, 777 for 32 GiB). The pool
    /// moves to the start of the new space with that size, its blocks copied and every address
    /// into it translated. The new chunks are free and have no bitmap, except the one holding
    /// the pool; the image's old pool blocks become free.
    @discardableResult
    public func grow(toBlocks blocks: UInt64) throws -> UInt64 {
        let oldBlocks = ByteReader(superblock).u64(at: 40)                       // nx_block_count
        guard blocks > oldBlocks else { return 0 }
        let sm = try readSpaceman()
        var spaceman = sm.data
        let s = ByteReader(sm.data)
        let bpc = UInt64(s.u32(at: 36)), chunksPerCIB = Int(s.u32(at: 40))
        guard bpc == blockSize * 8, chunksPerCIB > 0 else { throw Error.unsupported("space manager geometry") }
        guard s.u64(at: 48) == oldBlocks, s.u32(at: 48 + 20) == 0, s.u64(at: 96) == 0 else {
            throw Error.unsupported("space manager layout")
        }
        guard s.u32(at: 160) == 1 else { throw Error.unsupported("internal pool bitmap size") }
        let oldCIBs = try chunkInfoAddresses(sm.data)
        let oldChunks = Int(s.u64(at: 48 + 8))
        guard let lastCIB = oldCIBs.last,
              oldChunks == (oldCIBs.count - 1) * chunksPerCIB + Int(ByteReader(try read(block: lastCIB)).u32(at: 36)) else {
            throw Error.unsupported("unexpected chunk-info layout")
        }
        let newChunks = Int((blocks + bpc - 1) / bpc)
        let newCIBCount = (newChunks + chunksPerCIB - 1) / chunksPerCIB

        // The internal pool: where it is and where it goes.
        let oldPoolBase = s.u64(at: 176), oldPoolSize = s.u64(at: 152)
        let poolSize = UInt64(3 * (newChunks + newCIBCount))
        let poolChunk = Int((oldBlocks + bpc - 1) / bpc)                          // first chunk wholly new
        let poolBase = UInt64(poolChunk) * bpc
        guard poolSize >= oldPoolSize, poolBase + poolSize <= blocks else { throw Error.unsupported("internal pool does not fit") }
        func moved(_ a: UInt64) -> UInt64 {
            (oldPoolBase..<oldPoolBase + oldPoolSize).contains(a) ? a - oldPoolBase + poolBase : a
        }

        // The pool's bitmap (one block, the current one of its ring) marks which pool blocks
        // are used; blocks past the old pool start free.
        let ipBitmapAddr = s.u64(at: 168) + UInt64(ByteReader(sm.data).u16(at: Int(s.u32(at: 328))))
        var ipBitmap = try read(block: ipBitmapAddr)
        for b in oldPoolSize..<poolSize { ipBitmap[Int(b / 8)] &= ~UInt8(1 << (b % 8)) }
        func takePoolBlock() throws -> UInt64 {
            for b in 0..<poolSize where ipBitmap[Int(b / 8)] & UInt8(1 << (b % 8)) == 0 {
                ipBitmap[Int(b / 8)] |= UInt8(1 << (b % 8))
                return poolBase + b
            }
            throw Error.full
        }

        // Copy the pool; chunk-info blocks are physical objects named by their address.
        for b in 0..<oldPoolSize {
            try write(try read(block: oldPoolBase + b), block: poolBase + b)
        }
        var cibAddrs = oldCIBs.map(moved)
        var cibs = try cibAddrs.map { try read(block: $0) }
        for i in cibs.indices {
            cibs[i].put64(cibAddrs[i], at: 8)
            for c in 0..<Int(ByteReader(cibs[i]).u32(at: 36)) {
                let o = 40 + c * 32
                cibs[i].put64(moved(ByteReader(cibs[i]).u64(at: o + 24)), at: o + 24)
            }
        }
        let template = cibs[0]

        // Chunk info: find, update, append.
        func chunkInfo(_ chunk: Int) -> (cib: Int, offset: Int) { (chunk / chunksPerCIB, 40 + (chunk % chunksPerCIB) * 32) }
        var freeChange: Int64 = 0                                                 // from marking blocks
        func markMain(_ range: Range<UInt64>, used: Bool) throws {
            var b = range.lowerBound
            while b < range.upperBound {
                let chunk = Int(b / bpc), end = min(range.upperBound, UInt64(chunk + 1) * bpc)
                let (ci, o) = chunkInfo(chunk)
                let r = ByteReader(cibs[ci])
                var bitmapAddr = r.u64(at: o + 24)
                var bitmap = bitmapAddr == 0 ? Data(count: Int(blockSize)) : try read(block: bitmapAddr)
                if bitmapAddr == 0 {
                    bitmapAddr = try takePoolBlock()
                    cibs[ci].put64(bitmapAddr, at: o + 24)
                }
                var free = r.u32(at: o + 20)
                for x in (b - UInt64(chunk) * bpc)..<(end - UInt64(chunk) * bpc) {
                    let byte = Int(x / 8), bit = UInt8(1 << (x % 8))
                    if used, bitmap[byte] & bit == 0 { bitmap[byte] |= bit; free -= 1; freeChange -= 1 }
                    if !used, bitmap[byte] & bit != 0 { bitmap[byte] &= ~bit; free += 1; freeChange += 1 }
                }
                try write(bitmap, block: bitmapAddr)
                cibs[ci].put32(free, at: o + 20)
                cibs[ci].put64(xid, at: o)
                b = end
            }
        }

        // A last chunk that ended early (the image's size) grows to a full chunk.
        do {
            let (ci, o) = chunkInfo(oldChunks - 1)
            let r = ByteReader(cibs[ci])
            let start = r.u64(at: o + 8), count = UInt64(r.u32(at: o + 16))
            let full = min(bpc, blocks - start)
            if full > count {
                let bitmapAddr = r.u64(at: o + 24)
                if bitmapAddr != 0 {
                    var bitmap = try read(block: bitmapAddr)
                    for b in count..<full { bitmap[Int(b / 8)] &= ~UInt8(1 << (b % 8)) }
                    try write(bitmap, block: bitmapAddr)
                }
                cibs[ci].put32(UInt32(full), at: o + 16)
                cibs[ci].put32(r.u32(at: o + 20) + UInt32(full - count), at: o + 20)
                cibs[ci].put64(xid, at: o)
            }
        }
        // New chunks, free and without bitmaps, in the last chunk-info block and new ones.
        for chunk in oldChunks..<newChunks {
            let (ci, o) = chunkInfo(chunk)
            if ci == cibs.count {
                let addr = try takePoolBlock()
                var cib = template
                cib.replaceSubrange(32..<Int(blockSize), with: Data(count: Int(blockSize) - 32))
                cib.put64(addr, at: 8); cib.put64(xid, at: 16)
                cib.put32(UInt32(ci), at: 32)                                     // cib_index
                cibs.append(cib); cibAddrs.append(addr)
            }
            let start = UInt64(chunk) * bpc, count = UInt32(min(bpc, blocks - start))
            var info = Data(count: 32)
            info.put64(xid, at: 0); info.put64(start, at: 8)
            info.put32(count, at: 16); info.put32(count, at: 20)
            cibs[ci].replaceSubrange(o..<(o + 32), with: info)
            cibs[ci].put32(UInt32(chunk % chunksPerCIB + 1), at: 36)
        }
        guard cibs.count == newCIBCount else { throw Error.unsupported("chunk-info count") }

        // The new pool's blocks are in use, the old pool's free.
        try markMain(poolBase..<poolBase + poolSize, used: true)
        try markMain(oldPoolBase..<oldPoolBase + oldPoolSize, used: false)
        for (cib, addr) in zip(cibs, cibAddrs) {
            var cib = cib
            Self.seal(&cib)
            try write(cib, block: addr)
        }
        try write(ipBitmap, block: ipBitmapAddr)

        // The internal pool's free queue lists pool blocks waiting to be freed: translate them.
        let ipQueue = s.u64(at: 208)
        if s.u64(at: 200) > 0, ipQueue != 0 {
            let paddr = try checkpointMappings().first(where: { $0.oid == ipQueue })?.paddr ?? ipQueue
            var node = try read(block: paddr)
            let n = ByteReader(node)
            guard n.u16(at: 32) & 0x3 == 0x3 else { throw Error.unsupported("multi-level free queue") }
            let tocOff = 56 + Int(n.u16(at: 40)), keyStart = tocOff + Int(n.u16(at: 42))
            let fixed = n.u16(at: 32) & 0x4 != 0
            for i in 0..<Int(n.u32(at: 36)) {
                let k = keyStart + Int(n.u16(at: tocOff + i * (fixed ? 4 : 8)))
                node.put64(moved(n.u64(at: k + 8)), at: k + 8)
            }
            Self.seal(&node)
            try write(node, block: paddr)
        }

        // The space manager: chunk-info addresses (shifting the tier-2 address array up as a
        // larger container lays it out), counts and the pool.
        let addrOffset = Int(s.u32(at: 48 + 32))
        let tier2Offset = Int(s.u32(at: 96 + 32))
        let needed = addrOffset + cibs.count * 8
        if tier2Offset > addrOffset, needed > tier2Offset {
            guard needed + 8 <= sm.size else { throw Error.unsupported("no room for chunk-info addresses") }
            spaceman.put32(UInt32(needed), at: 96 + 32)
        }
        guard needed <= sm.size else { throw Error.unsupported("no room for chunk-info addresses") }
        for (c, addr) in cibAddrs.enumerated() { spaceman.put64(addr, at: addrOffset + c * 8) }
        let added = blocks - oldBlocks
        spaceman.put64(blocks, at: 48)                                            // sm_dev[main].sm_block_count
        spaceman.put64(UInt64(newChunks), at: 48 + 8)
        spaceman.put32(UInt32(cibs.count), at: 48 + 16)
        spaceman.put64(UInt64(Int64(s.u64(at: 48 + 24) + added) + freeChange), at: 48 + 24)   // sm_free_count
        spaceman.put64(poolSize, at: 152)                                         // sm_ip_block_count
        spaceman.put64(poolBase, at: 176)                                         // sm_ip_base
        Self.seal(&spaceman)
        try write(spaceman, block: sm.paddr)

        superblock.put64(blocks, at: 40)
        Self.seal(&superblock)
        try write(superblock, block: superblockAddress)
        try write(superblock, block: 0)
        return added
    }

    // MARK: Object map

    /// Adds a (virtual oid, xid) → paddr mapping to a flat object map.
    func addMapping(omapAddress: UInt64, oid: UInt64, paddr: UInt64) throws {
        let omap = try read(block: omapAddress)
        let treeAddr = ByteReader(omap).u64(at: 48)
        var node = try read(block: treeAddr)
        let n = ByteReader(node)
        guard n.u16(at: 32) & 0x0007 == 0x0007 else { throw Error.unsupported("multi-level object map") }
        var entries: [(key: Data, value: Data)] = try FixedNode.entries(node, blockSize: blockSize)
        var key = Data(); key.appendLE64(oid); key.appendLE64(xid)
        var value = Data(); value.appendLE32(0); value.appendLE32(UInt32(blockSize)); value.appendLE64(paddr)
        entries.append((key, value))
        entries.sort { ByteReader($0.key).u64(at: 0) < ByteReader($1.key).u64(at: 0) }
        node = try FixedNode.build(from: node, entries: entries, blockSize: blockSize)
        Self.seal(&node)
        try write(node, block: treeAddr)
    }

    /// Physical address of the newest mapping for `oid` in a physical object map B-tree.
    func omapLookup(tree: UInt64, oid: UInt64) throws -> UInt64 {
        var addr = tree
        for _ in 0..<16 {
            let node = try read(block: addr)
            let n = ByteReader(node)
            let leaf = n.u16(at: 32) & 0x2 != 0
            let entries = try FixedNode.entries(node, blockSize: blockSize)
            if leaf {
                guard let hit = entries.filter({ ByteReader($0.key).u64(at: 0) == oid })
                    .max(by: { ByteReader($0.key).u64(at: 8) < ByteReader($1.key).u64(at: 8) }) else {
                    throw Error.unsupported("oid \(oid) not in object map")
                }
                return ByteReader(hit.value).u64(at: 8)
            }
            // Index node: descend into the last child whose first key is not past `oid`.
            guard let child = entries.last(where: { ByteReader($0.key).u64(at: 0) <= oid }) else {
                throw Error.unsupported("oid \(oid) not in object map")
            }
            addr = ByteReader(child.value).u64(at: 0)
        }
        throw Error.unsupported("object map deeper than 16 levels")
    }

    // MARK: Volumes

    public var volumeOIDs: [UInt64] {
        let r = ByteReader(superblock)
        return (0..<Int(r.u32(at: 180))).map { r.u64(at: 184 + $0 * 8) }.filter { $0 != 0 }
    }

    /// Reads the superblock of a volume through the container object map.
    func volumeSuperblock(_ oid: UInt64) throws -> Data {
        let omap = try read(block: ByteReader(superblock).u64(at: 160))
        return try read(block: omapLookup(tree: ByteReader(omap).u64(at: 48), oid: oid))
    }

    /// Roles of the volumes already in the container.
    public func roles() throws -> [UInt16] {
        try volumeOIDs.map { ByteReader(try volumeSuperblock($0)).u16(at: 964) }
    }

    /// Human-readable dump of every volume: superblock fields, object maps and the records of a
    /// single-leaf file-system tree. Used to compare volumes written here with ones made by Apple.
    public func dump() throws -> [String] {
        func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
        var out: [String] = []
        for oid in volumeOIDs {
            let sb = try volumeSuperblock(oid)
            let r = ByteReader(sb)
            let name = String(decoding: sb.slice(704, 256).prefix { $0 != 0 }, as: UTF8.self)
            out.append("volume \(name) oid \(oid) role 0x\(String(r.u16(at: 964), radix: 16))")
            out.append("  sb[32..320] " + hex(sb.slice(32, 288)))
            out.append("  sb[960..1056] " + hex(sb.slice(960, 96)))
            let omap = try read(block: r.u64(at: 128))
            out.append("  omap_phys[32..88] " + hex(omap.slice(32, 56)))
            let omapTree = try read(block: ByteReader(omap).u64(at: 48))
            out.append("  omap tree hdr " + hex(omapTree.slice(24, 32)) + " info " + hex(omapTree.slice(Int(blockSize) - 40, 40)))
            let root = try read(block: omapLookup(tree: ByteReader(omap).u64(at: 48), oid: r.u64(at: 136)))
            let n = ByteReader(root)
            out.append("  fs root hdr " + hex(root.slice(8, 48)) + " info " + hex(root.slice(Int(blockSize) - 40, 40)))
            guard n.u16(at: 32) & 0x2 != 0 else { out.append("  (fs root is an index node)"); continue }
            let tocOff = 56 + Int(n.u16(at: 40)), keyStart = tocOff + Int(n.u16(at: 42))
            let valEnd = Int(blockSize) - (n.u16(at: 32) & 0x1 != 0 ? 40 : 0)
            for i in 0..<Int(n.u32(at: 36)) {
                let t = tocOff + i * 8
                let k = root.slice(keyStart + Int(n.u16(at: t)), Int(n.u16(at: t + 2)))
                let vLen = Int(n.u16(at: t + 6))
                let v = vLen == 0 ? Data() : root.slice(valEnd - Int(n.u16(at: t + 4)), vLen)
                out.append("  rec k=\(hex(k)) v=\(hex(v))")
            }
        }
        return out
    }

    /// Adds an unencrypted volume with `role`, `name` and the directories in `tree`.
    /// The new volume copies the format flags of the container's first volume.
    public func addVolume(name: String, role: Role, tree: Tree) throws {
        guard try !roles().contains(role.rawValue) else { return }
        // newfs_apfs sizes nx_max_file_systems as one volume per 512 MiB, so small containers
        // have no spare slot; the superblock has room for 100, and the limit is only advisory.
        var maxVolumes = Int(ByteReader(superblock).u32(at: 180))
        if !(0..<maxVolumes).contains(where: { ByteReader(superblock).u64(at: 184 + $0 * 8) == 0 }), maxVolumes < 100 {
            maxVolumes += 1
            superblock.put32(UInt32(maxVolumes), at: 180)
        }
        let r = ByteReader(superblock)
        guard let slot = (0..<maxVolumes).first(where: { r.u64(at: 184 + $0 * 8) == 0 }),
              let templateOID = volumeOIDs.first else { throw Error.unsupported("no free volume slot") }
        let template = try volumeSuperblock(templateOID)

        let bs = Int(blockSize)
        let filePaths = Set(tree.files.keys).union(tree.lazyFiles.keys).sorted()
        func size(_ path: String) -> Int { tree.files[path]?.count ?? tree.lazyFiles[path]!.size }
        let dataBlocks = filePaths.reduce(0) { $0 + (size($1) + bs - 1) / bs }
        let infoAt = bs - FixedNode.infoSize
        let now = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)

        // Format details (B-tree flags, TOC sizes, object map flags) are copied from structures
        // Apple's tools wrote: the template volume's trees and the container's object map tree.
        let tpl = ByteReader(template)
        let tplOmap = try read(block: tpl.u64(at: 128))
        let tplFSRoot = try read(block: omapLookup(tree: ByteReader(tplOmap).u64(at: 48), oid: tpl.u64(at: 136)))
        let tplExtentRef = try read(block: tpl.u64(at: 144))
        let tplSnapMeta = try read(block: tpl.u64(at: 152))
        let containerOmap = try read(block: r.u64(at: 160))
        let omapModel = try read(block: ByteReader(containerOmap).u64(at: 48))
        let fsFlags = ByteReader(tplFSRoot).u32(at: infoAt)
        let extentFlags = ByteReader(tplExtentRef).u32(at: infoAt)
        let omapFlags = ByteReader(omapModel).u32(at: infoAt)

        let templateFlags = tpl.u64(at: 56)
        let caseInsensitive = templateFlags & 0x1 != 0
        let hashedNames = caseInsensitive || templateFlags & 0x8 != 0

        // The file-system records depend on where file data lands, and the trees' shapes only on
        // the records' sizes. Lay out the file data first, then size the trees, then place them.
        let dataAddrs = try allocate(dataBlocks)
        var files: [FSTree.File] = []
        var dataStart = 0
        for path in filePaths {
            let data = try tree.files[path] ?? tree.lazyFiles[path]!.read()
            guard data.count == size(path) else { throw Error.unsupported("\(path): \(data.count) bytes, expected \(size(path))") }
            let count = (data.count + bs - 1) / bs
            let mine = dataAddrs[dataStart..<dataStart + count]
            dataStart += count
            // Each file as runs of consecutive blocks (the allocator may hand out gaps).
            var runs: [(logical: UInt64, paddr: UInt64, blocks: UInt64)] = []
            for (i, b) in mine.enumerated() {
                if let last = runs.last, last.paddr + last.blocks == b {
                    runs[runs.count - 1].blocks += 1
                } else {
                    runs.append((UInt64(i) * blockSize, b, 1))
                }
            }
            for run in runs {
                let from = Int(run.logical)
                var chunk = data.slice(from, min(Int(run.blocks) * bs, data.count - from))
                chunk.append(Data(count: Int(run.blocks) * bs - chunk.count))
                try write(chunk, block: run.paddr)
            }
            files.append(FSTree.File(path: path, size: UInt64(data.count), runs: runs))
        }
        let fs = FSTree(directories: tree.directories, files: files, attributes: tree.attributes, blockSize: blockSize,
                        hashedNames: hashedNames, caseInsensitive: caseInsensitive, time: now)

        let fsPlan = BTree.plan(fs.records, blockSize: bs, fixed: nil, aligned: fsFlags & 0x40 == 0)
        let extentPlan = BTree.plan(fs.extentRefs, blockSize: bs, fixed: nil, aligned: extentFlags & 0x40 == 0)
        let fsNodes = fsPlan.reduce(0) { $0 + $1.count }, extentNodes = extentPlan.reduce(0) { $0 + $1.count }
        // The volume object map maps one virtual oid per file-system tree node.
        let omapSlots: [BTree.Record] = (0..<fsNodes).map { _ in (key: Data(count: 16), value: Data(count: 16)) }
        let omapPlan = BTree.plan(omapSlots, blockSize: bs, fixed: (16, 16), aligned: false)
        let omapNodes = omapPlan.reduce(0) { $0 + $1.count }

        // Blocks: volume superblock, volume omap, its tree, fs tree, extent-ref tree, snapshot tree.
        var meta = try allocate(3 + omapNodes + fsNodes + extentNodes)
        let sbAddr = meta.removeFirst(), omapAddr = meta.removeFirst(), snapAddr = meta.removeFirst()
        let omapTreeAddrs = Array(meta.prefix(omapNodes)); meta.removeFirst(omapNodes)
        let fsTreeAddrs = Array(meta.prefix(fsNodes)); meta.removeFirst(fsNodes)
        let extentAddrs = Array(meta.prefix(extentNodes))
        let ownedBlocks = UInt64(2 + omapNodes + fsNodes + extentNodes + dataBlocks)   // all but the superblock

        // Virtual oids come from the container's counter: the volume superblock first, then the
        // file-system tree nodes (root last, as BTree numbers them).
        let volumeOID = r.u64(at: 88)                  // nx_next_oid
        let fsOIDs = (0..<UInt64(fsNodes)).map { volumeOID + 1 + $0 }
        let fsTreeOID = fsOIDs.last!

        for (node, addr) in zip(BTree.serialize(fsPlan, ids: fsOIDs, blockSize: bs, xid: xid, virtual: true,
                                                subtype: 0x0E, flags: fsFlags, fixed: nil), fsTreeAddrs) {
            var node = node
            Self.seal(&node)
            try write(node, block: addr)
        }
        for (node, addr) in zip(BTree.serialize(extentPlan, ids: extentAddrs, blockSize: bs, xid: xid, virtual: false,
                                                subtype: 0x0F, flags: extentFlags, fixed: nil), extentAddrs) {
            var node = node
            Self.seal(&node)
            try write(node, block: addr)
        }
        var snapNode = VariableNode.build(records: [], blockSize: blockSize,
                                          header: (oid: snapAddr, xid: xid, type: 0x4000_0002, subtype: 0x10),
                                          info: (flags: ByteReader(tplSnapMeta).u32(at: infoAt), keyCount: 0))
        Self.seal(&snapNode)
        try write(snapNode, block: snapAddr)

        // Volume object map: each fs tree node's oid → its block. A single leaf is laid out like
        // the container's object map tree (whose TOC newfs_apfs sizes for the whole node).
        var mappings: [BTree.Record] = []
        for (oid, addr) in zip(fsOIDs, fsTreeAddrs) {
            var key = Data.le64(oid)
            key.appendLE64(xid)
            var value = Data.le32(0)                                         // flags, size, paddr
            value.appendLE32(UInt32(blockSize))
            value.appendLE64(addr)
            mappings.append((key: key, value: value))
        }
        if omapNodes == 1 {
            var model = omapModel
            model.putHeader(oid: omapTreeAddrs[0], xid: xid, type: 0x4000_0002, subtype: 0x0B)
            model.put64(1, at: infoAt + 32)                                  // bt_node_count
            var omapNode = try FixedNode.build(from: model, entries: mappings, blockSize: blockSize)
            Self.seal(&omapNode)
            try write(omapNode, block: omapTreeAddrs[0])
        } else {
            let plan = BTree.plan(mappings, blockSize: bs, fixed: (16, 16), aligned: false)
            for (node, addr) in zip(BTree.serialize(plan, ids: omapTreeAddrs, blockSize: bs, xid: xid, virtual: false,
                                                    subtype: 0x0B, flags: omapFlags, fixed: (16, 16)), omapTreeAddrs) {
                var node = node
                Self.seal(&node)
                try write(node, block: addr)
            }
        }

        var omap = Data(count: Int(blockSize))
        omap.putHeader(oid: omapAddr, xid: xid, type: 0x4000_000B, subtype: 0)
        omap.put32(ByteReader(tplOmap).u32(at: 32), at: 32)                // om_flags
        omap.put32(ByteReader(tplOmap).u32(at: 40), at: 40)                // om_tree_type
        omap.put32(ByteReader(tplOmap).u32(at: 44), at: 44)                // om_snapshot_tree_type
        omap.put64(omapTreeAddrs.last!, at: 48)
        Self.seal(&omap)
        try write(omap, block: omapAddr)

        // Volume superblock, based on the template's format fields.
        var sb = Data(count: Int(blockSize))
        sb.replaceSubrange(32..<64, with: template[template.startIndex + 32..<template.startIndex + 64])
        sb.putHeader(oid: volumeOID, xid: xid, type: 0x0000_000D, subtype: 0)
        sb.put32(UInt32(slot), at: 36)                                   // apfs_fs_index
        sb.put64(ByteReader(template).u64(at: 40) & ~UInt64(0x10), at: 40)  // no volume-group inode space
        sb.put64(0, at: 48)
        sb.put64(templateFlags & 0x9, at: 56)                            // case/normalization only
        sb.put64(now, at: 64)
        sb.put64(ownedBlocks, at: 88)                                    // fs_alloc_count (the superblock is not counted)
        sb.replaceSubrange(96..<116, with: template[template.startIndex + 96..<template.startIndex + 116])
        sb.put32(0x0000_0002, at: 116)                                   // root tree: virtual
        sb.put32(0x4000_0002, at: 120)
        sb.put32(0x4000_0002, at: 124)
        sb.put64(omapAddr, at: 128)
        sb.put64(fsTreeOID, at: 136)
        sb.put64(extentAddrs.last!, at: 144)
        sb.put64(snapAddr, at: 152)
        sb.put64(fs.nextObjectID, at: 176)
        sb.put64(UInt64(files.count), at: 184)                           // num_files
        sb.put64(UInt64(fs.directoryCount), at: 192)
        sb.put64(ownedBlocks, at: 224)                                   // total_blocks_alloced
        var uuid = UUID().uuid
        Swift.withUnsafeBytes(of: &uuid) { sb.replaceSubrange(240..<256, with: $0) }
        sb.put64(now, at: 256)
        sb.put64(0x1, at: 264)                                           // APFS_FS_UNENCRYPTED
        let by = Data("ios-emul".utf8)
        sb.replaceSubrange(272..<(272 + by.count), with: by)
        sb.put64(now, at: 304); sb.put64(xid, at: 312)
        let vname = Data(name.utf8.prefix(255))
        sb.replaceSubrange(704..<(704 + vname.count), with: vname)
        sb.put32(3, at: 960)                                             // next_doc_id (MIN_DOC_ID)
        sb.put16(role.rawValue, at: 964)
        Self.seal(&sb)
        try write(sb, block: sbAddr)

        try addMapping(omapAddress: r.u64(at: 160), oid: volumeOID, paddr: sbAddr)

        // Register the volume in the container superblock (latest checkpoint copy and block 0).
        superblock.put64(fsTreeOID + 1, at: 88)
        superblock.put64(volumeOID, at: 184 + slot * 8)
        Self.seal(&superblock)
        try write(superblock, block: superblockAddress)
        try write(superblock, block: 0)
    }
}

// MARK: - B-tree nodes

/// Fixed-size key/value B-tree leaves (object maps: 16-byte keys and values).
enum FixedNode {
    static let infoSize = 40

    static func empty(blockSize: UInt64, oid: UInt64, xid: UInt64) -> Data {
        var d = Data(count: Int(blockSize))
        d.putHeader(oid: oid, xid: xid, type: 0x4000_0002, subtype: 0x0B)
        d.put16(0x0007, at: 32)                                  // root | leaf | fixed
        // btree_info_t: BTREE_UINT64_KEYS | BTREE_SEQUENTIAL_INSERT | BTREE_PHYSICAL
        let i = Int(blockSize) - infoSize
        d.put32(0x13, at: i); d.put32(UInt32(blockSize), at: i + 4)
        d.put32(16, at: i + 8); d.put32(16, at: i + 12)
        d.put32(16, at: i + 16); d.put32(16, at: i + 20)
        d.put64(0, at: i + 24); d.put64(1, at: i + 32)
        return d
    }

    static func entries(_ node: Data, blockSize: UInt64) throws -> [(key: Data, value: Data)] {
        let n = ByteReader(node)
        let count = Int(n.u32(at: 36))
        let tocOff = 56 + Int(n.u16(at: 40)), tocLen = Int(n.u16(at: 42))
        let keyStart = tocOff + tocLen
        let valEnd = Int(blockSize) - (n.u16(at: 32) & 0x1 != 0 ? infoSize : 0)
        return (0..<count).map { i in
            let k = keyStart + Int(n.u16(at: tocOff + i * 4))
            let v = valEnd - Int(n.u16(at: tocOff + i * 4 + 2))
            return (node.slice(k, 16), node.slice(v, min(16, valEnd - v)))   // index values are 8 bytes
        }
    }

    /// Rewrites a leaf with `entries` (sorted), keeping its header and btree_info.
    static func build(from node: Data, entries: [(key: Data, value: Data)], blockSize: UInt64) throws -> Data {
        var d = node
        let bs = Int(blockSize)
        let valEnd = bs - infoSize
        let oldTocLen = Int(ByteReader(node).u16(at: 42))
        let tocLen = max(oldTocLen, ((entries.count * 4 + 63) / 64) * 64)
        let keyStart = 56 + tocLen
        guard keyStart + entries.count * 16 <= valEnd - entries.count * 16 else {
            throw APFSContainer.Error.unsupported("object map leaf is full")
        }
        d.replaceSubrange(56..<valEnd, with: Data(count: valEnd - 56))
        d.put32(UInt32(entries.count), at: 36)
        d.put16(0, at: 40); d.put16(UInt16(tocLen), at: 42)
        for (i, e) in entries.enumerated() {
            d.put16(UInt16(i * 16), at: 56 + i * 4)
            d.put16(UInt16((i + 1) * 16), at: 56 + i * 4 + 2)
            d.replaceSubrange((keyStart + i * 16)..<(keyStart + i * 16 + 16), with: e.key)
            let v = valEnd - (i + 1) * 16
            d.replaceSubrange(v..<(v + 16), with: e.value)
        }
        let used = entries.count * 16
        d.put16(UInt16(used), at: 44)                                  // free space: after the keys
        d.put16(UInt16(valEnd - keyStart - 2 * used), at: 46)
        d.put16(0xFFFF, at: 48); d.put16(0, at: 50)                    // empty key free list
        d.put16(0xFFFF, at: 52); d.put16(0, at: 54)                    // empty value free list
        d.put64(UInt64(entries.count), at: bs - infoSize + 24)          // bt_key_count
        return d
    }
}

/// Multi-level B-trees written bottom-up from sorted records.
///
/// `plan` packs the records into leaves and adds index levels until one root remains; nodes are
/// numbered leaves first, level by level, so the root is last. `serialize` writes them with the
/// ids (virtual oids or block addresses) the caller assigned in that order.
enum BTree {
    typealias Record = (key: Data, value: Data)
    /// Levels from the leaves up; each node lists its records (leaves) or children's first keys
    /// (index nodes, whose values are filled in by `serialize`).
    typealias Plan = [[[Record]]]

    static func plan(_ records: [Record], blockSize: Int, fixed: (key: Int, value: Int)?, aligned: Bool) -> Plan {
        var levels: Plan = []
        var current = records
        var leaf = true
        while true {
            var nodes: [[Record]] = []
            var node: [Record] = []
            for rec in current {
                if !node.isEmpty, !fits(node + [rec], blockSize: blockSize, root: false, leaf: leaf, fixed: fixed, aligned: aligned) {
                    nodes.append(node)
                    node = []
                }
                node.append(rec)
            }
            nodes.append(node)
            // A lone node becomes the root, which also holds the 40-byte btree_info.
            if nodes.count == 1, !fits(nodes[0], blockSize: blockSize, root: true, leaf: leaf, fixed: fixed, aligned: aligned) {
                let half = nodes[0].count / 2
                nodes = [Array(nodes[0][..<half]), Array(nodes[0][half...])]
            }
            levels.append(nodes)
            if nodes.count == 1 { return levels }
            current = nodes.map { (key: $0[0].key, value: Data(count: 8)) }
            leaf = false
        }
    }

    static func serialize(_ plan: Plan, ids: [UInt64], blockSize: Int, xid: UInt64, virtual: Bool,
                          subtype: UInt32, flags: UInt32, fixed: (key: Int, value: Int)?) -> [Data] {
        let aligned = flags & 0x40 == 0
        let leafRecords = plan[0].reduce(0) { $0 + $1.count }
        let nodeCount = plan.reduce(0) { $0 + $1.count }
        var longestKey = 0, longestValue = 0
        for node in plan[0] { for r in node { longestKey = max(longestKey, r.key.count); longestValue = max(longestValue, r.value.count) } }
        var out: [Data] = []
        var first = 0                                   // id index of this level's first node
        for (level, nodes) in plan.enumerated() {
            let childFirst = first - (level > 0 ? plan[level - 1].count : 0)
            for (i, nodeRecords) in nodes.enumerated() {
                var records = nodeRecords
                let id = ids[first + i]
                let root = level == plan.count - 1
                if level > 0 {
                    let before = nodes[..<i].reduce(0) { $0 + $1.count }
                    for j in records.indices { records[j].value = Data.le64(ids[childFirst + before + j]) }
                }
                if root, level == 0, fixed == nil {
                    out.append(VariableNode.build(records: records, blockSize: UInt64(blockSize),
                                                  header: (oid: id, xid: xid, type: (virtual ? 0 : 0x4000_0000) | 2, subtype: subtype),
                                                  info: (flags: flags, keyCount: UInt64(leafRecords))))
                    continue
                }
                var d = Data(count: blockSize)
                d.putHeader(oid: id, xid: xid, type: (virtual ? 0 : 0x4000_0000) | (root ? 2 : 3), subtype: subtype)
                d.put16((root ? 1 : 0) | (level == 0 ? 2 : 0) | (fixed != nil ? 4 : 0), at: 32)
                d.put16(UInt16(level), at: 34)
                d.put32(UInt32(records.count), at: 36)
                let end = blockSize - (root ? FixedNode.infoSize : 0)
                let toc = tocLength(records.count, blockSize: blockSize, root: root, leaf: level == 0, fixed: fixed)
                let keyStart = 56 + toc
                d.put16(0, at: 40); d.put16(UInt16(toc), at: 42)
                var k = 0, v = 0
                for (j, rec) in records.enumerated() {
                    if fixed != nil {
                        d.put16(UInt16(k), at: 56 + j * 4)
                        d.replaceSubrange((keyStart + k)..<(keyStart + k + rec.key.count), with: rec.key)
                        k += rec.key.count
                        v += rec.value.count
                        d.put16(UInt16(v), at: 56 + j * 4 + 2)
                    } else {
                        d.put16(UInt16(k), at: 56 + j * 8); d.put16(UInt16(rec.key.count), at: 56 + j * 8 + 2)
                        d.replaceSubrange((keyStart + k)..<(keyStart + k + rec.key.count), with: rec.key)
                        k += aligned ? (rec.key.count + 7) & ~7 : rec.key.count
                        v += aligned ? (rec.value.count + 7) & ~7 : rec.value.count
                        d.put16(UInt16(v), at: 56 + j * 8 + 4); d.put16(UInt16(rec.value.count), at: 56 + j * 8 + 6)
                    }
                    d.replaceSubrange((end - v)..<(end - v + rec.value.count), with: rec.value)
                }
                d.put16(UInt16(k), at: 44); d.put16(UInt16(end - keyStart - k - v), at: 46)
                d.put16(0xFFFF, at: 48); d.put16(0, at: 50)
                d.put16(0xFFFF, at: 52); d.put16(0, at: 54)
                if root {
                    let i = blockSize - FixedNode.infoSize
                    d.put32(flags, at: i); d.put32(UInt32(blockSize), at: i + 4)
                    d.put32(UInt32(fixed?.key ?? 0), at: i + 8); d.put32(UInt32(fixed?.value ?? 0), at: i + 12)
                    d.put32(UInt32(fixed?.key ?? longestKey), at: i + 16)
                    d.put32(UInt32(fixed?.value ?? longestValue), at: i + 20)
                    d.put64(UInt64(leafRecords), at: i + 24); d.put64(UInt64(nodeCount), at: i + 32)
                }
                out.append(d)
            }
            first += nodes.count
        }
        return out
    }

    /// Table of contents size, grown in steps of 8 entries: variable nodes list what they hold;
    /// fixed nodes are sized for as many entries as the node can take, as newfs_apfs does.
    static func tocLength(_ count: Int, blockSize: Int, root: Bool, leaf: Bool, fixed: (key: Int, value: Int)?) -> Int {
        guard let fixed else { return max(64, ((count * 8 + 63) / 64) * 64) }
        let end = blockSize - (root ? FixedNode.infoSize : 0)
        let entry = 4 + fixed.key + (leaf ? fixed.value : 8)
        let capacity = (end - 56) / entry
        return ((max(count, capacity) * 4 + 31) / 32) * 32
    }

    static func fits(_ records: [Record], blockSize: Int, root: Bool, leaf: Bool,
                     fixed: (key: Int, value: Int)?, aligned: Bool) -> Bool {
        let end = blockSize - (root ? FixedNode.infoSize : 0)
        if let fixed {
            let entry = 4 + fixed.key + (leaf ? fixed.value : 8)
            return 56 + records.count * entry <= end
        }
        let toc = tocLength(records.count, blockSize: blockSize, root: root, leaf: leaf, fixed: nil)
        let body = records.reduce(0) { sum, r in
            sum + (aligned ? (r.key.count + 7) & ~7 : r.key.count) + (aligned ? (r.value.count + 7) & ~7 : r.value.count)
        }
        return 56 + toc + body <= end
    }
}

/// Variable-size key/value root leaves (file-system, extent-reference and snapshot trees).
enum VariableNode {
    static func build(records: [(key: Data, value: Data)], blockSize: UInt64,
                      header: (oid: UInt64, xid: UInt64, type: UInt32, subtype: UInt32),
                      info: (flags: UInt32, keyCount: UInt64)) -> Data {
        let bs = Int(blockSize)
        var d = Data(count: bs)
        d.putHeader(oid: header.oid, xid: header.xid, type: header.type, subtype: header.subtype)
        d.put16(0x0003, at: 32)                                       // root | leaf
        d.put32(UInt32(records.count), at: 36)
        let tocLen = max(64, ((records.count * 8 + 63) / 64) * 64)
        d.put16(0, at: 40); d.put16(UInt16(tocLen), at: 42)
        let keyStart = 56 + tocLen
        let valEnd = bs - FixedNode.infoSize
        var k = 0, v = 0
        var longestKey = 0, longestValue = 0
        // Keys and values are 8-byte aligned unless the tree is BTREE_KV_NONALIGNED.
        let aligned = info.flags & 0x40 == 0
        for (i, rec) in records.enumerated() {
            let toc = 56 + i * 8
            d.put16(UInt16(k), at: toc); d.put16(UInt16(rec.key.count), at: toc + 2)
            d.replaceSubrange((keyStart + k)..<(keyStart + k + rec.key.count), with: rec.key)
            k += aligned ? (rec.key.count + 7) & ~7 : rec.key.count
            v += aligned ? (rec.value.count + 7) & ~7 : rec.value.count
            d.put16(UInt16(v), at: toc + 4); d.put16(UInt16(rec.value.count), at: toc + 6)
            if !rec.value.isEmpty {
                d.replaceSubrange((valEnd - v)..<(valEnd - v + rec.value.count), with: rec.value)
            }
            longestKey = max(longestKey, rec.key.count)
            longestValue = max(longestValue, rec.value.count)
        }
        d.put16(UInt16(k), at: 44); d.put16(UInt16(valEnd - keyStart - k - v), at: 46)
        d.put16(0xFFFF, at: 48); d.put16(0, at: 50)
        d.put16(0xFFFF, at: 52); d.put16(0, at: 54)
        let i = bs - FixedNode.infoSize
        d.put32(info.flags, at: i); d.put32(UInt32(blockSize), at: i + 4)
        d.put32(0, at: i + 8); d.put32(0, at: i + 12)                  // variable sizes
        d.put32(UInt32(longestKey), at: i + 16); d.put32(UInt32(longestValue), at: i + 20)
        d.put64(info.keyCount, at: i + 24); d.put64(1, at: i + 32)
        return d
    }
}

// MARK: - File-system records

/// Inode and directory records for a tree of empty directories.
struct FSTree {
    struct File {
        let path: String
        let size: UInt64
        let runs: [(logical: UInt64, paddr: UInt64, blocks: UInt64)]
    }

    private(set) var records: [(key: Data, value: Data)] = []
    /// Physical extent records for the extent-reference tree, one per run of file data.
    private(set) var extentRefs: [(key: Data, value: Data)] = []
    private(set) var nextObjectID: UInt64 = 16
    private(set) var directoryCount = 0

    static let rootID: UInt64 = 2, privateID: UInt64 = 3
    static let typeExtent: UInt64 = 2, typeInode: UInt64 = 3, typeDStreamID: UInt64 = 6
    static let typeFileExtent: UInt64 = 8, typeDirRecord: UInt64 = 9

    init(directories: [String], files: [File] = [], attributes: [String: APFSContainer.Attributes] = [:],
         blockSize: UInt64 = 4096, hashedNames: Bool, caseInsensitive: Bool, time: UInt64) {
        // Every intermediate directory, parents before children.
        var all = Set<String>()
        let fileDirs = files.map { $0.path.split(separator: "/").dropLast().joined(separator: "/") }.filter { !$0.isEmpty }
        for path in directories + fileDirs {
            var parts: [Substring] = []
            for part in path.split(separator: "/") {
                parts.append(part)
                all.insert(parts.joined(separator: "/"))
            }
        }
        let paths = all.sorted { $0.split(separator: "/").count != $1.split(separator: "/").count
            ? $0.split(separator: "/").count < $1.split(separator: "/").count : $0 < $1 }

        var ids: [String: UInt64] = ["": Self.rootID]
        var children: [UInt64: Int] = [:]
        var drecs: [(parent: UInt64, name: String, id: UInt64)] = []
        for path in paths {
            let parent = ids[path.split(separator: "/").dropLast().joined(separator: "/")]!
            let id = nextObjectID; nextObjectID += 1
            ids[path] = id
            children[parent, default: 0] += 1
            drecs.append((parent, String(path.split(separator: "/").last!), id))
        }
        directoryCount = paths.count
        var fileIDs: [UInt64] = []
        for file in files {
            let parent = ids[file.path.split(separator: "/").dropLast().joined(separator: "/")]!
            let id = nextObjectID; nextObjectID += 1
            fileIDs.append(id)
            children[parent, default: 0] += 1
            drecs.append((parent, String(file.path.split(separator: "/").last!), id))
        }
        let fileByID = Dictionary(uniqueKeysWithValues: zip(fileIDs, files))
        var pathByID = Dictionary(uniqueKeysWithValues: ids.map { ($0.value, $0.key) })
        for (id, file) in fileByID { pathByID[id] = file.path }

        var recs: [(sort: (UInt64, UInt64, UInt32, String), key: Data, value: Data)] = []
        func inode(_ id: UInt64, parent: UInt64, name: String, children: Int) {
            recs.append(((id, Self.typeInode, 0, ""), Data.le64(id | Self.typeInode << 60),
                         Self.inodeValue(parent: parent, id: id, name: name, children: children, time: time,
                                         file: fileByID[id], attributes: pathByID[id].flatMap { attributes[$0] },
                                         blockSize: blockSize)))
        }
        inode(Self.rootID, parent: 1, name: "root", children: children[Self.rootID] ?? 0)
        inode(Self.privateID, parent: 1, name: "private-dir", children: 0)
        // The kernel finds the root and private directories through directory records in
        // ROOT_DIR_PARENT (1), as newfs_apfs writes them; without them a mount fails with
        // "No entry for root dir".
        drecs.insert((1, "root", Self.rootID), at: 0)
        drecs.insert((1, "private-dir", Self.privateID), at: 1)
        for d in drecs {
            if d.parent != 1 {
                inode(d.id, parent: d.parent, name: d.name, children: children[d.id] ?? 0)
            }
            var key = Data.le64(d.parent | Self.typeDirRecord << 60)
            let nameBytes = Data(d.name.utf8) + Data([0])
            var hash: UInt32 = 0
            if hashedNames {
                hash = Self.nameHash(d.name, caseInsensitive: caseInsensitive)
                key.appendLE32(UInt32(nameBytes.count) & 0x3FF | hash << 10)
            } else {
                key.appendLE16(UInt16(nameBytes.count))
            }
            key.append(nameBytes)
            var value = Data.le64(d.id)
            value.appendLE64(time)
            value.appendLE16(fileByID[d.id] == nil ? 4 : 8)          // DT_DIR / DT_REG
            recs.append(((d.parent, Self.typeDirRecord, hash, d.name), key, value))
        }
        // Each file's data stream: its reference count and the extents that hold it.
        for (id, file) in fileByID {
            var refcnt = Data(); refcnt.appendLE32(1)
            recs.append(((id, Self.typeDStreamID, 0, ""), Data.le64(id | Self.typeDStreamID << 60), refcnt))
            for run in file.runs {
                var key = Data.le64(id | Self.typeFileExtent << 60); key.appendLE64(run.logical)
                var value = Data.le64(run.blocks * blockSize)        // length in bytes, no flags
                value.appendLE64(run.paddr); value.appendLE64(0)     // physical block, crypto id
                recs.append(((id, Self.typeFileExtent, UInt32(run.logical / blockSize), ""), key, value))
                var refValue = Data.le64(run.blocks | 1 << 60)       // APFS_KIND_NEW
                refValue.appendLE64(id); refValue.appendLE32(1)      // owner, refcount
                extentRefs.append((Data.le64(run.paddr | Self.typeExtent << 60), refValue))
            }
        }
        extentRefs.sort { ByteReader($0.key).u64(at: 0) & 0x0FFF_FFFF_FFFF_FFFF < ByteReader($1.key).u64(at: 0) & 0x0FFF_FFFF_FFFF_FFFF }
        recs.sort { a, b in
            if a.sort.0 != b.sort.0 { return a.sort.0 < b.sort.0 }
            if a.sort.1 != b.sort.1 { return a.sort.1 < b.sort.1 }
            if a.sort.2 != b.sort.2 { return a.sort.2 < b.sort.2 }
            return Array(a.sort.3.utf8).lexicographicallyPrecedes(Array(b.sort.3.utf8))
        }
        records = recs.map { ($0.key, $0.value) }
    }

    static func inodeValue(parent: UInt64, id: UInt64, name: String, children: Int, time: UInt64,
                           file: File? = nil, attributes: APFSContainer.Attributes? = nil,
                           blockSize: UInt64 = 4096) -> Data {
        var v = Data()
        v.appendLE64(parent); v.appendLE64(id)                       // parent, private id (= data stream id)
        for _ in 0..<4 { v.appendLE64(time) }                        // create/mod/change/access
        v.appendLE64(0x8000)                                         // internal_flags: INODE_NO_RSRC_FORK
        v.appendLE32(file == nil ? UInt32(children) : 1)             // nchildren, or nlink for a file
        v.appendLE32(0); v.appendLE32(0); v.appendLE32(0)            // protection class, write gen, bsd flags
        v.appendLE32(attributes?.uid ?? 0); v.appendLE32(attributes?.gid ?? 0)   // owner, group
        v.appendLE16((file == nil ? 0o040000 : 0o100000) | (attributes?.mode ?? (file == nil ? 0o755 : 0o644)))
        v.appendLE16(0)
        v.appendLE64(0)
        // Extended fields: the inode's name (INO_EXT_TYPE_NAME, XF_DO_NOT_COPY) and, for a file,
        // its data stream (INO_EXT_TYPE_DSTREAM, XF_SYSTEM_FIELD).
        let nameData = Data(name.utf8) + Data([0])
        let namePadded = (nameData.count + 7) & ~7
        v.appendLE16(file == nil ? 1 : 2)
        v.appendLE16(UInt16(namePadded + (file == nil ? 0 : 40)))
        v.append(4); v.append(0x02); v.appendLE16(UInt16(nameData.count))
        if file != nil { v.append(8); v.append(0x20); v.appendLE16(40) }
        v.append(nameData)
        v.append(Data(count: namePadded - nameData.count))
        if let file {
            let allocated = file.runs.reduce(0) { $0 + $1.blocks } * blockSize
            v.appendLE64(file.size); v.appendLE64(allocated)         // size, alloced_size
            v.appendLE64(0); v.appendLE64(file.size); v.appendLE64(0) // crypto id, bytes written, read
        }
        return v
    }

    /// APFS directory-entry name hash: CRC-32C of the name's UTF-32 code points, 22 bits.
    static func nameHash(_ name: String, caseInsensitive: Bool) -> UInt32 {
        var s = name.decomposedStringWithCanonicalMapping
        if caseInsensitive { s = s.lowercased() }
        var crc: UInt32 = 0xFFFF_FFFF
        for scalar in s.unicodeScalars {
            for b in Swift.withUnsafeBytes(of: scalar.value.littleEndian, Array.init) {
                crc ^= UInt32(b)
                for _ in 0..<8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0x82F6_3B78 : crc >> 1 }
            }
        }
        return crc & 0x3F_FFFF
    }
}

// MARK: - Helpers

extension Data {
    static func le16(_ v: UInt16) -> Data { var d = Data(); d.appendLE16(v); return d }
    static func le32(_ v: UInt32) -> Data { var d = Data(); d.appendLE32(v); return d }
    static func le64(_ v: UInt64) -> Data { var d = Data(); d.appendLE64(v); return d }

    func slice(_ offset: Int, _ count: Int) -> Data {
        Data(self[(startIndex + offset)..<(startIndex + offset + count)])
    }

    mutating func put16(_ v: UInt16, at i: Int) {
        replaceSubrange((startIndex + i)..<(startIndex + i + 2), with: Swift.withUnsafeBytes(of: v.littleEndian, Array.init))
    }
    mutating func put32(_ v: UInt32, at i: Int) {
        replaceSubrange((startIndex + i)..<(startIndex + i + 4), with: Swift.withUnsafeBytes(of: v.littleEndian, Array.init))
    }
    mutating func put64(_ v: UInt64, at i: Int) {
        replaceSubrange((startIndex + i)..<(startIndex + i + 8), with: Swift.withUnsafeBytes(of: v.littleEndian, Array.init))
    }

    /// obj_phys_t without the checksum (see `APFSContainer.seal`).
    mutating func putHeader(oid: UInt64, xid: UInt64, type: UInt32, subtype: UInt32) {
        put64(oid, at: 8); put64(xid, at: 16); put32(type, at: 24); put32(subtype, at: 28)
    }
}

// MARK: - Reading files

extension APFSContainer {
    /// A run of a file's data: `length` bytes at file offset `logical`, stored at byte `offset`
    /// of the container.
    public struct Extent: Equatable {
        public let logical: UInt64
        public let offset: UInt64
        public let length: UInt64
    }

    /// The volumes in the container: virtual oid, name and role.
    public func volumes() throws -> [(oid: UInt64, name: String, role: UInt16)] {
        try volumeOIDs.map { oid in
            let sb = try volumeSuperblock(oid)
            let name = String(decoding: sb.slice(704, 256).prefix { $0 != 0 }, as: UTF8.self)
            return (oid, name, ByteReader(sb).u16(at: 964))
        }
    }

    /// Where the data of the file at `path` (relative to the volume root) is stored, in file order.
    /// Reads unencrypted volumes with uncompressed files only.
    public func fileExtents(volume oid: UInt64, path: String) throws -> [Extent] {
        let sb = ByteReader(try volumeSuperblock(oid))
        guard sb.u64(at: 264) & 0x1 != 0 else { throw Error.unsupported("encrypted volume") }
        let omapTree = ByteReader(try read(block: sb.u64(at: 128))).u64(at: 48)
        let fs = FSReader(container: self, omapTree: omapTree, root: sb.u64(at: 136),
                          hashedNames: sb.u64(at: 56) & 0x9 != 0)

        var id = FSTree.rootID
        for name in path.split(separator: "/") {
            guard let hit = try fs.records(id: id, type: FSTree.typeDirRecord)
                .first(where: { fs.directoryEntryName($0.key) == String(name) }) else {
                throw Error.unsupported("\(path): no \(name)")
            }
            id = ByteReader(hit.value).u64(at: 0)
        }
        guard let inode = try fs.records(id: id, type: FSTree.typeInode).first else {
            throw Error.unsupported("\(path): no inode")
        }
        let stream = ByteReader(inode.value).u64(at: 8)                     // private_id
        return try fs.records(id: stream, type: FSTree.typeFileExtent).map { record in
            let k = ByteReader(record.key), v = ByteReader(record.value)
            return Extent(logical: k.u64(at: 8), offset: v.u64(at: 8) * blockSize,
                          length: v.u64(at: 0) & 0x00FF_FFFF_FFFF_FFFF)
        }.sorted { $0.logical < $1.logical }
    }

    /// A file stored with APFS compression (decmpfs): its algorithm (`com.apple.decmpfs` type),
    /// uncompressed size and, for the resource-fork types, where the fork's bytes are.
    public struct CompressedFile {
        public let type: UInt32
        public let size: UInt64
        public let fork: [Extent]
        /// The data after the decmpfs header (the inline types keep the whole file there).
        public let inline: Data

        public init(type: UInt32, size: UInt64, fork: [Extent], inline: Data) {
            self.type = type; self.size = size; self.fork = fork; self.inline = inline
        }
    }

    /// The compression of a file that has no data extents of its own, or nil if it is not compressed.
    public func compressedFile(volume oid: UInt64, path: String) throws -> CompressedFile? {
        let fs = try fsReader(volume: oid)
        var id = FSTree.rootID
        for name in path.split(separator: "/") {
            guard let hit = try fs.records(id: id, type: FSTree.typeDirRecord)
                .first(where: { fs.directoryEntryName($0.key) == String(name) }) else {
                throw Error.unsupported("\(path): no \(name)")
            }
            id = ByteReader(hit.value).u64(at: 0)
        }
        return try compression(fs: fs, id: id, xattrs: xattrs(fs: fs, id: id))
    }

    func fsReader(volume oid: UInt64) throws -> FSReader {
        let sb = ByteReader(try volumeSuperblock(oid))
        let omapTree = ByteReader(try read(block: sb.u64(at: 128))).u64(at: 48)
        return FSReader(container: self, omapTree: omapTree, root: sb.u64(at: 136),
                        hashedNames: sb.u64(at: 56) & 0x9 != 0)
    }

    /// Extended attributes of an object: name → (flags, inline data or data-stream id).
    /// Key: j_key, name_len, name; value: flags, xdata_len, xdata.
    func xattrs(fs: FSReader, id: UInt64) throws -> [String: (flags: UInt16, data: Data)] {
        var out: [String: (flags: UInt16, data: Data)] = [:]
        for record in try fs.records(id: id, type: 4) {
            let k = ByteReader(record.key), v = ByteReader(record.value)
            let name = String(decoding: record.key.slice(10, max(0, Int(k.u16(at: 8)) - 1)), as: UTF8.self)
            out[name] = (v.u16(at: 0), record.value.slice(4, Int(v.u16(at: 2))))
        }
        return out
    }

    func compression(fs: FSReader, id: UInt64, xattrs: [String: (flags: UInt16, data: Data)]) throws -> CompressedFile? {
        guard let attr = xattrs["com.apple.decmpfs"] else { return nil }
        let decmpfs: Data
        if attr.flags & 0x2 != 0 {
            decmpfs = attr.data
        } else if attr.flags & 0x1 != 0, attr.data.count >= 16 {
            // Too large to embed: the attribute is a data stream of its own (j_xattr_dstream_t:
            // the stream's object id, then its j_dstream_t, which starts with the size).
            let stream = ByteReader(attr.data).u64(at: 0), size = Int(ByteReader(attr.data).u64(at: 8))
            var bytes = Data()
            let extents = try fs.records(id: stream, type: FSTree.typeFileExtent).map { record -> Extent in
                let k = ByteReader(record.key), v = ByteReader(record.value)
                return Extent(logical: k.u64(at: 8), offset: v.u64(at: 8) * blockSize, length: v.u64(at: 0) & 0x00FF_FFFF_FFFF_FFFF)
            }.sorted { $0.logical < $1.logical }
            for extent in extents where bytes.count < size {
                bytes += try readBytes(at: extent.offset, count: min(Int(extent.length), size - bytes.count))
            }
            guard bytes.count == size else { throw Error.unsupported("short decmpfs stream") }
            decmpfs = bytes
        } else {
            return nil
        }
        guard decmpfs.count >= 16, ByteReader(decmpfs).u32(at: 0) == 0x636D_7066 else { return nil }  // "fpmc"
        var fork: [Extent] = []
        if let rsrc = xattrs["com.apple.ResourceFork"], rsrc.flags & 0x1 != 0 {
            let forkStream = ByteReader(rsrc.data).u64(at: 0)
            for record in try fs.records(id: forkStream, type: FSTree.typeFileExtent) {
                let k = ByteReader(record.key), v = ByteReader(record.value)
                fork.append(Extent(logical: k.u64(at: 8), offset: v.u64(at: 8) * blockSize,
                                   length: v.u64(at: 0) & 0x00FF_FFFF_FFFF_FFFF))
            }
            fork.sort { $0.logical < $1.logical }
        }
        return CompressedFile(type: ByteReader(decmpfs).u32(at: 4), size: ByteReader(decmpfs).u64(at: 8), fork: fork,
                              inline: decmpfs.slice(16, decmpfs.count - 16))
    }

    /// One entry of a directory tree read with `walk`.
    public struct Entry {
        public enum Kind: Equatable { case directory, file, symlink, other }
        /// Relative to the walked directory.
        public let path: String
        public let kind: Kind
        public let attributes: Attributes
        /// A file's size (uncompressed).
        public let size: UInt64
        /// An uncompressed file's data, in file order.
        public let extents: [Extent]
        public let compressed: CompressedFile?
        public let symlinkTarget: String?
    }

    /// Everything below the directory at `path` of a volume, parents before children.
    public func walk(volume oid: UInt64, path: String) throws -> [Entry] {
        let fs = try fsReader(volume: oid)
        var id = FSTree.rootID
        for name in path.split(separator: "/") {
            guard let hit = try fs.records(id: id, type: FSTree.typeDirRecord)
                .first(where: { fs.directoryEntryName($0.key) == String(name) }) else {
                throw Error.unsupported("\(path): no \(name)")
            }
            id = ByteReader(hit.value).u64(at: 0)
        }
        var out: [Entry] = []
        var queue: [(id: UInt64, path: String)] = [(id, "")]
        while !queue.isEmpty {
            let dir = queue.removeFirst()
            let children = try fs.records(id: dir.id, type: FSTree.typeDirRecord)
                .map { (name: fs.directoryEntryName($0.key), id: ByteReader($0.value).u64(at: 0)) }
                .sorted { $0.name < $1.name }
            for child in children {
                let childPath = dir.path.isEmpty ? child.name : dir.path + "/" + child.name
                guard let inode = try fs.records(id: child.id, type: FSTree.typeInode).first else {
                    throw Error.unsupported("\(childPath): no inode")
                }
                let v = ByteReader(inode.value)
                let mode = v.u16(at: 80)
                let attributes = Attributes(uid: v.u32(at: 72), gid: v.u32(at: 76), mode: mode & 0o7777)
                switch mode & 0o170000 {
                case 0o040000:
                    out.append(Entry(path: childPath, kind: .directory, attributes: attributes, size: 0, extents: [],
                                     compressed: nil, symlinkTarget: nil))
                    queue.append((child.id, childPath))
                case 0o100000, 0o120000:
                    let attrs = try xattrs(fs: fs, id: child.id)
                    if mode & 0o170000 == 0o120000 {
                        let target = attrs["com.apple.fs.symlink"].map {
                            String(decoding: $0.data.prefix { $0 != 0 }, as: UTF8.self)
                        }
                        out.append(Entry(path: childPath, kind: .symlink, attributes: attributes, size: 0, extents: [],
                                         compressed: nil, symlinkTarget: target))
                        continue
                    }
                    if let compressed = try compression(fs: fs, id: child.id, xattrs: attrs) {
                        out.append(Entry(path: childPath, kind: .file, attributes: attributes, size: compressed.size,
                                         extents: [], compressed: compressed, symlinkTarget: nil))
                        continue
                    }
                    let stream = v.u64(at: 8)
                    let extents = try fs.records(id: stream, type: FSTree.typeFileExtent).map { record in
                        let k = ByteReader(record.key), e = ByteReader(record.value)
                        return Extent(logical: k.u64(at: 8), offset: e.u64(at: 8) * blockSize,
                                      length: e.u64(at: 0) & 0x00FF_FFFF_FFFF_FFFF)
                    }.sorted { $0.logical < $1.logical }
                    out.append(Entry(path: childPath, kind: .file, attributes: attributes,
                                     size: Self.dataStreamSize(inode.value), extents: extents,
                                     compressed: nil, symlinkTarget: nil))
                default:
                    out.append(Entry(path: childPath, kind: .other, attributes: attributes, size: 0, extents: [],
                                     compressed: nil, symlinkTarget: nil))
                }
            }
        }
        return out
    }

    /// The size in an inode's data-stream extended field (INO_EXT_TYPE_DSTREAM), or 0.
    static func dataStreamSize(_ inode: Data) -> UInt64 {
        let v = ByteReader(inode)
        guard inode.count >= 96 else { return 0 }
        let count = Int(v.u16(at: 92))
        var data = 96 + count * 4
        for i in 0..<count {
            let type = inode[inode.startIndex + 96 + i * 4]
            let size = Int(v.u16(at: 96 + i * 4 + 2))
            if type == 8, data + 8 <= inode.count { return v.u64(at: data) }
            data += (size + 7) & ~7
        }
        return 0
    }

    /// Reads an uncompressed file listed by `walk`.
    public func contents(of entry: Entry) throws -> Data {
        var out = Data(capacity: Int(entry.size))
        for extent in entry.extents where UInt64(out.count) < entry.size {
            let n = Int(min(extent.length, entry.size - UInt64(out.count)))
            out += try readBytes(at: extent.offset, count: n)
        }
        guard UInt64(out.count) == entry.size else { throw Error.unsupported("\(entry.path): short data") }
        return out
    }

    /// Reads `count` bytes at byte `offset` of the container.
    public func readBytes(at offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: base + offset)
        guard let d = try handle.read(upToCount: count), d.count == count else {
            throw Error.unsupported("short read at \(offset)")
        }
        return d
    }

    /// Overwrites bytes at byte `offset` of the container in place.
    public func writeBytes(_ data: Data, at offset: UInt64) throws {
        try handle.seek(toOffset: base + offset)
        handle.write(data)
    }
}

/// Looks up records in a volume's file-system tree (variable-size keys, virtual node oids).
struct FSReader {
    let container: APFSContainer
    let omapTree: UInt64
    let root: UInt64
    let hashedNames: Bool

    /// Every record whose key has this object id and type.
    func records(id: UInt64, type: UInt64) throws -> [(key: Data, value: Data)] {
        var out: [(key: Data, value: Data)] = []
        try collect(oid: root, target: (id, type), into: &out, depth: 0)
        return out
    }

    func directoryEntryName(_ key: Data) -> String {
        let k = ByteReader(key)
        let (start, length) = hashedNames ? (12, Int(k.u32(at: 8) & 0x3FF)) : (10, Int(k.u16(at: 8)))
        return String(decoding: key.slice(start, max(0, length - 1)), as: UTF8.self)   // drop the NUL
    }

    private static func idType(_ key: Data) -> (UInt64, UInt64) {
        let v = ByteReader(key).u64(at: 0)
        return (v & 0x0FFF_FFFF_FFFF_FFFF, v >> 60)
    }

    private func collect(oid: UInt64, target: (UInt64, UInt64), into out: inout [(key: Data, value: Data)],
                         depth: Int) throws {
        guard depth < 16 else { throw APFSContainer.Error.unsupported("file-system tree deeper than 16 levels") }
        let node = try container.read(block: container.omapLookup(tree: omapTree, oid: oid))
        let n = ByteReader(node)
        let flags = n.u16(at: 32)
        guard flags & 0x4 == 0 else { throw APFSContainer.Error.unsupported("fixed-size file-system tree node") }
        let tocOff = 56 + Int(n.u16(at: 40))
        let keyStart = tocOff + Int(n.u16(at: 42))
        let valEnd = Int(container.blockSize) - (flags & 0x1 != 0 ? FixedNode.infoSize : 0)
        let entries: [(key: Data, value: Data)] = (0..<Int(n.u32(at: 36))).map { i in
            let t = tocOff + i * 8
            let key = node.slice(keyStart + Int(n.u16(at: t)), Int(n.u16(at: t + 2)))
            let vLen = Int(n.u16(at: t + 6))
            return (key, vLen == 0 ? Data() : node.slice(valEnd - Int(n.u16(at: t + 4)), vLen))
        }
        if flags & 0x2 != 0 {                                                // leaf
            out += entries.filter { Self.idType($0.key) == target }
            return
        }
        // Child i holds keys from its own first key up to the next child's first key.
        for (i, e) in entries.enumerated() {
            let first = Self.idType(e.key)
            guard first <= target else { break }
            if i + 1 < entries.count, Self.idType(entries[i + 1].key) < target { continue }
            try collect(oid: ByteReader(e.value).u64(at: 0), target: target, into: &out, depth: depth + 1)
        }
    }
}

// MARK: In-place record changes

extension APFSContainer {
    /// The object id of the file or directory at `path` (relative to the volume root).
    public func objectID(volume oid: UInt64, path: String) throws -> UInt64 {
        let fs = try fsReader(volume: oid)
        var id = FSTree.rootID
        for name in path.split(separator: "/") {
            guard let hit = try fs.records(id: id, type: FSTree.typeDirRecord)
                .first(where: { fs.directoryEntryName($0.key) == String(name) }) else {
                throw Error.unsupported("\(path): no \(name)")
            }
            id = ByteReader(hit.value).u64(at: 0)
        }
        return id
    }

    /// Changes, in place, the values of the file-system records with this object id and type for
    /// which `change` returns true. A value keeps its length (nothing in the node moves); each
    /// changed node is sealed again and written back to the block it is in. Returns how many
    /// records changed.
    @discardableResult
    public func changeRecords(volume oid: UInt64, id: UInt64, type: UInt64,
                              _ change: (_ key: Data, _ value: inout Data) -> Bool) throws -> Int {
        let fs = try fsReader(volume: oid)
        let target = (id, type)
        func idType(_ key: Data) -> (UInt64, UInt64) {
            let v = ByteReader(key).u64(at: 0)
            return (v & 0x0FFF_FFFF_FFFF_FFFF, v >> 60)
        }
        var changed = 0
        var stack: [(oid: UInt64, depth: Int)] = [(fs.root, 0)]
        while let item = stack.popLast() {
            let nodeOID = item.oid, depth = item.depth
            guard depth < 16 else { throw Error.unsupported("file-system tree deeper than 16 levels") }
            let paddr = try omapLookup(tree: fs.omapTree, oid: nodeOID)
            var node = try read(block: paddr)
            let n = ByteReader(node)
            let flags = n.u16(at: 32)
            guard flags & 0x4 == 0 else { throw Error.unsupported("fixed-size file-system tree node") }
            let tocOff = 56 + Int(n.u16(at: 40))
            let keyStart = tocOff + Int(n.u16(at: 42))
            let valEnd = Int(blockSize) - (flags & 0x1 != 0 ? FixedNode.infoSize : 0)
            let count = Int(n.u32(at: 36))
            let entries: [(key: Data, valueAt: Int, valueLength: Int)] = (0..<count).map { i in
                let t = tocOff + i * 8
                let key = node.slice(keyStart + Int(n.u16(at: t)), Int(n.u16(at: t + 2)))
                return (key, valEnd - Int(n.u16(at: t + 4)), Int(n.u16(at: t + 6)))
            }
            if flags & 0x2 != 0 {
                var dirty = false
                for e in entries where idType(e.key) == target {
                    var value = node.slice(e.valueAt, e.valueLength)
                    let before = value
                    guard change(e.key, &value), value != before else { continue }
                    guard value.count == e.valueLength else {
                        throw Error.unsupported("record value would change length")
                    }
                    node.replaceSubrange(node.startIndex + e.valueAt..<node.startIndex + e.valueAt + e.valueLength, with: value)
                    dirty = true
                    changed += 1
                }
                if dirty {
                    Self.seal(&node)
                    try write(node, block: paddr)
                }
                continue
            }
            // Child i holds keys from its own first key up to the next child's first key.
            for (i, e) in entries.enumerated() {
                let first = idType(e.key)
                guard first <= target else { break }
                if i + 1 < entries.count, idType(entries[i + 1].key) < target { continue }
                stack.append((ByteReader(node.slice(e.valueAt, 8)).u64(at: 0), depth + 1))
            }
        }
        return changed
    }
}
