import AppKit
import IOKit

@MainActor
final class HostController {
    static let localDeviceType: String = {
        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if battery != IO_OBJECT_NULL {
            IOObjectRelease(battery)
            return "laptop"
        }
        return "desktop"
    }()
    let displays: PlatformDisplays
    let transfer = PlatformTransfer()
    let dropProbe = DropTargetProbe()
    var nativeFileDrag = NativeFileDrag()

    init(displays: PlatformDisplays? = nil) {
        self.displays = displays ?? PlatformDisplays()
    }
    lazy var pasteAtAction: @MainActor (_ normX: Double, _ normY: Double, _ displayID: CGDirectDisplayID) async -> Bool = { [weak self] normX, normY, displayID in
        guard let self else { return false }
        return await self.dropProbe.pasteAt(normX: normX, normY: normY, displayID: displayID)
    }
    var deviceName: String { Host.current().localizedName ?? "Mac" }
    var access: TSAccess?
    var peersDiscoverer: (@Sendable ([TSAccess.Node]) async throws -> [[String: Any]])?
    var networkError: String?
    var displayError: String?
    var directConfig: DirectNetworkConfig = SettingsStore.loadDirectNetwork()
    private var directListening = false
    var directError: String?
    var onDirectConfigChanged: ((DirectNetworkConfig, @escaping @MainActor (Error?) -> Void) -> Void)?
    private var directUpdating = false
    private var directWaiters: [@MainActor () -> Void] = []
    var restoreTask: Task<Void, Never>?
    private var restoreTaskID: UInt64 = 0
    var displayRestoreDelay: Duration = .seconds(3)
    lazy var media: MediaEngine = {
        let engine = MediaEngine()
        engine.onAllSessionsClosed = { [weak self] in
            self?.scheduleDisplayRestore()
        }
        engine.onSessionCountChanged = { [weak self] count in
            if count > 0 { self?.cancelDisplayRestore() }
            self?.transfer.setWatching(count > 0)
        }
        transfer.onClipboardEvent = { [weak engine] frame in
            engine?.broadcastBinary(frame)
        }
        AppUpdater.shared.onStateChanged = { [weak engine] update in
            if let frame = BinaryControlFrame.encodeHostUpdate(from: update) {
                engine?.broadcastBinary(frame)
            }
        }
        return engine
    }()

    private func cancelDisplayRestore() {
        restoreTask?.cancel()
    }

    func waitForCancelledDisplayRestore() async {
        while let task = restoreTask {
            task.cancel()
            await task.value
        }
    }

    func scheduleDisplayRestore() {
        let previous = restoreTask
        previous?.cancel()
        restoreTaskID &+= 1
        let id = restoreTaskID
        let delay = displayRestoreDelay
        restoreTask = Task { @MainActor [weak self] in
            defer {
                if self?.restoreTaskID == id { self?.restoreTask = nil }
            }
            if let previous { await previous.value }
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.restoreTaskID == id, self.media.sessionCount == 0 else { return }
            await self.displays.restoreMatchedModes()
        }
    }

    @inline(never)
    private func buildNextDirectConfig(enabled: Bool?, port: UInt16?, rotateToken: Bool) throws -> DirectNetworkConfig {
        var next = directConfig
        if let enabled { next.enabled = enabled }
        if let port {
            guard DirectNetworkConfig.isValidPort(port) else {
                throw PlatformError("Direct port must be between 1024 and 65535 (excluding 7443 and 17581).", status: 400)
            }
            next.port = port
        }
        if rotateToken || (next.enabled && next.token.isEmpty) {
            next.token = DirectNetworkConfig.generateToken()
        }
        return next
    }

    func updateDirect(
        enabled: Bool? = nil,
        port: UInt16? = nil,
        rotateToken: Bool = false,
        completion: @escaping @MainActor (Result<DirectNetworkConfig, Error>) -> Void
    ) {
        if directUpdating {
            directWaiters.append { [weak self] in
                guard let self else {
                    completion(.failure(PlatformError("Host unavailable.", status: 500)))
                    return
                }
                self.runUpdateDirect(enabled: enabled, port: port, rotateToken: rotateToken, completion: completion)
            }
            return
        }
        directUpdating = true
        runUpdateDirect(enabled: enabled, port: port, rotateToken: rotateToken, completion: completion)
    }

