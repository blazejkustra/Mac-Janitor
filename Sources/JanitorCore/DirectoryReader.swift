import Foundation

/// Lists folders with what `lstat` says about each entry, a whole folder per system call.
/// One reader serves one walk.
final class DirectoryReader {
    struct Entry {
        let name: String
        /// Only the type and permissions, inode, link count, times, length and blocks are set.
        let st: stat
        /// Set only when the reader measures space.
        let space: FileSpace?
    }

    private let skipping: Set<String>
    private let measuringSpace: Bool
    /// Folders read entry by entry: a skipped path must not even be asked about, and a bulk read
    /// describes the folder a volume is mounted over in place of the volume.
    private let readSingly: Set<String>
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 65536, alignment: 8)

    init(skipping: Set<String> = [], measuringSpace: Bool = false) {
        self.skipping = skipping
        self.measuringSpace = measuringSpace
        readSingly = Set(skipping.union(FS.mountPoints()).map { ($0 as NSString).deletingLastPathComponent })
    }

    deinit { buffer.deallocate() }

    /// The entries of `dir` that are not skipped, or nil if it cannot be read.
    func entries(_ dir: String) -> [Entry]? {
        (readSingly.contains(dir) ? nil : bulkEntries(dir)) ?? singleEntries(dir)
    }

    func singleEntries(_ dir: String) -> [Entry]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        return names.compactMap { name in
            let path = dir + "/" + name
            return skipping.contains(path) ? nil : singleEntry(name, path)
        }
    }

    private func singleEntry(_ name: String, _ path: String) -> Entry? {
        FS.lstatInfo(path).map { Entry(name: name, st: $0, space: measuringSpace ? FileSpace(path, $0) : nil) }
    }

    /// Nil also where the file system has no bulk reads.
    func bulkEntries(_ dir: String) -> [Entry]? {
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = Self.commonAttributes
        request.dirattr = attrgroup_t(ATTR_DIR_ALLOCSIZE)
        request.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH)
        request.forkattr = measuringSpace ? CloneFacts.attributes : 0
        let options = measuringSpace ? UInt64(FSOPT_ATTR_CMN_EXTENDED) : 0
        var entries: [Entry] = []
        while true {
            let count = getattrlistbulk(fd, &request, buffer.baseAddress!, buffer.count, options)
            if count == 0 { return entries }
            guard count > 0 else { return nil }
            var start = UnsafeRawPointer(buffer.baseAddress!)
            for _ in 0..<count {
                if let entry = entry(at: start, in: dir) { entries.append(entry) }
                start += Int(start.load(as: UInt32.self))
            }
        }
    }

    private static let commonAttributes = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        | attrgroup_t(ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME
                      | ATTR_CMN_ACCTIME | ATTR_CMN_ACCESSMASK | ATTR_CMN_FILEID)
    private static let modes: [UInt32: mode_t] = [
        VREG.rawValue: S_IFREG, VDIR.rawValue: S_IFDIR, VLNK.rawValue: S_IFLNK, VBLK.rawValue: S_IFBLK,
        VCHR.rawValue: S_IFCHR, VSOCK.rawValue: S_IFSOCK, VFIFO.rawValue: S_IFIFO,
    ]

    private func entry(at start: UnsafeRawPointer, in dir: String) -> Entry? {
        var values = AttributeCursor(start)
        let returned = values.returned
        let error = values.next(UInt32.self, if: returned.commonattr, has: ATTR_CMN_ERROR) ?? 0
        guard let name = values.nextName(if: returned.commonattr) else { return nil }
        let type = values.next(UInt32.self, if: returned.commonattr, has: ATTR_CMN_OBJTYPE)
        guard error == 0, let format = type.flatMap({ Self.modes[$0] }) else { return singleEntry(name, dir + "/" + name) }
        // A missing time would read as 1970 and make the entry look long unused.
        guard let modified = values.next(timespec.self, if: returned.commonattr, has: ATTR_CMN_MODTIME),
              let changed = values.next(timespec.self, if: returned.commonattr, has: ATTR_CMN_CHGTIME),
              let accessed = values.next(timespec.self, if: returned.commonattr, has: ATTR_CMN_ACCTIME)
        else { return singleEntry(name, dir + "/" + name) }
        var st = stat()
        st.st_mtimespec = modified
        st.st_ctimespec = changed
        st.st_atimespec = accessed
        let permissions = values.next(UInt32.self, if: returned.commonattr, has: ATTR_CMN_ACCESSMASK) ?? 0
        st.st_mode = format | mode_t(permissions & 0o7777)
        st.st_ino = values.next(UInt64.self, if: returned.commonattr, has: ATTR_CMN_FILEID) ?? 0
        let folderBytes = values.next(Int64.self, if: returned.dirattr, has: ATTR_DIR_ALLOCSIZE)
        st.st_nlink = nlink_t(truncatingIfNeeded: values.next(UInt32.self, if: returned.fileattr, has: ATTR_FILE_LINKCOUNT) ?? 1)
        let fileBytes = values.next(Int64.self, if: returned.fileattr, has: ATTR_FILE_ALLOCSIZE)
        st.st_blocks = (fileBytes ?? folderBytes ?? 0) / 512
        st.st_size = values.next(Int64.self, if: returned.fileattr, has: ATTR_FILE_DATALENGTH) ?? 0
        let space = measuringSpace ? FileSpace(st, CloneFacts(&values)) : nil
        return Entry(name: name, st: st, space: space)
    }
}

/// Reads the values `getattrlist` and `getattrlistbulk` pack one after another, in bit order.
struct AttributeCursor {
    let returned: attribute_set_t
    private var position: UnsafeRawPointer

    init(_ start: UnsafeRawPointer) {
        position = start + MemoryLayout<UInt32>.size
        returned = position.loadUnaligned(as: attribute_set_t.self)
        position += MemoryLayout<attribute_set_t>.size
    }

    /// The next value, or nil if the file system left this attribute out.
    mutating func next<T>(_ type: T.Type, if group: attrgroup_t, has attribute: Int32) -> T? {
        guard group & attrgroup_t(bitPattern: attribute) != 0 else { return nil }
        defer { position += MemoryLayout<T>.size }
        return position.loadUnaligned(as: type)
    }

    mutating func nextName(if group: attrgroup_t) -> String? {
        let reference = position
        return next(attrreference_t.self, if: group, has: ATTR_CMN_NAME).map {
            String(cString: (reference + Int($0.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
        }
    }
}
