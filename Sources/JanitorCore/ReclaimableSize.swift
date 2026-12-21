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

    mutating func add(_ st: stat, _ file: FileSpace) {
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
        let mayShare = st.st_blocks > 0 && st.st_mode & S_IFMT == S_IFREG
        self.init(st, mayShare ? CloneFacts(path) : nil)
    }

    /// Without `facts` every byte counts as the file's own.
    init(_ st: stat, _ facts: CloneFacts?) {
        allocated = Int64(st.st_blocks) * 512
        // The private size alone would not do: it is 0 for compressed files, and for a file only a
        // local snapshot still holds, which macOS deletes by itself.
        guard st.st_mode & S_IFMT == S_IFREG, let facts, facts.flags & UInt64(EF_MAY_SHARE_BLOCKS) != 0 else {
            (unshared, cloneID, clones) = (allocated, 0, 1)
            return
        }
        (unshared, cloneID, clones) = (min(facts.privateSize, allocated), facts.cloneID, facts.clones)
    }
}

/// What the file system knows about a file's clones.
struct CloneFacts {
    let privateSize: Int64
    let cloneID: UInt64
    let flags: UInt64
    let clones: Int

    private static let basicAttributes = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS)
    private static let allAttributes = basicAttributes | attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT)
    /// Older systems refuse a request that names an attribute they do not know.
    static let attributes = CloneFacts("/", allAttributes) == nil ? basicAttributes : allAttributes

    init?(_ path: String) { self.init(path, Self.attributes) }

    private init?(_ path: String, _ attributes: attrgroup_t) {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = attributes
        let facts = withUnsafeTemporaryAllocation(byteCount: 64, alignment: 8) { buffer -> CloneFacts? in
            let start = buffer.baseAddress!
            let options = UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED)
            guard getattrlist(path, &request, start, buffer.count, options) == 0 else { return nil }
            var values = AttributeCursor(start)
            return CloneFacts(&values)
        }
        guard let facts else { return nil }
        self = facts
    }

    /// Nil where the file system does not track clones.
    init?(_ values: inout AttributeCursor) {
        let returned = values.returned.forkattr
        guard let privateSize = values.next(Int64.self, if: returned, has: ATTR_CMNEXT_PRIVATESIZE),
              let cloneID = values.next(UInt64.self, if: returned, has: ATTR_CMNEXT_CLONEID),
              let flags = values.next(UInt64.self, if: returned, has: ATTR_CMNEXT_EXT_FLAGS) else { return nil }
        self.privateSize = privateSize
        self.cloneID = cloneID
        self.flags = flags
        clones = values.next(UInt32.self, if: returned, has: ATTR_CMNEXT_CLONE_REFCNT).map(Int.init) ?? 1
    }
}