    private func finishDirectUpdate() {
        if directWaiters.isEmpty {
            directUpdating = false
        } else {
            let next = directWaiters.removeFirst()
            next()
        }
    }

    private func runUpdateDirect(
        enabled: Bool?,
        port: UInt16?,
        rotateToken: Bool,
        completion: @escaping @MainActor (Result<DirectNetworkConfig, Error>) -> Void
    ) {
        let next: DirectNetworkConfig
        do {
            next = try buildNextDirectConfig(enabled: enabled, port: port, rotateToken: rotateToken)
        } catch {
            directError = error.localizedDescription
            finishDirectUpdate()
            completion(.failure(error))
            return
        }
        let applySave: @MainActor (Error?) -> Void = { [weak self] changeError in
            guard let self else {
                completion(.failure(changeError ?? PlatformError("Host unavailable.", status: 500)))
                return
            }
            if let changeError {
                self.directError = changeError.localizedDescription
                self.finishDirectUpdate()
                completion(.failure(changeError))
                return
            }
            do {
                try SettingsStore.saveDirectNetwork(next)
                if !next.enabled || next.token != self.directConfig.token {
                    self.media.endDirectViewers()
                }
                self.directListening = next.enabled
                self.directConfig = next
                self.directError = nil
                self.finishDirectUpdate()
                completion(.success(next))
            } catch {
                let saveError = error
                let rollbackDone: @MainActor (Error?) -> Void = { [weak self] _ in
                    self?.directError = saveError.localizedDescription
                    self?.finishDirectUpdate()
                    completion(.failure(saveError))
                }
                if let onChanged = self.onDirectConfigChanged {
                    onChanged(self.directConfig, rollbackDone)
                } else {
                    rollbackDone(nil)
                }
            }
        }
        if let onChanged = onDirectConfigChanged {
            onChanged(next, applySave)
        } else {
            applySave(nil)
        }
    }

    func directStatusPayload(includeToken: Bool) -> [String: Any] {
        let ifaces = DirectNetwork.interfaces()
        let addresses = ifaces.map { iface -> [String: Any] in
            var row: [String: Any] = [
                "interface": iface.name,
                "address": iface.address,
                "label": iface.label,
                "url": DirectNetwork.baseURL(ip: iface.address, port: directConfig.port)
            ]
            if includeToken && !directConfig.token.isEmpty {
                row["shareUrl"] = DirectNetwork.shareURL(ip: iface.address, port: directConfig.port, token: directConfig.token)
                row["qrUrl"] = DirectNetwork.qrURL(ip: iface.address, port: directConfig.port, token: directConfig.token)
            }
            return row
        }
        var payload: [String: Any] = [
            "enabled": directConfig.enabled,
            "listening": directListening,
            "port": Int(directConfig.port),
            "addresses": addresses
        ]
        if let directError { payload["error"] = directError }
        if includeToken && !directConfig.token.isEmpty {
            payload["token"] = directConfig.token
            payload["urls"] = ifaces.map { DirectNetwork.shareURL(ip: $0.address, port: directConfig.port, token: directConfig.token) }
        }
        return payload
    }

    func isSameDeviceRequest(_ req: HostRequest) -> Bool {
        if req.local { return true }
        if req.direct { return false }
        return req.clientIP.map { access?.addresses.contains($0) == true } == true
    }

