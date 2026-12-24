import Darwin
import Foundation

// MARK: - Streaming STORE-mode ZIP (Zero External Dependencies)

struct ZipPlanEntry: Sendable {
    let sourceURL: URL?
    let archivePath: String
    let isDirectory: Bool
    let size: UInt64
    let mtime: Date
    let isZip64Entry: Bool
}

struct ZipDownloadPlan: Sendable {
    let archiveName: String
    let entries: [ZipPlanEntry]
    let totalSize: Int64
    let useZip64Archive: Bool
    let createdAt: TimeInterval

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func updateCRC32(_ crc: UInt32, data: Data) -> UInt32 {
        var c = crc
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            for i in 0..<count {
                c = crcTable[Int((c ^ UInt32(ptr[i])) & 0xFF)] ^ (c >> 8)
            }
        }
        return c
    }

    static func dosDateTime(from date: Date) -> (time: UInt16, date: UInt16) {
        var t = time_t(max(0, date.timeIntervalSince1970))
        var tmVal = tm()
        localtime_r(&t, &tmVal)
        let year = max(1980, min(2107, Int(tmVal.tm_year) + 1900))
        let month = max(1, min(12, Int(tmVal.tm_mon) + 1))
        let day = max(1, min(31, Int(tmVal.tm_mday)))
        let hour = max(0, min(23, Int(tmVal.tm_hour)))
        let minute = max(0, min(59, Int(tmVal.tm_min)))
        let sec2 = max(0, min(29, Int(tmVal.tm_sec) / 2))
        let dosTime = UInt16((hour << 11) | (minute << 5) | sec2)
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    private static func appendU16(_ v: UInt16, to out: inout [UInt8]) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendU32(_ v: UInt32, to out: inout [UInt8]) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 24) & 0xFF))
    }

    private static func appendU64(_ v: UInt64, to out: inout [UInt8]) {
        appendU32(UInt32(v & 0xFFFFFFFF), to: &out)
        appendU32(UInt32((v >> 32) & 0xFFFFFFFF), to: &out)
    }

    static func build(archiveName: String, rawEntries: [(url: URL?, archivePath: String, isDir: Bool, size: UInt64, mtime: Date)]) -> ZipDownloadPlan {
        // First pass: check if any entry or offset exceeds 32-bit ZIP limits.
        var entries: [ZipPlanEntry] = []
        entries.reserveCapacity(rawEntries.count)
        var offset: UInt64 = 0
        var needZip64Archive = rawEntries.count >= 0xFFFF

        for raw in rawEntries {
            let nameLen = UInt64(raw.archivePath.utf8.count)
            let isZip64Entry = raw.size >= 0xFFFFFFFF || offset >= 0xFFFFFFFF
            if isZip64Entry { needZip64Archive = true }
            let entry = ZipPlanEntry(
                sourceURL: raw.url,
                archivePath: raw.archivePath,
                isDirectory: raw.isDir,
                size: raw.isDir ? 0 : raw.size,
                mtime: raw.mtime,
                isZip64Entry: isZip64Entry
            )
            entries.append(entry)
            // Local file header: 30 + nameLen (+ 20 bytes ZIP64 extra if isZip64Entry && !isDir)
            let localExtra: UInt64 = (!entry.isDirectory && isZip64Entry) ? 20 : 0
            offset += 30 + nameLen + localExtra
            if !entry.isDirectory {
                offset += entry.size
                // Data descriptor: 4 sig + 4 crc + (8+8 if zip64 else 4+4)
                offset += isZip64Entry ? 24 : 16
            }
        }
        if offset >= 0xFFFFFFFF { needZip64Archive = true }

        // Central directory size
        let cdOffset = offset
        var cdSize: UInt64 = 0
        var scanOffset: UInt64 = 0
        for entry in entries {
            let nameLen = UInt64(entry.archivePath.utf8.count)
            let localExtra: UInt64 = (!entry.isDirectory && entry.isZip64Entry) ? 20 : 0
            let needsSize64 = !entry.isDirectory && entry.isZip64Entry
            let needsOffset64 = scanOffset >= 0xFFFFFFFF
            var cdExtraLen: UInt64 = 0
            if needsSize64 || needsOffset64 {
                cdExtraLen = 4 + (needsSize64 ? 16 : 0) + (needsOffset64 ? 8 : 0)
            }
            cdSize += 46 + nameLen + cdExtraLen
            scanOffset += 30 + nameLen + localExtra
            if !entry.isDirectory {
                scanOffset += entry.size + (entry.isZip64Entry ? 24 : 16)
            }
        }
        if cdSize >= 0xFFFFFFFF || cdOffset >= 0xFFFFFFFF { needZip64Archive = true }

        var total = cdOffset + cdSize + 22
        if needZip64Archive {
            total += 56 + 20 // ZIP64 EOCD (56) + ZIP64 EOCD Locator (20)
        }
        return ZipDownloadPlan(
            archiveName: archiveName,
            entries: entries,
            totalSize: Int64(total),
            useZip64Archive: needZip64Archive,
            createdAt: CFAbsoluteTimeGetCurrent()
        )
    }

    func makeStreamBody() -> HTTPStreamBody {
        let plan = self
        return HTTPStreamBody(count: plan.totalSize) { writeChunk in
            struct CDRecord {
                let entry: ZipPlanEntry
                let crc32: UInt32
                let localHeaderOffset: UInt64
                let dosTime: UInt16
                let dosDate: UInt16
            }
            var cdRecords: [CDRecord] = []
            cdRecords.reserveCapacity(plan.entries.count)
            var offset: UInt64 = 0

            for entry in plan.entries {
                let localOffset = offset
                let nameBytes = Array(entry.archivePath.utf8)
                let (dosTime, dosDate) = ZipDownloadPlan.dosDateTime(from: entry.mtime)
                let useDataDesc = !entry.isDirectory
                let flags: UInt16 = useDataDesc ? 0x0808 : 0x0800 // UTF-8 (+ Data Descriptor for files)
                let versionNeeded: UInt16 = (!entry.isDirectory && entry.isZip64Entry) ? 45 : 20

                var header: [UInt8] = []
                header.reserveCapacity(30 + nameBytes.count + 20)
                ZipDownloadPlan.appendU32(0x04034B50, to: &header) // Local file header sig
                ZipDownloadPlan.appendU16(versionNeeded, to: &header)
                ZipDownloadPlan.appendU16(flags, to: &header)
                ZipDownloadPlan.appendU16(0, to: &header) // STORE
                ZipDownloadPlan.appendU16(dosTime, to: &header)
                ZipDownloadPlan.appendU16(dosDate, to: &header)
                ZipDownloadPlan.appendU32(0, to: &header) // CRC-32 (0 in header when using data descriptor / dir)
                if !entry.isDirectory && entry.isZip64Entry {
                    ZipDownloadPlan.appendU32(0xFFFFFFFF, to: &header)
                    ZipDownloadPlan.appendU32(0xFFFFFFFF, to: &header)
                } else {
                    ZipDownloadPlan.appendU32(0, to: &header)
                    ZipDownloadPlan.appendU32(0, to: &header)
                }
                ZipDownloadPlan.appendU16(UInt16(nameBytes.count), to: &header)
                let localExtraLen: UInt16 = (!entry.isDirectory && entry.isZip64Entry) ? 20 : 0
                ZipDownloadPlan.appendU16(localExtraLen, to: &header)
                header.append(contentsOf: nameBytes)
                if localExtraLen > 0 {
                    ZipDownloadPlan.appendU16(0x0001, to: &header) // ZIP64 extra field tag
                    ZipDownloadPlan.appendU16(16, to: &header)
                    ZipDownloadPlan.appendU64(0, to: &header)
                    ZipDownloadPlan.appendU64(0, to: &header)
                }
                try await writeChunk(Data(header))
                offset += UInt64(header.count)

                var crc: UInt32 = 0
                if !entry.isDirectory {
                    var runningCrc: UInt32 = 0xFFFFFFFF
                    if entry.size > 0, let url = entry.sourceURL {
                        let fd = try await HTTPFileIO.run { () -> Int32 in
                            let f = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
                            guard f >= 0 else { throw CocoaError(.fileReadUnknown) }
                            return f
                        }
                        let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                        defer { try? fh.close() }
                        var remaining = entry.size
                        while remaining > 0 {
                            let toRead = Int(min(65536, remaining))
                            let chunk = try await HTTPFileIO.run { try fh.read(upToCount: toRead) }
                            guard let data = chunk, !data.isEmpty else {
                                throw CocoaError(.fileReadUnknown)
                            }
                            runningCrc = ZipDownloadPlan.updateCRC32(runningCrc, data: data)
                            try await writeChunk(data)
                            remaining -= UInt64(data.count)
                            offset += UInt64(data.count)
                        }
                    }
                    crc = runningCrc ^ 0xFFFFFFFF

                    var desc: [UInt8] = []
                    desc.reserveCapacity(entry.isZip64Entry ? 24 : 16)
                    ZipDownloadPlan.appendU32(0x08074B50, to: &desc)
                    ZipDownloadPlan.appendU32(crc, to: &desc)
                    if entry.isZip64Entry {
                        ZipDownloadPlan.appendU64(entry.size, to: &desc)
                        ZipDownloadPlan.appendU64(entry.size, to: &desc)
                    } else {
                        ZipDownloadPlan.appendU32(UInt32(entry.size), to: &desc)
                        ZipDownloadPlan.appendU32(UInt32(entry.size), to: &desc)
                    }
                    try await writeChunk(Data(desc))
                    offset += UInt64(desc.count)
                }

                cdRecords.append(CDRecord(
                    entry: entry,
                    crc32: crc,
                    localHeaderOffset: localOffset,
                    dosTime: dosTime,
                    dosDate: dosDate
                ))
            }

            // Central Directory
            let cdOffset = offset
            var cdBytes: [UInt8] = []
            cdBytes.reserveCapacity(min(65536, cdRecords.count * 96))
            for rec in cdRecords {
                let entry = rec.entry
                let nameBytes = Array(entry.archivePath.utf8)
                let useDataDesc = !entry.isDirectory
                let flags: UInt16 = useDataDesc ? 0x0808 : 0x0800
                let needsSize64 = !entry.isDirectory && entry.isZip64Entry
                let needsOffset64 = rec.localHeaderOffset >= 0xFFFFFFFF
                let versionNeeded: UInt16 = (needsSize64 || needsOffset64) ? 45 : 20
                var extra: [UInt8] = []
                if needsSize64 || needsOffset64 {
                    let payloadLen: UInt16 = (needsSize64 ? 16 : 0) + (needsOffset64 ? 8 : 0)
                    ZipDownloadPlan.appendU16(0x0001, to: &extra)
                    ZipDownloadPlan.appendU16(payloadLen, to: &extra)
                    if needsSize64 {
                        ZipDownloadPlan.appendU64(entry.size, to: &extra)
                        ZipDownloadPlan.appendU64(entry.size, to: &extra)
                    }
                    if needsOffset64 {
                        ZipDownloadPlan.appendU64(rec.localHeaderOffset, to: &extra)
                    }
                }

                ZipDownloadPlan.appendU32(0x02014B50, to: &cdBytes) // Central file header sig
                ZipDownloadPlan.appendU16(0x032D, to: &cdBytes) // Version made by: Unix (3), spec 4.5
                ZipDownloadPlan.appendU16(versionNeeded, to: &cdBytes)
                ZipDownloadPlan.appendU16(flags, to: &cdBytes)
                ZipDownloadPlan.appendU16(0, to: &cdBytes) // STORE
                ZipDownloadPlan.appendU16(rec.dosTime, to: &cdBytes)
                ZipDownloadPlan.appendU16(rec.dosDate, to: &cdBytes)
                ZipDownloadPlan.appendU32(rec.crc32, to: &cdBytes)
                ZipDownloadPlan.appendU32(needsSize64 ? 0xFFFFFFFF : UInt32(entry.size), to: &cdBytes)
                ZipDownloadPlan.appendU32(needsSize64 ? 0xFFFFFFFF : UInt32(entry.size), to: &cdBytes)
                ZipDownloadPlan.appendU16(UInt16(nameBytes.count), to: &cdBytes)
                ZipDownloadPlan.appendU16(UInt16(extra.count), to: &cdBytes)
                ZipDownloadPlan.appendU16(0, to: &cdBytes) // comment length
                ZipDownloadPlan.appendU16(0, to: &cdBytes) // disk number
                ZipDownloadPlan.appendU16(0, to: &cdBytes) // internal attrs
                let extAttrs: UInt32 = entry.isDirectory ? (0o040755 << 16 | 0x10) : (0o100644 << 16)
                ZipDownloadPlan.appendU32(extAttrs, to: &cdBytes)
                ZipDownloadPlan.appendU32(needsOffset64 ? 0xFFFFFFFF : UInt32(rec.localHeaderOffset), to: &cdBytes)
                cdBytes.append(contentsOf: nameBytes)
                cdBytes.append(contentsOf: extra)

                if cdBytes.count >= 65536 {
                    try await writeChunk(Data(cdBytes))
                    offset += UInt64(cdBytes.count)
                    cdBytes.removeAll(keepingCapacity: true)
                }
            }
            if !cdBytes.isEmpty {
                try await writeChunk(Data(cdBytes))
                offset += UInt64(cdBytes.count)
            }
            let cdSize = offset - cdOffset

            var trailer: [UInt8] = []
            trailer.reserveCapacity(98)
            let count64 = UInt64(cdRecords.count)
            if plan.useZip64Archive {
                let zip64EocdOffset = offset
                // ZIP64 End of Central Directory Record (56 bytes)
                ZipDownloadPlan.appendU32(0x06064B50, to: &trailer)
                ZipDownloadPlan.appendU64(44, to: &trailer)
                ZipDownloadPlan.appendU16(0x032D, to: &trailer)
                ZipDownloadPlan.appendU16(45, to: &trailer)
                ZipDownloadPlan.appendU32(0, to: &trailer)
                ZipDownloadPlan.appendU32(0, to: &trailer)
                ZipDownloadPlan.appendU64(count64, to: &trailer)
                ZipDownloadPlan.appendU64(count64, to: &trailer)
                ZipDownloadPlan.appendU64(cdSize, to: &trailer)
                ZipDownloadPlan.appendU64(cdOffset, to: &trailer)
                // ZIP64 End of Central Directory Locator (20 bytes)
                ZipDownloadPlan.appendU32(0x07064B50, to: &trailer)
                ZipDownloadPlan.appendU32(0, to: &trailer)
                ZipDownloadPlan.appendU64(zip64EocdOffset, to: &trailer)
                ZipDownloadPlan.appendU32(1, to: &trailer)
            }
            // Standard EOCD (22 bytes)
            ZipDownloadPlan.appendU32(0x06054B50, to: &trailer)
            ZipDownloadPlan.appendU16(0, to: &trailer)
            ZipDownloadPlan.appendU16(0, to: &trailer)
            let count16: UInt16 = count64 >= 0xFFFF ? 0xFFFF : UInt16(count64)
            ZipDownloadPlan.appendU16(count16, to: &trailer)
            ZipDownloadPlan.appendU16(count16, to: &trailer)
            ZipDownloadPlan.appendU32(cdSize >= 0xFFFFFFFF ? 0xFFFFFFFF : UInt32(cdSize), to: &trailer)
            ZipDownloadPlan.appendU32(cdOffset >= 0xFFFFFFFF ? 0xFFFFFFFF : UInt32(cdOffset), to: &trailer)
            ZipDownloadPlan.appendU16(0, to: &trailer)
            try await writeChunk(Data(trailer))
        }
    }
}

