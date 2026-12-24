#include "Transfer.h"
#include "TransferInternal.h"
#include "I18n.h"
#include "TailHTTP.h"
#include "WinFs.h"
#include <shellapi.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <algorithm>
#include <array>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <cwctype>

namespace tv {
namespace {

constexpr size_t kMaxBrowseEntries = 5000;
constexpr size_t kMaxZipEntries = 10000;
constexpr uint64_t kMaxZipBytes = 50ULL * 1024ULL * 1024ULL * 1024ULL;
constexpr uint64_t kZipPlanTtlMs = 10ULL * 60ULL * 1000ULL;
constexpr size_t kMaxZipPlans = 32;

bool knownUserFolder(REFKNOWNFOLDERID id, std::wstring& out) {
    bool isSys = false;
    if (!transfer_detail::isLocalSystemProcess(isSys)) return false;
    HANDLE tok = transfer_detail::querySessionUserToken();
    if (isSys && !tok) return false;
    PWSTR p = nullptr;
    HRESULT hr = SHGetKnownFolderPath(id, 0, tok, &p);
    if (FAILED(hr) && tok && !isSys) {
        hr = SHGetKnownFolderPath(id, 0, nullptr, &p);
    }
    if (tok) CloseHandle(tok);
    if (FAILED(hr) || !p) return false;
    out.assign(p);
    CoTaskMemFree(p);
    return true;
}

int64_t fileTimeToUnixSeconds(const FILETIME& ft) {
    const uint64_t ticks = (static_cast<uint64_t>(ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    constexpr uint64_t kEpochDiff100ns = 116444736000000000ULL;
    if (ticks < kEpochDiff100ns) return 0;
    return static_cast<int64_t>((ticks - kEpochDiff100ns) / 10000000ULL);
}

void dosDateTimeFromFileTime(const FILETIME& ft, uint16_t& dosTime, uint16_t& dosDate) {
    FILETIME localFt{};
    SYSTEMTIME st{};
    if (!FileTimeToLocalFileTime(&ft, &localFt) || !FileTimeToSystemTime(&localFt, &st)) {
        GetLocalTime(&st);
    }
    int year = std::clamp<int>(st.wYear, 1980, 2107);
    int month = std::clamp<int>(st.wMonth, 1, 12);
    int day = std::clamp<int>(st.wDay, 1, 31);
    int hour = std::clamp<int>(st.wHour, 0, 23);
    int minute = std::clamp<int>(st.wMinute, 0, 59);
    int sec2 = std::clamp<int>(st.wSecond / 2, 0, 29);
    dosTime = static_cast<uint16_t>((hour << 11) | (minute << 5) | sec2);
    dosDate = static_cast<uint16_t>(((year - 1980) << 9) | (month << 5) | day);
}

bool validateAbsoluteWinPath(const std::string& rawPath, std::wstring& outNorm, std::string* err, int* httpStatus) {
    auto fail = [&](int code, const char* msg) {
        if (httpStatus) *httpStatus = code;
        if (err) *err = msg;
        return false;
    };
    if (rawPath.empty() || rawPath.size() > 4096) return fail(400, "Invalid path.");
    for (unsigned char c : rawPath) {
        if (c < 0x20 || c == 0x7F) return fail(400, "Invalid path.");
    }
    std::wstring wide = i18n::toWide(rawPath);
    if (wide.size() == 2 && fs::isDriveLetter(wide[0]) && wide[1] == L':') {
        wide.push_back(L'\\');
    }
    if (!fs::isAbsolute(wide)) return fail(400, "Invalid path.");
    outNorm = fs::normalize(wide);
    if (outNorm.empty() || !fs::isAbsolute(outNorm)) return fail(400, "Invalid path.");
    return true;
}

std::string stripBidiUtf8(const std::string& raw) {
    std::wstring w = i18n::toWide(raw);
    w.erase(std::remove_if(w.begin(), w.end(), [](wchar_t ch) {
        return ch == 0x061C || ch == 0x200E || ch == 0x200F ||
               (ch >= 0x202A && ch <= 0x202E) || (ch >= 0x2066 && ch <= 0x2069);
    }), w.end());
    return i18n::toUtf8(w);
}

bool validateSingleWinName(const std::string& rawName, std::wstring& outWide, std::string& outUtf8,
                           std::string* err, int* httpStatus) {
    std::string cleaned = stripBidiUtf8(rawName);
    while (!cleaned.empty() && (cleaned.front() == ' ' || cleaned.front() == '\t')) cleaned.erase(cleaned.begin());
    while (!cleaned.empty() && (cleaned.back() == ' ' || cleaned.back() == '\t')) cleaned.pop_back();
    if (!transfer_path::isValidWindowsSegment(cleaned)) {
        if (httpStatus) *httpStatus = 400;
        if (err) *err = "Invalid file or folder name.";
        return false;
    }
    outUtf8 = std::move(cleaned);
    outWide = i18n::toWide(outUtf8);
    return true;
}

const std::array<uint32_t, 256>& crc32Table() {
    static const std::array<uint32_t, 256> table = [] {
        std::array<uint32_t, 256> t{};
        for (uint32_t i = 0; i < 256; ++i) {
            uint32_t c = i;
            for (int k = 0; k < 8; ++k) {
                c = (c & 1U) ? (0xEDB88320U ^ (c >> 1)) : (c >> 1);
            }
            t[i] = c;
        }
        return t;
    }();
    return table;
}

uint32_t updateCrc32(uint32_t crc, const uint8_t* data, size_t len) {
    const auto& t = crc32Table();
    for (size_t i = 0; i < len; ++i) {
        crc = t[(crc ^ data[i]) & 0xFFU] ^ (crc >> 8);
    }
    return crc;
}

void appendU16(std::vector<uint8_t>& out, uint16_t v) {
    out.push_back(static_cast<uint8_t>(v & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
}

void appendU32(std::vector<uint8_t>& out, uint32_t v) {
    out.push_back(static_cast<uint8_t>(v & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 16) & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 24) & 0xFFU));
}

void appendU64(std::vector<uint8_t>& out, uint64_t v) {
    appendU32(out, static_cast<uint32_t>(v & 0xFFFFFFFFULL));
    appendU32(out, static_cast<uint32_t>((v >> 32) & 0xFFFFFFFFULL));
}

bool emitBytes(const http::Sink& sink, const std::vector<uint8_t>& buf, const std::atomic<bool>* stopFlag) {
    if (buf.empty()) return true;
    http::globalTransferPacer().pace(buf.size(), stopFlag);
    if (stopFlag && stopFlag->load(std::memory_order_relaxed)) return false;
    return sink(reinterpret_cast<const char*>(buf.data()), buf.size());
}

std::string sanitizeArchiveName(const std::string& raw) {
    std::string s = stripBidiUtf8(raw);
    for (char& c : s) {
        unsigned char u = static_cast<unsigned char>(c);
        if (u < 32 || u == 127 || std::strchr("<>:\"/\\|?*", c) != nullptr) c = '_';
    }
    while (!s.empty() && (s.front() == ' ' || s.front() == '.')) s.erase(s.begin());
    while (!s.empty() && (s.back() == ' ' || s.back() == '.')) s.pop_back();
    if (s.empty()) s = "tailremote-files";
    if (s.size() < 4 || _stricmp(s.c_str() + s.size() - 4, ".zip") != 0) s += ".zip";
    return s;
}

} // namespace

bool Transfer::validateBrowseDestination(const std::string& rawDestinationPath, std::wstring& outCanonical,
                                         std::string* err, int* httpStatus) const {
    const std::string decoded = transfer_path::percentDecodeLenient(rawDestinationPath);
    std::wstring norm;
    if (!validateAbsoluteWinPath(decoded, norm, err, httpStatus)) return false;
    DWORD attr = GetFileAttributesW(norm.c_str());
    if (attr == INVALID_FILE_ATTRIBUTES || (attr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        if (httpStatus) *httpStatus = 404;
        if (err) *err = "Destination folder does not exist.";
        return false;
    }
    std::wstring canon = fs::canonicalPath(norm);
    outCanonical = canon.empty() ? norm : std::move(canon);
    return true;
}

std::vector<Transfer::BrowseRoot> Transfer::browseRoots() const {
    transfer_detail::SessionUserImpersonation impersonate(/*requireInService=*/false);
    std::vector<BrowseRoot> roots;
    std::vector<std::wstring> seen;
    auto pushRoot = [&](const char* id, const std::string& label, const std::wstring& path, const char* kind) {
        if (path.empty()) return;
        std::wstring norm = fs::normalize(path);
        if (!fs::isDirectory(norm)) return;
        for (const auto& s : seen) {
            if (_wcsicmp(s.c_str(), norm.c_str()) == 0) return;
        }
        seen.push_back(norm);
        roots.push_back(BrowseRoot{id, label, i18n::toUtf8(norm), kind});
    };

    std::wstring p;
    if (knownUserFolder(FOLDERID_Downloads, p)) pushRoot("downloads", "Downloads", p, "downloads");
    if (knownUserFolder(FOLDERID_Desktop, p)) pushRoot("desktop", "Desktop", p, "desktop");
    if (knownUserFolder(FOLDERID_Documents, p)) pushRoot("documents", "Documents", p, "documents");
    if (knownUserFolder(FOLDERID_Profile, p)) pushRoot("home", "Home", p, "home");

    DWORD mask = GetLogicalDrives();
    for (int i = 0; i < 26; ++i) {
        if ((mask & (1U << i)) == 0) continue;
        wchar_t letter = static_cast<wchar_t>(L'A' + i);
        std::wstring drive;
        drive.push_back(letter);
        drive += L":\\";
        UINT dtype = GetDriveTypeW(drive.c_str());
        if (dtype == DRIVE_UNKNOWN || dtype == DRIVE_NO_ROOT_DIR) continue;
        std::string id = std::string("drive-") + static_cast<char>('a' + i);
        std::string label;
        label.push_back(static_cast<char>('A' + i));
        label += ":\\";
        pushRoot(id.c_str(), label, drive, "drive");
    }
    return roots;
}

bool Transfer::listDirectory(const std::string& rawPath, bool showHidden, BrowseListResult& out,
                             std::string* err, int* httpStatus) const {
    transfer_detail::SessionUserImpersonation impersonate(/*requireInService=*/false);
    std::wstring norm;
    if (!validateAbsoluteWinPath(rawPath, norm, err, httpStatus)) return false;

    DWORD dirAttr = GetFileAttributesW(norm.c_str());
    if (dirAttr == INVALID_FILE_ATTRIBUTES) {
        if (httpStatus) *httpStatus = 404;
        if (err) *err = "Directory not found.";
        return false;
    }
    if ((dirAttr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        if (httpStatus) *httpStatus = 400;
        if (err) *err = "Path is not a directory.";
        return false;
    }

    std::wstring pattern = fs::join(norm, L"*");
    WIN32_FIND_DATAW fd{};
    HANDLE h = FindFirstFileExW(pattern.c_str(), FindExInfoBasic, &fd, FindExSearchNameMatch, nullptr, 0);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD winErr = GetLastError();
        if (winErr != ERROR_FILE_NOT_FOUND && winErr != ERROR_NO_MORE_FILES) {
            if (httpStatus) *httpStatus = (winErr == ERROR_ACCESS_DENIED) ? 403 : 500;
            if (err) *err = (winErr == ERROR_ACCESS_DENIED) ? "Permission denied." : "Could not read directory.";
            return false;
        }
    }

    struct RawEntry {
        std::wstring wideName;
        BrowseEntry entry;
    };
    std::vector<RawEntry> rows;
    if (h != INVALID_HANDLE_VALUE) {
        do {
            if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
            const bool isHidden = (fd.dwFileAttributes & (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM)) != 0 ||
                                  fd.cFileName[0] == L'.';
            if (!showHidden && isHidden) continue;
            const bool isDir = (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
            const uint64_t size = isDir ? 0 : ((static_cast<uint64_t>(fd.nFileSizeHigh) << 32) | fd.nFileSizeLow);
            std::wstring full = fs::join(norm, fd.cFileName);
            BrowseEntry item;
            item.name = i18n::toUtf8(fd.cFileName);
            item.path = i18n::toUtf8(full);
            item.isDir = isDir;
            item.size = size;
            item.modifiedAt = fileTimeToUnixSeconds(fd.ftLastWriteTime);
            item.hidden = isHidden;
            rows.push_back(RawEntry{fd.cFileName, std::move(item)});
        } while (FindNextFileW(h, &fd));
        FindClose(h);
    }

    std::sort(rows.begin(), rows.end(), [](const RawEntry& a, const RawEntry& b) {
        if (a.entry.isDir != b.entry.isDir) return a.entry.isDir;
        return StrCmpLogicalW(a.wideName.c_str(), b.wideName.c_str()) < 0;
    });

    out.path = i18n::toUtf8(norm);
    out.truncated = rows.size() > kMaxBrowseEntries;
    const size_t limit = out.truncated ? kMaxBrowseEntries : rows.size();
    out.entries.clear();
    out.entries.reserve(limit);
    for (size_t i = 0; i < limit; ++i) {
        out.entries.push_back(std::move(rows[i].entry));
    }

    if (fs::isRootPath(norm)) {
        out.parent.clear();
    } else {
        std::wstring parent = fs::parentPath(norm);
        out.parent = (_wcsicmp(parent.c_str(), norm.c_str()) == 0) ? std::string{} : i18n::toUtf8(parent);
    }
    return true;
}

bool Transfer::createBrowseDirectory(const std::string& rawParent, const std::string& rawName,
                                     BrowseEntry& out, std::string* err, int* httpStatus) const {
    transfer_detail::SessionUserImpersonation impersonate(/*requireInService=*/false);
    std::wstring parentNorm;
    if (!validateAbsoluteWinPath(rawParent, parentNorm, err, httpStatus)) return false;
    if (!fs::isDirectory(parentNorm)) {
        if (httpStatus) *httpStatus = 404;
        if (err) *err = "Parent directory not found.";
        return false;
    }
    std::wstring nameW;
    std::string nameUtf8;
    if (!validateSingleWinName(rawName, nameW, nameUtf8, err, httpStatus)) return false;
    std::wstring target = fs::join(parentNorm, nameW);
    if (fs::exists(target)) {
        if (httpStatus) *httpStatus = 409;
        if (err) *err = "A file or folder with that name already exists.";
        return false;
    }
    if (!CreateDirectoryW(target.c_str(), nullptr)) {
        DWORD winErr = GetLastError();
        if (httpStatus) *httpStatus = (winErr == ERROR_ACCESS_DENIED) ? 403 : (winErr == ERROR_ALREADY_EXISTS ? 409 : 500);
        if (err) *err = (winErr == ERROR_ACCESS_DENIED) ? "Permission denied." : "Could not create folder.";
        return false;
    }
    FILETIME nowFt{};
    GetSystemTimeAsFileTime(&nowFt);
    out.name = std::move(nameUtf8);
    out.path = i18n::toUtf8(target);
    out.isDir = true;
    out.size = 0;
    out.modifiedAt = fileTimeToUnixSeconds(nowFt);
    out.hidden = !out.name.empty() && out.name[0] == '.';
    return true;
}

bool Transfer::renameBrowseItem(const std::string& rawPath, const std::string& rawNewName,
                                std::string& outName, std::string& outPath,
                                std::string* err, int* httpStatus) const {
    transfer_detail::SessionUserImpersonation impersonate(/*requireInService=*/false);
    std::wstring srcNorm;
    if (!validateAbsoluteWinPath(rawPath, srcNorm, err, httpStatus)) return false;
    if (fs::isRootPath(srcNorm)) {
        if (httpStatus) *httpStatus = 400;
        if (err) *err = "Cannot rename root directory.";
        return false;
    }
    if (!fs::exists(srcNorm)) {
        if (httpStatus) *httpStatus = 404;
        if (err) *err = "Item not found.";
        return false;
    }
    std::wstring newNameW;
    std::string newNameUtf8;
    if (!validateSingleWinName(rawNewName, newNameW, newNameUtf8, err, httpStatus)) return false;
    std::wstring dst = fs::join(fs::parentPath(srcNorm), newNameW);
    if (_wcsicmp(srcNorm.c_str(), dst.c_str()) != 0 && fs::exists(dst)) {
        if (httpStatus) *httpStatus = 409;
        if (err) *err = "A file or folder with that name already exists.";
        return false;
    }
    if (!MoveFileExW(srcNorm.c_str(), dst.c_str(), 0)) {
        DWORD winErr = GetLastError();
        if (httpStatus) *httpStatus = (winErr == ERROR_ACCESS_DENIED) ? 403 : 500;
        if (err) *err = (winErr == ERROR_ACCESS_DENIED) ? "Permission denied." : "Could not rename item.";
        return false;
    }
    outName = std::move(newNameUtf8);
    outPath = i18n::toUtf8(dst);
    return true;
}

bool Transfer::trashBrowseItems(const std::vector<std::string>& rawPaths, int& deletedOut,
                                std::string* err, int* httpStatus) const {
    deletedOut = 0;
    if (rawPaths.empty() || rawPaths.size() > 256) {
        if (httpStatus) *httpStatus = 400;
        if (err) *err = "Invalid selection.";
        return false;
    }
    transfer_detail::SessionUserImpersonation impersonate(/*requireInService=*/false);
    for (const auto& raw : rawPaths) {
        std::wstring norm;
        if (!validateAbsoluteWinPath(raw, norm, err, httpStatus)) return false;
        if (fs::isRootPath(norm)) {
            if (httpStatus) *httpStatus = 400;
            if (err) *err = "Cannot delete root directory.";
            return false;
        }
        if (!fs::exists(norm)) continue;
        std::wstring doubleNull = norm;
        doubleNull.push_back(L'\0');
        doubleNull.push_back(L'\0');
        SHFILEOPSTRUCTW op{};
        op.wFunc = FO_DELETE;
        op.pFrom = doubleNull.c_str();
        op.fFlags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_NOERRORUI | FOF_SILENT;
        int rc = SHFileOperationW(&op);
        if (rc != 0 || op.fAnyOperationsAborted) {
            if (httpStatus) *httpStatus = (rc == ERROR_ACCESS_DENIED) ? 403 : 500;
            if (err) *err = "Could not move item to Recycle Bin.";
            return false;
        }
        ++deletedOut;
    }
    return true;
}

std::optional<Transfer::OpenedDownload> Transfer::openDownloadByPath(const std::string& rawPath,
                                                                     std::string* err, int* httpStatus) const {
    transfer_detail::SessionUserImpersonation impersonate(/*requireInService=*/false);
    std::wstring norm;
    if (!validateAbsoluteWinPath(rawPath, norm, err, httpStatus)) return std::nullopt;
    constexpr DWORD kShare = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
    constexpr DWORD kFlags = FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN;
    HANDLE h = CreateFileW(norm.c_str(), GENERIC_READ, kShare, nullptr, OPEN_EXISTING, kFlags, nullptr);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD winErr = GetLastError();
        if (httpStatus) *httpStatus = (winErr == ERROR_ACCESS_DENIED) ? 403 : 404;
        if (err) *err = (winErr == ERROR_ACCESS_DENIED) ? "Permission denied." : "File not found.";
        return std::nullopt;
    }
    BY_HANDLE_FILE_INFORMATION info{};
    LARGE_INTEGER sz{};
    if (GetFileType(h) != FILE_TYPE_DISK || !GetFileInformationByHandle(h, &info) ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE)) != 0 ||
        !GetFileSizeEx(h, &sz) || sz.QuadPart < 0) {
        CloseHandle(h);
        if (httpStatus) *httpStatus = 400;
        if (err) *err = "Only regular files can be downloaded directly.";
        return std::nullopt;
    }
    return OpenedDownload{h, i18n::toUtf8(fs::filename(norm)), static_cast<uint64_t>(sz.QuadPart)};
}

bool Transfer::buildZipPlan(const std::vector<std::string>& rawPaths, const std::string& requestedName,
                            ZipPlan& out, std::string* err, int* httpStatus) const {
    if (rawPaths.empty() || rawPaths.size() > 256) {
        if (httpStatus) *httpStatus = 400;
        if (err) *err = "Select at least one file or folder.";
        return false;
    }
    transfer_detail::SessionUserImpersonation impersonate(/*requireInService=*/false);

    struct RawZipItem {
        std::wstring sourcePath;
        std::string archivePath;
        bool isDir = false;
        uint64_t size = 0;
        uint16_t dosTime = 0;
        uint16_t dosDate = 0;
    };
    std::vector<RawZipItem> rawItems;
    std::vector<std::string> usedTop;
    uint64_t totalPayload = 0;

    auto uniqueTop = [&](const std::string& base) -> std::string {
        std::string clean = base.empty() ? "item" : base;
        auto existsTop = [&](const std::string& s) {
            for (const auto& u : usedTop) {
                if (_stricmp(u.c_str(), s.c_str()) == 0) return true;
            }
            return false;
        };
        if (!existsTop(clean)) {
            usedTop.push_back(clean);
            return clean;
        }
        auto dot = clean.rfind('.');
        std::string stem = (dot == std::string::npos || dot == 0) ? clean : clean.substr(0, dot);
        std::string ext = (dot == std::string::npos || dot == 0) ? std::string{} : clean.substr(dot);
        for (int i = 1; i <= 999; ++i) {
            std::string cand = stem + " (" + std::to_string(i) + ")" + ext;
            if (!existsTop(cand)) {
                usedTop.push_back(cand);
                return cand;
            }
        }
        std::string fallback = transfer_detail::randomToken() + "-" + clean;
        usedTop.push_back(fallback);
        return fallback;
    };

    auto pushFile = [&](const std::wstring& fullPath, const std::string& archivePath,
                        uint64_t sz, const FILETIME& ft) -> bool {
        if (rawItems.size() >= kMaxZipEntries) {
            if (httpStatus) *httpStatus = 413;
            if (err) *err = "Too many files to archive.";
            return false;
        }
        if (totalPayload > kMaxZipBytes - sz) {
            if (httpStatus) *httpStatus = 413;
            if (err) *err = "Archive exceeds maximum size limit.";
            return false;
        }
        totalPayload += sz;
        uint16_t dt = 0, dd = 0;
        dosDateTimeFromFileTime(ft, dt, dd);
        rawItems.push_back(RawZipItem{fullPath, archivePath, false, sz, dt, dd});
        return true;
    };

    auto walkDir = [&](const std::wstring& rootDir, const std::string& rootPrefix) -> bool {
        struct Frame {
            std::wstring dir;
            std::string prefix;
        };
        std::vector<Frame> stack;
        stack.push_back(Frame{rootDir, rootPrefix});
        while (!stack.empty()) {
            Frame cur = std::move(stack.back());
            stack.pop_back();
            std::wstring pattern = fs::join(cur.dir, L"*");
            WIN32_FIND_DATAW fd{};
            HANDLE h = FindFirstFileExW(pattern.c_str(), FindExInfoBasic, &fd, FindExSearchNameMatch, nullptr, 0);
            if (h == INVALID_HANDLE_VALUE) continue;
            struct Child {
                std::wstring nameW;
                std::wstring fullPath;
                DWORD attrs = 0;
                uint64_t size = 0;
                FILETIME ft{};
            };
            std::vector<Child> children;
            do {
                if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
                if ((fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
                uint64_t sz = (static_cast<uint64_t>(fd.nFileSizeHigh) << 32) | fd.nFileSizeLow;
                children.push_back(Child{fd.cFileName, fs::join(cur.dir, fd.cFileName), fd.dwFileAttributes, sz, fd.ftLastWriteTime});
            } while (FindNextFileW(h, &fd));
            FindClose(h);

            if (children.empty()) {
                if (rawItems.size() >= kMaxZipEntries) {
                    if (httpStatus) *httpStatus = 413;
                    if (err) *err = "Too many files to archive.";
                    return false;
                }
                FILETIME nowFt{};
                GetSystemTimeAsFileTime(&nowFt);
                uint16_t dt = 0, dd = 0;
                dosDateTimeFromFileTime(nowFt, dt, dd);
                rawItems.push_back(RawZipItem{{}, cur.prefix + "/", true, 0, dt, dd});
                continue;
            }
            std::sort(children.begin(), children.end(), [](const Child& a, const Child& b) {
                return StrCmpLogicalW(a.nameW.c_str(), b.nameW.c_str()) < 0;
            });
            for (auto& ch : children) {
                std::string childArchive = cur.prefix + "/" + i18n::toUtf8(ch.nameW);
                if ((ch.attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
                    stack.push_back(Frame{std::move(ch.fullPath), std::move(childArchive)});
                } else if ((ch.attrs & FILE_ATTRIBUTE_DEVICE) == 0) {
                    if (!pushFile(ch.fullPath, childArchive, ch.size, ch.ft)) return false;
                }
            }
        }
        return true;
    };

    std::string firstBase = "tailremote-files";
    for (size_t i = 0; i < rawPaths.size(); ++i) {
        std::wstring norm;
        if (!validateAbsoluteWinPath(rawPaths[i], norm, err, httpStatus)) return false;
        WIN32_FILE_ATTRIBUTE_DATA data{};
        if (!GetFileAttributesExW(norm.c_str(), GetFileExInfoStandard, &data)) {
            if (httpStatus) *httpStatus = 404;
            if (err) *err = "Item not found.";
            return false;
        }
        std::string base = fs::isRootPath(norm) ? std::string("drive-") + static_cast<char>(norm[0]) : i18n::toUtf8(fs::filename(norm));
        if (i == 0) firstBase = base;
        std::string top = uniqueTop(base);
        if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            if (!walkDir(norm, top)) return false;
        } else if ((data.dwFileAttributes & FILE_ATTRIBUTE_DEVICE) == 0) {
            uint64_t sz = (static_cast<uint64_t>(data.nFileSizeHigh) << 32) | data.nFileSizeLow;
            if (!pushFile(norm, top, sz, data.ftLastWriteTime)) return false;
        }
    }
    if (rawItems.empty()) {
        if (httpStatus) *httpStatus = 404;
        if (err) *err = "No readable files found to archive.";
        return false;
    }

    out = ZipPlan{};
    out.archiveName = sanitizeArchiveName(!requestedName.empty() ? requestedName : (rawPaths.size() == 1 ? firstBase : "tailremote-files"));
    out.createdAtMs = GetTickCount64();
    out.entries.reserve(rawItems.size());

    uint64_t offset = 0;
    bool needZip64Archive = rawItems.size() >= 0xFFFFU;
    for (auto& r : rawItems) {
        const uint64_t nameLen = r.archivePath.size();
        const bool isZip64Entry = r.size >= 0xFFFFFFFFULL || offset >= 0xFFFFFFFFULL;
        if (isZip64Entry) needZip64Archive = true;
        ZipEntry e;
        e.sourcePath = std::move(r.sourcePath);
        e.archivePath = std::move(r.archivePath);
        e.isDirectory = r.isDir;
        e.size = r.isDir ? 0 : r.size;
        e.dosTime = r.dosTime;
        e.dosDate = r.dosDate;
        e.isZip64Entry = isZip64Entry;
        out.entries.push_back(std::move(e));
        const uint64_t localExtra = (!r.isDir && isZip64Entry) ? 20ULL : 0ULL;
        offset += 30ULL + nameLen + localExtra;
        if (!r.isDir) offset += r.size + (isZip64Entry ? 24ULL : 16ULL);
    }
    if (offset >= 0xFFFFFFFFULL) needZip64Archive = true;

    const uint64_t cdOffset = offset;
    uint64_t cdSize = 0;
    uint64_t scanOffset = 0;
    for (const auto& e : out.entries) {
        const uint64_t nameLen = e.archivePath.size();
        const uint64_t localExtra = (!e.isDirectory && e.isZip64Entry) ? 20ULL : 0ULL;
        const bool needsSize64 = !e.isDirectory && e.isZip64Entry;
        const bool needsOffset64 = scanOffset >= 0xFFFFFFFFULL;
        uint64_t cdExtra = 0;
        if (needsSize64 || needsOffset64) {
            cdExtra = 4ULL + (needsSize64 ? 16ULL : 0ULL) + (needsOffset64 ? 8ULL : 0ULL);
        }
        cdSize += 46ULL + nameLen + cdExtra;
        scanOffset += 30ULL + nameLen + localExtra;
        if (!e.isDirectory) scanOffset += e.size + (e.isZip64Entry ? 24ULL : 16ULL);
    }
    if (cdSize >= 0xFFFFFFFFULL || cdOffset >= 0xFFFFFFFFULL) needZip64Archive = true;

    out.useZip64Archive = needZip64Archive;
    out.totalSize = cdOffset + cdSize + 22ULL + (needZip64Archive ? 76ULL : 0ULL);
    return true;
}

std::string Transfer::storeZipPlan(ZipPlan plan) const {
    const std::string token = transfer_detail::randomToken();
    const uint64_t nowMs = GetTickCount64();
    std::lock_guard lock(zipPlansMutex_);
    std::erase_if(zipPlans_, [&](const auto& kv) { return nowMs > kv.second.createdAtMs && (nowMs - kv.second.createdAtMs) > kZipPlanTtlMs; });
    while (zipPlans_.size() >= kMaxZipPlans) {
        zipPlans_.erase(zipPlans_.begin());
    }
    zipPlans_.emplace_back(token, std::move(plan));
    return token;
}

std::optional<Transfer::ZipPlan> Transfer::lookupZipPlan(const std::string& token) const {
    const uint64_t nowMs = GetTickCount64();
    std::lock_guard lock(zipPlansMutex_);
    for (auto it = zipPlans_.begin(); it != zipPlans_.end(); ++it) {
        if (it->first == token) {
            if (nowMs > it->second.createdAtMs && (nowMs - it->second.createdAtMs) > kZipPlanTtlMs) {
                zipPlans_.erase(it);
                return std::nullopt;
            }
            return it->second;
        }
    }
    return std::nullopt;
}

bool Transfer::streamZipPlan(const ZipPlan& plan, const http::Sink& sink, const std::atomic<bool>* stopFlag) {
    transfer_detail::SessionUserImpersonation impersonate(/*requireInService=*/false);
    struct CdRec {
        size_t idx = 0;
        uint32_t crc32 = 0;
        uint64_t localOffset = 0;
    };
    std::vector<CdRec> cdRecs;
    cdRecs.reserve(plan.entries.size());
    std::vector<uint8_t> buf;
    buf.reserve(65536);
    std::vector<uint8_t> ioBuf(65536);
    uint64_t offset = 0;

    for (size_t idx = 0; idx < plan.entries.size(); ++idx) {
        if (stopFlag && stopFlag->load(std::memory_order_relaxed)) return false;
        const auto& e = plan.entries[idx];
        const uint64_t localOffset = offset;
        const uint16_t nameLen = static_cast<uint16_t>(e.archivePath.size());
        const bool useDataDesc = !e.isDirectory;
        const uint16_t flags = useDataDesc ? 0x0808U : 0x0800U;
        const uint16_t versionNeeded = (!e.isDirectory && e.isZip64Entry) ? 45U : 20U;
        const uint16_t localExtra = (!e.isDirectory && e.isZip64Entry) ? 20U : 0U;

        buf.clear();
        appendU32(buf, 0x04034B50U);
        appendU16(buf, versionNeeded);
        appendU16(buf, flags);
        appendU16(buf, 0U); // STORE
        appendU16(buf, e.dosTime);
        appendU16(buf, e.dosDate);
        appendU32(buf, 0U);
        if (!e.isDirectory && e.isZip64Entry) {
            appendU32(buf, 0xFFFFFFFFU);
            appendU32(buf, 0xFFFFFFFFU);
        } else {
            appendU32(buf, 0U);
            appendU32(buf, 0U);
        }
        appendU16(buf, nameLen);
        appendU16(buf, localExtra);
        buf.insert(buf.end(), e.archivePath.begin(), e.archivePath.end());
        if (localExtra > 0) {
            appendU16(buf, 0x0001U);
            appendU16(buf, 16U);
            appendU64(buf, 0ULL);
            appendU64(buf, 0ULL);
        }
        if (!emitBytes(sink, buf, stopFlag)) return false;
        offset += buf.size();

        uint32_t crc = 0;
        if (!e.isDirectory) {
            uint32_t runningCrc = 0xFFFFFFFFU;
            if (e.size > 0) {
                constexpr DWORD kShare = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
                HANDLE h = CreateFileW(e.sourcePath.c_str(), GENERIC_READ, kShare, nullptr, OPEN_EXISTING,
                                       FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
                if (h == INVALID_HANDLE_VALUE) return false;
                uint64_t remaining = e.size;
                while (remaining > 0) {
                    if (stopFlag && stopFlag->load(std::memory_order_relaxed)) {
                        CloseHandle(h);
                        return false;
                    }
                    DWORD toRead = static_cast<DWORD>(std::min<uint64_t>(ioBuf.size(), remaining));
                    DWORD got = 0;
                    if (!ReadFile(h, ioBuf.data(), toRead, &got, nullptr) || got == 0) {
                        CloseHandle(h);
                        return false;
                    }
                    runningCrc = updateCrc32(runningCrc, ioBuf.data(), got);
                    http::globalTransferPacer().pace(got, stopFlag);
                    if (!sink(reinterpret_cast<const char*>(ioBuf.data()), got)) {
                        CloseHandle(h);
                        return false;
                    }
                    remaining -= got;
                    offset += got;
                }
                CloseHandle(h);
            }
            crc = runningCrc ^ 0xFFFFFFFFU;

            buf.clear();
            appendU32(buf, 0x08074B50U);
            appendU32(buf, crc);
            if (e.isZip64Entry) {
                appendU64(buf, e.size);
                appendU64(buf, e.size);
            } else {
                appendU32(buf, static_cast<uint32_t>(e.size));
                appendU32(buf, static_cast<uint32_t>(e.size));
            }
            if (!emitBytes(sink, buf, stopFlag)) return false;
            offset += buf.size();
        }
        cdRecs.push_back(CdRec{idx, crc, localOffset});
    }

    const uint64_t cdOffset = offset;
    buf.clear();
    for (const auto& rec : cdRecs) {
        const auto& e = plan.entries[rec.idx];
        const uint16_t nameLen = static_cast<uint16_t>(e.archivePath.size());
        const bool useDataDesc = !e.isDirectory;
        const uint16_t flags = useDataDesc ? 0x0808U : 0x0800U;
        const bool needsSize64 = !e.isDirectory && e.isZip64Entry;
        const bool needsOffset64 = rec.localOffset >= 0xFFFFFFFFULL;
        const uint16_t versionNeeded = (needsSize64 || needsOffset64) ? 45U : 20U;
        std::vector<uint8_t> extra;
        if (needsSize64 || needsOffset64) {
            uint16_t payloadLen = static_cast<uint16_t>((needsSize64 ? 16U : 0U) + (needsOffset64 ? 8U : 0U));
            appendU16(extra, 0x0001U);
            appendU16(extra, payloadLen);
            if (needsSize64) {
                appendU64(extra, e.size);
                appendU64(extra, e.size);
            }
            if (needsOffset64) {
                appendU64(extra, rec.localOffset);
            }
        }
        appendU32(buf, 0x02014B50U);
        appendU16(buf, 0x032DU);
        appendU16(buf, versionNeeded);
        appendU16(buf, flags);
        appendU16(buf, 0U); // STORE
        appendU16(buf, e.dosTime);
        appendU16(buf, e.dosDate);
        appendU32(buf, rec.crc32);
        appendU32(buf, needsSize64 ? 0xFFFFFFFFU : static_cast<uint32_t>(e.size));
        appendU32(buf, needsSize64 ? 0xFFFFFFFFU : static_cast<uint32_t>(e.size));
        appendU16(buf, nameLen);
        appendU16(buf, static_cast<uint16_t>(extra.size()));
        appendU16(buf, 0U);
        appendU16(buf, 0U);
        appendU16(buf, 0U);
        appendU32(buf, e.isDirectory ? ((0040755U << 16) | 0x10U) : (0100644U << 16));
        appendU32(buf, needsOffset64 ? 0xFFFFFFFFU : static_cast<uint32_t>(rec.localOffset));
        buf.insert(buf.end(), e.archivePath.begin(), e.archivePath.end());
        buf.insert(buf.end(), extra.begin(), extra.end());

        if (buf.size() >= 65536) {
            if (!emitBytes(sink, buf, stopFlag)) return false;
            offset += buf.size();
            buf.clear();
        }
    }
    if (!buf.empty()) {
        if (!emitBytes(sink, buf, stopFlag)) return false;
        offset += buf.size();
        buf.clear();
    }
    const uint64_t cdSize = offset - cdOffset;
    const uint64_t count64 = cdRecs.size();
    if (plan.useZip64Archive) {
        const uint64_t zip64EocdOffset = offset;
        appendU32(buf, 0x06064B50U);
        appendU64(buf, 44ULL);
        appendU16(buf, 0x032DU);
        appendU16(buf, 45U);
        appendU32(buf, 0U);
        appendU32(buf, 0U);
        appendU64(buf, count64);
        appendU64(buf, count64);
        appendU64(buf, cdSize);
        appendU64(buf, cdOffset);
        appendU32(buf, 0x07064B50U);
        appendU32(buf, 0U);
        appendU64(buf, zip64EocdOffset);
        appendU32(buf, 1U);
    }
    appendU32(buf, 0x06054B50U);
    appendU16(buf, 0U);
    appendU16(buf, 0U);
    const uint16_t count16 = count64 >= 0xFFFFULL ? 0xFFFFU : static_cast<uint16_t>(count64);
    appendU16(buf, count16);
    appendU16(buf, count16);
    appendU32(buf, cdSize >= 0xFFFFFFFFULL ? 0xFFFFFFFFU : static_cast<uint32_t>(cdSize));
    appendU32(buf, cdOffset >= 0xFFFFFFFFULL ? 0xFFFFFFFFU : static_cast<uint32_t>(cdOffset));
    appendU16(buf, 0U);
    return emitBytes(sink, buf, stopFlag);
}

} // namespace tv
