#include "Tailnet.h"
#include "WinFs.h"
#include <windows.h>
#include <shlobj.h>
#include <algorithm>
#include <thread>

namespace tv {
namespace {
struct Handle {
    HANDLE h = nullptr;
    ~Handle() { if (h && h != INVALID_HANDLE_VALUE) CloseHandle(h); }
};

struct ScHandle {
    SC_HANDLE h = nullptr;
    ~ScHandle() { if (h) CloseServiceHandle(h); }
};

std::wstring queryNetBirdServiceBinaryPath() {
    ScHandle scm{OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT)};
    if (!scm.h) return {};
    ScHandle svc{OpenServiceW(scm.h, L"Netbird", SERVICE_QUERY_CONFIG)};
    if (!svc.h) return {};
    DWORD needed = 0;
    if (QueryServiceConfigW(svc.h, nullptr, 0, &needed) ||
        GetLastError() != ERROR_INSUFFICIENT_BUFFER || needed == 0) {
        return {};
    }
    std::vector<BYTE> buf(needed);
    auto* cfg = reinterpret_cast<QUERY_SERVICE_CONFIGW*>(buf.data());
    if (!QueryServiceConfigW(svc.h, cfg, needed, &needed) || !cfg->lpBinaryPathName) {
        return {};
    }
    return cfg->lpBinaryPathName;
}

std::wstring resolveTailscaleExe() {
    PWSTR programFiles = nullptr;
    if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_ProgramFiles, 0, nullptr, &programFiles)) && programFiles) {
        auto exe = fs::join(fs::join(programFiles, L"NetBird"), L"netbird.exe");
        CoTaskMemFree(programFiles);
        if (fs::isRegularFile(exe)) return exe;
    } else if (programFiles) {
        CoTaskMemFree(programFiles);
    }
    auto svcPath = queryNetBirdServiceBinaryPath();
    if (!svcPath.empty() && fs::isRegularFile(svcPath)) return svcPath;
    std::wstring found(MAX_PATH, L'\0');
    DWORD len = SearchPathW(nullptr, L"netbird.exe", nullptr, DWORD(found.size()), found.data(), nullptr);
    if (len > 0 && len < found.size()) {
        found.resize(len);
        if (fs::isRegularFile(found)) return found;
    }
    return {};
}

std::string stripCidr(std::string ip) {
    if (auto slash = ip.find('/'); slash != std::string::npos) ip.resize(slash);
    return ip;
}
} // namespace

bool isTailscaleInstalled() {
    return !resolveTailscaleExe().empty();
}

std::wstring executableDirectory() {
    std::wstring path(32768, L'\0');
    auto n = GetModuleFileNameW(nullptr, path.data(), DWORD(path.size()));
    if (!n || n == path.size()) return {};
    path.resize(n);
    return fs::parentPath(path);
}