// MARK: - macOS File Browser & Management

extension PlatformTransfer {
    private nonisolated static let maxBrowseEntries = 5000
    private nonisolated static let maxZipEntries = 10000
    private nonisolated static let maxZipBytes: UInt64 = 50 * 1024 * 1024 * 1024

    private nonisolated static func validateAbsolutePath(_ rawPath: String) throws -> String {
        guard !rawPath.isEmpty,
              rawPath.utf8.count <= 4096,
              rawPath.hasPrefix("/"),
              rawPath.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else {
            throw PlatformError("Invalid path.", status: 400)
        }
        let normalized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        guard normalized.hasPrefix("/") else {
            throw PlatformError("Invalid path.", status: 400)
        }
        return normalized
    }

    private nonisolated static func validateSingleName(_ rawName: String) throws -> String {
        let cleaned = stripBidiControlChars(rawName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              cleaned != ".",
              cleaned != "..",
              !cleaned.contains("/"),
              !cleaned.contains("\\"),
              !cleaned.contains(":"),
              cleaned.utf8.count <= maxSegmentBytes,
              cleaned.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else {
            throw PlatformError("Invalid file or folder name.", status: 400)
        }
        return cleaned
    }

    private nonisolated static func posixStat(at path: String) -> stat? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return st
    }