    func handle(_ req: HostRequest) async -> HostResponse {
        do {
            if let syncPayload = try handleSyncRoute(req) {
                return try .json(syncPayload)
            }
            let response: Any
            switch (req.method, req.path) {
            case ("GET", "/api/status"):
                let system = await PlatformStatusCache.shared.snapshot()
                let sessions = await media.sessionSummaries()
                response = buildStatusPayload(req, sessions: sessions, system: system)
            case ("GET", "/api/peers"):
                guard !req.direct else { throw PlatformError("Tailnet access required.", status: 403) }
                guard let access, access.online else {
                    response = [[String: Any]]()
                    break
                }
                if let peersDiscoverer {
                    response = try await peersDiscoverer(access.peers)
                } else {
                    response = try await PeerDiscovery.discoverJSONPayload(nodes: access.peers)
                }
            case ("POST", "/api/wake"):
                response = try await handleWake(req)
            case ("POST", "/api/update/check"):
                guard req.local else { throw PlatformError("Local access required.", status: 403) }
                let checkError: String? = await withCheckedContinuation { cont in
                    AppUpdater.shared.checkForUpdates(manual: true, showAlerts: false) { cont.resume(returning: $0) }
                }
                var payload: [String: Any] = ["ok": checkError == nil, "update": AppUpdater.shared.remoteStatusPayload()]
                if let checkError { payload["error"] = checkError }
                response = payload
            case ("POST", "/api/direct"):
                let parsed = try parseDirectPost(req)
                _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<DirectNetworkConfig, Error>) in
                    updateDirect(enabled: parsed.enabled, port: parsed.port, rotateToken: parsed.rotateToken) { cont.resume(with: $0) }
                }
                response = directStatusPayload(includeToken: true)
            case ("POST", "/api/offer"):
                response = try await handleOffer(req)
            case ("POST", let p) where p.hasPrefix("/api/sessions/"):
                response = try await handleSessionPost(req)
            case ("GET", let p) where p.hasPrefix("/api/sessions/") && p.hasSuffix("/stats"):
                let path = p.split(separator: "/")
                guard path.count == 4 else {
                    throw PlatformError("Session closed.", status: 404)
                }
                let sessionID = String(path[2])
                try authorizeSessionAccess(req, sessionID: sessionID)
                guard let stats = await media.stats(sessionID: sessionID) else {
                    throw PlatformError("Session closed.", status: 404)
                }
                response = stats
            case ("GET", "/api/files/roots"):
                let t = transfer
                let data = try await HTTPFileIO.run { try JSONSerialization.data(withJSONObject: t.browseRoots()) }
                return HostResponse(status: 200, type: "application/json", body: data)
            case ("GET", "/api/files/list"):
                guard let path = req.query["path"], !path.isEmpty else {
                    throw PlatformError("Missing path.", status: 400)
                }
                let showHidden = req.query["hidden"] == "1" || req.query["hidden"]?.lowercased() == "true"
                let t = transfer
                let data = try await HTTPFileIO.run {
                    try JSONSerialization.data(withJSONObject: try t.listDirectory(path: path, showHidden: showHidden))
                }
                return HostResponse(status: 200, type: "application/json", body: data)
            case ("GET", "/api/files/download"):
                guard let path = req.query["path"], !path.isEmpty else {
                    throw PlatformError("File is no longer available.", status: 404)
                }
                let t = transfer
                let (url, name) = try await HTTPFileIO.run { try t.resolveBrowseDownload(path: path) }
                let fileBody: HTTPFileBody
                do {
                    fileBody = try await HTTPFileIO.run { try HTTPFileBody(url: url) }
                } catch {
                    throw PlatformError("Could not open file for download.", status: 403)
                }
                return HostResponse(
                    status: 200,
                    headers: HostResponse.attachmentHeaders(filename: name),
                    file: fileBody
                )
            case ("POST", "/api/files/zip-token"):
                let dict = try JSONObject.decode(req.body)
                guard let paths = dict["paths"] as? [String], !paths.isEmpty else {
                    throw PlatformError("Select at least one file or folder.", status: 400)
                }
                let requestedName = dict["name"] as? String
                let t = transfer
                let plan = try await HTTPFileIO.run { try t.buildZipPlan(paths: paths, requestedName: requestedName) }
                let token = t.storeZipPlan(plan)
                response = [
                    "token": token,
                    "name": plan.archiveName,
                    "size": plan.totalSize
                ]
            case ("GET", "/api/files/download-zip"):
                let t = transfer
                let plan: ZipDownloadPlan
                if let token = req.query["token"], !token.isEmpty {
                    guard let stored = t.zipPlan(for: token) else {
                        throw PlatformError("Archive link expired. Try downloading again.", status: 404)
                    }
                    plan = stored
                } else if let path = req.query["path"], !path.isEmpty {
                    let name = req.query["name"]
                    plan = try await HTTPFileIO.run { try t.buildZipPlan(paths: [path], requestedName: name) }
                } else {
                    throw PlatformError("Missing archive target.", status: 400)
                }
                return HostResponse(
                    status: 200,
                    headers: HostResponse.attachmentHeaders(filename: plan.archiveName, contentType: "application/zip"),
                    stream: plan.makeStreamBody()
                )
            case ("POST", "/api/files/mkdir"):
                let dict = try JSONObject.decode(req.body)
                guard let parent = dict["parent"] as? String, let name = dict["name"] as? String else {
                    throw PlatformError("Missing parent or folder name.", status: 400)
                }
                let t = transfer
                let data = try await HTTPFileIO.run {
                    try JSONSerialization.data(withJSONObject: try t.createBrowseDirectory(parent: parent, name: name))
                }
                return HostResponse(status: 200, type: "application/json", body: data)
            case ("POST", "/api/files/rename"):
                let dict = try JSONObject.decode(req.body)
                guard let path = dict["path"] as? String, let newName = dict["newName"] as? String else {
                    throw PlatformError("Missing path or newName.", status: 400)
                }
                let t = transfer
                let data = try await HTTPFileIO.run {
                    try JSONSerialization.data(withJSONObject: try t.renameBrowseItem(path: path, newName: newName))
                }
                return HostResponse(status: 200, type: "application/json", body: data)
            case ("POST", "/api/files/delete"):
                let dict = try JSONObject.decode(req.body)
                guard let paths = dict["paths"] as? [String], !paths.isEmpty else {
                    throw PlatformError("Select at least one item to delete.", status: 400)
                }
                let t = transfer
                let deleted = try await HTTPFileIO.run { try t.trashBrowseItems(paths: paths) }
                response = ["deleted": deleted]
            case ("GET", "/api/drop-target"), ("POST", "/api/drop-target"):
                response = try await handleDropTarget(req)
            case ("POST", "/api/clipboard"):
                response = try await handleClipboardPost(req)
            case ("POST", "/api/displays"):
                response = try await handleDisplaysPost(req)
            case ("DELETE", let p) where p.hasPrefix("/api/displays/"):
                response = try await handleDisplayDelete(req)
            case ("POST", let p) where p.hasPrefix("/api/displays/") && p.hasSuffix("/mode"):
                response = try await handleDisplayModePost(req)
            default:
                throw PlatformError("Unknown endpoint.", status: 404)
            }
            return try .json(response)
        } catch is ReverseControlActive {
            return .error("Another device is already controlling this host.", status: 409, code: "reverse-control")
        } catch let error as PlatformError {
            return .error(error.localizedDescription, status: error.status)
        } catch {
            return .error(error.localizedDescription, status: 500)
        }
    }

    func wakeablePeersPayload(localLANs: [LANInterface]) -> [[String: Any]] {
        guard !localLANs.isEmpty else { return [] }
        let cached = WakeOnLAN.loadCachedPeers()
        guard !cached.isEmpty else { return [] }
        let peersByID = Dictionary(uniqueKeysWithValues: (access?.peers ?? []).map { ($0.ID, $0) })
        return cached.values
            .compactMap { entry -> [String: Any]? in
                let node = peersByID[entry.id]
                guard node?.Online != true else { return nil }
                guard let matched = entry.lan.first(where: {
                    WakeOnLAN.matchesSubnet(interfaces: localLANs, subnet: $0.subnet, ip: $0.ip)
                }) else { return nil }
                var item: [String: Any] = [
                    "id": entry.id,
                    "name": entry.name,
                    "mac": matched.mac,
                    "broadcast": matched.broadcast,
                    "subnet": matched.subnet
                ]
                if let dt = entry.deviceType, !dt.isEmpty { item["deviceType"] = dt }
                if let rawLastSeen = node?.LastSeen, PeerDiscovery.parseRFC3339(rawLastSeen) != nil {
                    item["lastSeen"] = rawLastSeen
                }
                return item
            }
            .insertionSorted {
                let lhs = ($0["name"] as? String) ?? ""
                let rhs = ($1["name"] as? String) ?? ""
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
    }
}