bool tailscale(std::wstring args, std::string& output, std::string& err, TailnetErrKind* kindOut) {
    output.clear();
    if (kindOut) *kindOut = TailnetErrKind::None;
    auto fail = [&](TailnetErrKind kind, const char* msg) {
        if (kindOut) *kindOut = kind;
        err = msg;
        return false;
    };
    auto exe = resolveTailscaleExe();
    if (exe.empty())
        return fail(TailnetErrKind::Fatal, "Install NetBird for Windows");
    SECURITY_ATTRIBUTES sa{sizeof(sa), nullptr, TRUE};
    Handle reader, writer;
    if (!CreatePipe(&reader.h, &writer.h, &sa, 0))
        return fail(TailnetErrKind::Fatal, "Cannot create Tailscale pipe");
    SetHandleInformation(reader.h, HANDLE_FLAG_INHERIT, 0);
    STARTUPINFOW si{sizeof(si)};
    si.dwFlags = STARTF_USESTDHANDLES;
    Handle discard{CreateFileW(L"NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                               &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr)};
    si.hStdError = discard.h;
    si.hStdOutput = writer.h;
    PROCESS_INFORMATION pi{};
    auto cmd = L"\"" + exe + L"\" " + args;
    if (!CreateProcessW(exe.c_str(), cmd.data(), nullptr, nullptr, TRUE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi))
        return fail(TailnetErrKind::Fatal, "Install NetBird for Windows");
    Handle proc{pi.hProcess}, thread{pi.hThread};
    CloseHandle(writer.h); writer.h = nullptr;
    auto end = GetTickCount64() + 8000;
    for (;;) {
        DWORD available = 0, read = 0;
        if (!PeekNamedPipe(reader.h, nullptr, 0, nullptr, &available, nullptr)) break;
        if (available) {
            char buf[8192];
            if (!ReadFile(reader.h, buf, std::min<DWORD>(available, sizeof(buf)), &read, nullptr)) break;
            output.append(buf, read);
        } else if (WaitForSingleObject(proc.h, 20) == WAIT_OBJECT_0) {
            // Output can arrive between PeekNamedPipe and the process exiting.
            if (!PeekNamedPipe(reader.h, nullptr, 0, nullptr, &available, nullptr) || !available) break;
        }
        if (GetTickCount64() > end || output.size() > 4 * 1024 * 1024) {
            TerminateProcess(proc.h, 1);
            return fail(TailnetErrKind::Transient, "NetBird timed out");
        }
    }
    WaitForSingleObject(proc.h, 1000);
    DWORD status = 1;
    GetExitCodeProcess(proc.h, &status);
    if (status) return fail(TailnetErrKind::Transient, "NetBird command failed");
    return true;
}

std::string TailnetPeer::activeNetworkPath() const {
    auto trim = [](const std::string& s) -> std::string {
        size_t a = s.find_first_not_of(" \t\r\n");
        if (a == std::string::npos) return {};
        size_t b = s.find_last_not_of(" \t\r\n");
        return s.substr(a, b - a + 1);
    };
    if (!trim(curAddr).empty()) return "direct";
    if (active) {
        if (auto r = trim(relay); !r.empty()) return "relay:" + r;
    }
    return {};
}

TailnetResult readTailnet() {
    TailnetResult out;
    std::string raw;
    if (!tailscale(L"status --json", raw, out.error, &out.errKind)) return out;
    auto stateDoc = JsonDoc::parse(raw);
    auto state = stateDoc.root();
    const std::string daemonStatus = state.isObject() ? state.str("daemonStatus") : std::string{};
    if (daemonStatus == "Starting" || daemonStatus == "Connecting") {
        out.errKind = TailnetErrKind::Transient;
        out.error = "NetBird is reconnecting...";
        return out;
    }
    auto mgmt = state["management"];
    const bool mgmtConnected = mgmt.boolean("connected", false) ||
        (!mgmt.isObject() && mgmt.str() == "Connected");
    if (daemonStatus != "Connected" || !mgmtConnected) {
        out.errKind = TailnetErrKind::Fatal;
        out.error = "Connect to NetBird";
        return out;
    }
    std::string selfIp = stripCidr(state.str("netbirdIp"));
    if (selfIp.empty()) {
        out.errKind = TailnetErrKind::Fatal;
        out.error = "NetBird IPv4 unavailable";
        return out;
    }
    out.net.ip = selfIp;
    out.net.selfIps.push_back(selfIp);
    out.net.authority = selfIp + ":7443";
    state["peers"]["details"].forEachArray([&](JsonVal node) {
        if (!node.isObject()) return;
        std::string name = node.str("fqdn");
        if (name.ends_with('.')) name.pop_back();
        std::string ip = stripCidr(node.str("netbirdIp"));
        TailnetPeer peer;
        peer.id = node.str("publicKey");
        if (peer.id.empty()) peer.id = ip;
        peer.dns = name;
        peer.name = resolvePeerDisplayName(peer.hostName, name);
        peer.curAddr = node.str("CurAddr");
        peer.relay = node.str("Relay");
        peer.lastSeen = node.str("lastStatusUpdate");
        peer.online = true;
        peer.active = node.boolean("Active", false);
        if (!ip.empty()) peer.ips.push_back(std::move(ip));
        const std::string connectionType = node.str("connectionType");
        if (connectionType == "P2P") peer.curAddr = "P2P";
        else if (connectionType == "Relayed") { peer.relay = "NetBird"; peer.active = true; }
        out.net.peers.push_back(std::move(peer));
    });
    return out;
}

bool configureServe(const Tailnet& net, std::string& err, TailnetErrKind* kindOut) {
    return configureServeWith(net, err, kindOut, tailscale);
}
} // namespace tv