    private nonisolated static func statIsDirectory(at path: String) -> Bool {
        guard let st = posixStat(at: path) else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private nonisolated static func statIsRegularFile(at path: String) -> Bool {
        guard let st = posixStat(at: path) else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }

    nonisolated func browseRoots() -> [String: Any] {
        let fm = FileManager.default
        var roots: [[String: Any]] = []
        var seen: Set<String> = []
        func appendRoot(id: String, label: String, path: String, kind: String) {
            let norm = URL(fileURLWithPath: path).standardizedFileURL.path
            guard !seen.contains(norm), Self.statIsDirectory(at: norm) else { return }
            seen.insert(norm)
            roots.append(["id": id, "label": label, "path": norm, "kind": kind])
        }
        if let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path {
            appendRoot(id: "downloads", label: "Downloads", path: downloads, kind: "downloads")
        }
        if let desktop = fm.urls(for: .desktopDirectory, in: .userDomainMask).first?.path {
            appendRoot(id: "desktop", label: "Desktop", path: desktop, kind: "desktop")
        }
        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first?.path {
            appendRoot(id: "documents", label: "Documents", path: documents, kind: "documents")
        }
        appendRoot(id: "home", label: "Home", path: fm.homeDirectoryForCurrentUser.path, kind: "home")
        appendRoot(id: "root", label: "/", path: "/", kind: "drive")

        if let volumes = try? fm.contentsOfDirectory(
            at: URL(fileURLWithPath: "/Volumes"),
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            for vol in volumes.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                let vals = try? vol.resourceValues(forKeys: [.isSymbolicLinkKey])
                if vals?.isSymbolicLink == true { continue }
                appendRoot(id: "vol-\(vol.lastPathComponent)", label: vol.lastPathComponent, path: vol.path, kind: "drive")
            }
        }
        return [
            "platform": "macos",
            "separator": "/",
            "roots": roots
        ]
    }

