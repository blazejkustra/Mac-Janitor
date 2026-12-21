import Foundation

/// The bytes that removing the added files frees. Those an APFS clone or a hard link shares
/// count once every file sharing them is added; until then a file elsewhere holds on to them.
struct ReclaimableSize {
    private(set) var bytes: Int64 = 0
    private var links: [UInt64: Sharing] = [:]
    private var clones: [UInt64: Sharing] = [:]

    private struct Sharing {
        var added: Int
        let members: Int
        let file: FileSpace
    }

    mutating func add(_ path: String, _ st: stat) {
        let file = FileSpace(path, st)
        if st.st_nlink > 1 && st.st_mode & S_IFMT != S_IFDIR {
            addLink(st.st_ino, Sharing(added: 1, members: Int(st.st_nlink), file: file))
        } else {
            add(file)
        }
    }

    mutating func add(_ other: ReclaimableSize) {
        var fewer = other
        if fewer.links.count + fewer.clones.count > links.count + clones.count { swap(&self, &fewer) }
        bytes += fewer.bytes
        for (inode, link) in fewer.links { addLink(inode, link) }
        for (id, clone) in fewer.clones { addClone(id, clone) }
    }

    private mutating func add(_ file: FileSpace) {
        if file.clones > 1 {
            addClone(file.cloneID, Sharing(added: 1, members: file.clones, file: file))
        } else {
            bytes += file.unshared
        }
    }

    private mutating func addLink(_ inode: UInt64, _ link: Sharing) {
        if let file = Self.complete(link, inode, in: &links) { add(file) }
    }

    private mutating func addClone(_ id: UInt64, _ clone: Sharing) {
        if let file = Self.complete(clone, id, in: &clones) { bytes += file.allocated }
    }

    /// The shared file once `new` brings its last member, or nil.
    private static func complete(_ new: Sharing, _ key: UInt64, in known: inout [UInt64: Sharing]) -> FileSpace? {
        var sharing = new
        sharing.added += known[key]?.added ?? 0
        known[key] = sharing.added < sharing.members ? sharing : nil
        return known[key] == nil ? sharing.file : nil
    }
}

/// How much of a file's allocated space is its own.
struct FileSpace {
    let allocated: Int64
    /// Allocated bytes no clone shares.
    let unshared: Int64
    let cloneID: UInt64
    /// Files whose whole content is this one's, itself included; under 2 if there is no other.
    let clones: Int

    init(_ path: String, _ st: stat) {
        allocated = Int64(st.st_blocks) * 512
        // The private size alone would not do: it is 0 for compressed files, and for a file only a
        // local snapshot still holds, which macOS deletes by itself.
        guard allocated > 0, st.st_mode & S_IFMT == S_IFREG,
              let sharing = Self.sharing(path), sharing.flags & UInt64(EF_MAY_SHARE_BLOCKS) != 0 else {
            (unshared, cloneID, clones) = (allocated, 0, 1)
            return
        }
        (unshared, cloneID, clones) = (min(sharing.privateSize, allocated), sharing.cloneID, sharing.clones)
    }

    private static let sharingAttributes = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS)
    /// Older systems refuse a request that names an attribute they do not know.
    private static let countsClones = read("/", sharingAttributes | attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT)) != nil

    /// Nil where the file system does not track clones.
    private static func sharing(_ path: String) -> (privateSize: Int64, cloneID: UInt64, flags: UInt64, clones: Int)? {
        read(path, countsClones ? sharingAttributes | attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT) : sharingAttributes)
    }

    private static func read(_ path: String, _ attributes: attrgroup_t)
        -> (privateSize: Int64, cloneID: UInt64, flags: UInt64, clones: Int)? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = attributes
        let options = UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED | FSOPT_PACK_INVAL_ATTRS)
        return withUnsafeTemporaryAllocation(byteCount: 64, alignment: 8) { buffer in
            guard getattrlist(path, &request, buffer.baseAddress!, buffer.count, options) == 0 else { return nil }
            let returned = buffer.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            guard returned.forkattr & sharingAttributes == sharingAttributes else { return nil }
            let values = 4 + MemoryLayout<attribute_set_t>.size
            let countsClones = returned.forkattr & attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT) != 0
            return (buffer.loadUnaligned(fromByteOffset: values, as: Int64.self),
                    buffer.loadUnaligned(fromByteOffset: values + 8, as: UInt64.self),
                    buffer.loadUnaligned(fromByteOffset: values + 16, as: UInt64.self),
                    countsClones ? Int(buffer.loadUnaligned(fromByteOffset: values + 24, as: UInt32.self)) : 1)
        }
    }
}