    nonisolated func listDirectory(path rawPath: String, showHidden: Bool) throws -> [String: Any] {
        let normalized = try Self.validateAbsolutePath(rawPath)
        guard Self.statIsDirectory(at: normalized) else {
            throw PlatformError("Directory not found.", status: 404)
        }
        let dirURL = URL(fileURLWithPath: normalized, isDirectory: true)
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey, .isHiddenKey
        ]
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: keys,
                options: showHidden ? [] : [.skipsHiddenFiles]
            )
        } catch let err as NSError {
            let status = (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError) ? 403 : 500
            throw PlatformError(err.localizedDescription, status: status)
        }

        struct Row {
            let name: String
            let path: String
            let isDir: Bool
            let size: Int64
            let modifiedAt: Int64
            let hidden: Bool
        }
        var rows: [Row] = []
        rows.reserveCapacity(min(items.count, Self.maxBrowseEntries))
        for item in items {
            let name = item.lastPathComponent
            if !showHidden && name.hasPrefix(".") { continue }
            let vals = try? item.resourceValues(forKeys: Set(keys))
            let isSymlink = vals?.isSymbolicLink == true
            let isDir: Bool
            let size: Int64
            if isSymlink {
                if let st = Self.posixStat(at: item.path) {
                    isDir = (st.st_mode & S_IFMT) == S_IFDIR
                    size = isDir ? 0 : Int64(max(0, st.st_size))
                } else {
                    isDir = false
                    size = 0
                }
            } else {
                isDir = vals?.isDirectory == true
                size = isDir ? 0 : Int64(vals?.fileSize ?? 0)
            }
            let mtime = Int64((vals?.contentModificationDate?.timeIntervalSince1970 ?? 0).rounded())
            let hidden = name.hasPrefix(".") || (vals?.isHidden == true)
            rows.append(Row(name: name, path: item.path, isDir: isDir, size: size, modifiedAt: mtime, hidden: hidden))
        }
        rows.sort { lhs, rhs in
            if lhs.isDir != rhs.isDir { return lhs.isDir }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        let truncated = rows.count > Self.maxBrowseEntries
        let slice = truncated ? Array(rows.prefix(Self.maxBrowseEntries)) : rows
        let entries: [[String: Any]] = slice.map { row in
            [
                "name": row.name,
                "path": row.path,
                "isDir": row.isDir,
                "size": row.size,
                "modifiedAt": row.modifiedAt,
                "hidden": row.hidden
            ]
        }
        let parent: String
        if normalized == "/" {
            parent = ""
        } else {
            let p = dirURL.deletingLastPathComponent().standardizedFileURL.path
            parent = p.isEmpty ? "/" : p
        }
        return [
            "path": normalized,
            "parent": parent,
            "separator": "/",
            "truncated": truncated,
            "entries": entries
        ]
    }

    nonisolated func validateBrowseDirectory(_ rawPath: String, percentDecode: Bool = true) throws -> URL {
        let decoded: String
        if percentDecode {
            guard let d = rawPath.removingPercentEncoding else {
                throw PlatformError("Invalid destination folder.", status: 400)
            }
            decoded = d
        } else {
            decoded = rawPath
        }
        let normalized = try Self.validateAbsolutePath(decoded)
        guard Self.statIsDirectory(at: normalized) else {
            throw PlatformError("Destination folder does not exist.", status: 404)
        }
        let canonical = URL(fileURLWithPath: normalized).resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.isWritableFile(atPath: canonical.path) else {
            throw PlatformError("Destination folder is not writable.", status: 403)
        }
        return canonical
    }

    nonisolated func createBrowseDirectory(parent rawParent: String, name rawName: String) throws -> [String: Any] {
        let parentURL = try validateBrowseDirectory(rawParent, percentDecode: false)
        let name = try Self.validateSingleName(rawName)
        let target = parentURL.appendingPathComponent(name, isDirectory: true)
        if FileManager.default.fileExists(atPath: target.path) {
            throw PlatformError("A file or folder with that name already exists.", status: 409)
        }
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        } catch let err as NSError {
            let status = (err.domain == NSCocoaErrorDomain && err.code == NSFileWriteNoPermissionError) ? 403 : 500
            throw PlatformError(err.localizedDescription, status: status)
        }
        let now = Int64(Date().timeIntervalSince1970)
        return [
            "name": name,
            "path": target.path,
            "isDir": true,
            "size": 0,
            "modifiedAt": now,
            "hidden": name.hasPrefix(".")
        ]
    }

    nonisolated func renameBrowseItem(path rawPath: String, newName rawNewName: String) throws -> [String: Any] {
        let normalized = try Self.validateAbsolutePath(rawPath)
        guard normalized != "/" else {
            throw PlatformError("Cannot rename root directory.", status: 400)
        }
        let newName = try Self.validateSingleName(rawNewName)
        let srcURL = URL(fileURLWithPath: normalized)
        guard FileManager.default.fileExists(atPath: srcURL.path) else {
            throw PlatformError("Item not found.", status: 404)
        }
        let dstURL = srcURL.deletingLastPathComponent().appendingPathComponent(newName)
        if dstURL.path == srcURL.path {
            return ["name": newName, "path": dstURL.path]
        }
        if FileManager.default.fileExists(atPath: dstURL.path) {
            throw PlatformError("A file or folder with that name already exists.", status: 409)
        }
        do {
            try FileManager.default.moveItem(at: srcURL, to: dstURL)
        } catch let err as NSError {
            let status = (err.domain == NSCocoaErrorDomain && err.code == NSFileWriteNoPermissionError) ? 403 : 500
            throw PlatformError(err.localizedDescription, status: status)
        }
        return ["name": newName, "path": dstURL.path]
    }

    nonisolated func trashBrowseItems(paths rawPaths: [String]) throws -> Int {
        guard !rawPaths.isEmpty, rawPaths.count <= 256 else {
            throw PlatformError("Invalid selection.", status: 400)
        }
        var deleted = 0
        for raw in rawPaths {
            let normalized = try Self.validateAbsolutePath(raw)
            guard normalized != "/" else {
                throw PlatformError("Cannot delete root directory.", status: 400)
            }
            let url = URL(fileURLWithPath: normalized)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                deleted += 1
            } catch let err as NSError {
                let status = (err.domain == NSCocoaErrorDomain && err.code == NSFileWriteNoPermissionError) ? 403 : 500
                throw PlatformError(err.localizedDescription, status: status)
            }
        }
        return deleted
    }

    nonisolated func resolveBrowseDownload(path rawPath: String) throws -> (url: URL, name: String) {
        let normalized = try Self.validateAbsolutePath(rawPath)
        guard Self.statIsRegularFile(at: normalized) else {
            throw PlatformError("File not found.", status: 404)
        }
        let url = URL(fileURLWithPath: normalized)
        return (url, url.lastPathComponent)
    }

    nonisolated func buildZipPlan(paths rawPaths: [String], requestedName: String? = nil) throws -> ZipDownloadPlan {
        guard !rawPaths.isEmpty, rawPaths.count <= 256 else {
            throw PlatformError("Select at least one file or folder.", status: 400)
        }
        var rawEntries: [(url: URL?, archivePath: String, isDir: Bool, size: UInt64, mtime: Date)] = []
        var totalPayload: UInt64 = 0
        var usedTopNames: Set<String> = []

        func uniqueTopName(_ base: String) -> String {
            let clean = base.isEmpty ? "item" : base
            if !usedTopNames.contains(clean) {
                usedTopNames.insert(clean)
                return clean
            }
            let ext = (clean as NSString).pathExtension
            let stem = ext.isEmpty ? clean : String(clean.dropLast(ext.count + 1))
            for i in 1...999 {
                let cand = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
                if !usedTopNames.contains(cand) {
                    usedTopNames.insert(cand)
                    return cand
                }
            }
            let fallback = "\(UUID().uuidString)-\(clean)"
            usedTopNames.insert(fallback)
            return fallback
        }

        func appendFile(_ url: URL, archivePath: String) throws {
            guard let st = Self.posixStat(at: url.path), (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0 else { return }
            guard rawEntries.count < Self.maxZipEntries else {
                throw PlatformError("Too many files to archive (limit \(Self.maxZipEntries)).", status: 413)
            }
            let sz = UInt64(st.st_size)
            guard totalPayload <= Self.maxZipBytes - sz else {
                throw PlatformError("Archive exceeds maximum size limit.", status: 413)
            }
            totalPayload += sz
            let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            rawEntries.append((url: url, archivePath: archivePath, isDir: false, size: sz, mtime: mtime))
        }

        func walkDirectory(_ dirURL: URL, archivePrefix: String) throws {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
            guard let children = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: []) else {
                return
            }
            if children.isEmpty {
                guard rawEntries.count < Self.maxZipEntries else {
                    throw PlatformError("Too many files to archive (limit \(Self.maxZipEntries)).", status: 413)
                }
                let mtime = (try? dirURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                rawEntries.append((url: nil, archivePath: archivePrefix + "/", isDir: true, size: 0, mtime: mtime))
                return
            }
            let sorted = children.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for child in sorted {
                let vals = try? child.resourceValues(forKeys: Set(keys))
                if vals?.isSymbolicLink == true { continue } // Avoid symlink loops
                let childArchive = "\(archivePrefix)/\(child.lastPathComponent)"
                if vals?.isDirectory == true {
                    try walkDirectory(child, archivePrefix: childArchive)
                } else if vals?.isRegularFile == true {
                    try appendFile(child, archivePath: childArchive)
                }
            }
        }

        var firstBaseName = "archive"
        for (idx, raw) in rawPaths.enumerated() {
            let normalized = try Self.validateAbsolutePath(raw)
            let url = URL(fileURLWithPath: normalized)
            guard let st = Self.posixStat(at: normalized) else {
                throw PlatformError("Item not found: \(url.lastPathComponent)", status: 404)
            }
            let baseName = normalized == "/" ? "root" : url.lastPathComponent
            if idx == 0 { firstBaseName = baseName }
            let top = uniqueTopName(baseName)
            let mode = st.st_mode & S_IFMT
            if mode == S_IFDIR {
                try walkDirectory(url, archivePrefix: top)
            } else if mode == S_IFREG {
                try appendFile(url, archivePath: top)
            }
        }
        guard !rawEntries.isEmpty else {
            throw PlatformError("No readable files found to archive.", status: 404)
        }
        let rawArchive: String
        if let requestedName, !requestedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawArchive = Self.sanitizeFilename(requestedName)
        } else if rawPaths.count == 1 {
            rawArchive = Self.sanitizeFilename(firstBaseName)
        } else {
            rawArchive = "tailremote-files"
        }
        let archiveName = rawArchive.lowercased().hasSuffix(".zip") ? rawArchive : "\(rawArchive).zip"
        return ZipDownloadPlan.build(archiveName: archiveName, rawEntries: rawEntries)
    }
}
