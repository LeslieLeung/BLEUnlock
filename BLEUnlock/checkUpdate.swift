import Cocoa

private let KEY = "lastUpdateCheck"
private let INTERVAL = 24.0 * 60 * 60
private let updateStateLock = NSLock()
private var notified = false
private var lastCheckAt = UserDefaults.standard.double(forKey: KEY)
private let releasesURL = URL(string: "https://api.github.com/repos/Skyearn/BLEUnlock/releases/latest")!
private let autoCheckUpdatesKey = "autoCheckUpdates"
private let pendingUpdateVersionKey = "pendingUpdateVersion"
private let pendingUpdateDownloadURLKey = "pendingUpdateDownloadURL"
private let pendingUpdateReleaseURLKey = "pendingUpdateReleaseURL"

enum UpdateCheckResult {
    case available(version: String, downloadURL: URL?, releaseURL: URL)
    case upToDate
    case failure(String)
}

struct PendingUpdate {
    let version: String
    let downloadURL: URL?
    let releaseURL: URL
}

private struct ReleaseAsset {
    let name: String
    let downloadURL: URL
}

private struct ReleaseInfo {
    let version: String
    let releaseURL: URL
    let assets: [ReleaseAsset]
}

func checkUpdate(force: Bool = false, completion: ((UpdateCheckResult) -> Void)? = nil) {
    if !force {
        guard automaticUpdateChecksEnabled() else { return }
        let now = Date().timeIntervalSince1970
        updateStateLock.lock()
        let shouldCheck = !notified && (now - lastCheckAt >= INTERVAL)
        updateStateLock.unlock()
        guard shouldCheck else { return }
    }
    doCheckUpdate(force: force, completion: completion)
}

func automaticUpdateChecksEnabled() -> Bool {
    let prefs = UserDefaults.standard
    if prefs.object(forKey: autoCheckUpdatesKey) == nil {
        return true
    }
    return prefs.bool(forKey: autoCheckUpdatesKey)
}

func pendingUpdate() -> PendingUpdate? {
    let prefs = UserDefaults.standard
    guard automaticUpdateChecksEnabled(),
          let version = prefs.string(forKey: pendingUpdateVersionKey),
          let releaseURLString = prefs.string(forKey: pendingUpdateReleaseURLKey),
          let releaseURL = URL(string: releaseURLString) else {
        return nil
    }

    if let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
       !isVersionNewer(version, than: currentVersion) {
        clearPendingUpdate()
        return nil
    }

    let downloadURL = prefs.string(forKey: pendingUpdateDownloadURLKey).flatMap(URL.init(string:))
    return PendingUpdate(version: version, downloadURL: downloadURL, releaseURL: releaseURL)
}

func savePendingUpdate(version: String, downloadURL: URL?, releaseURL: URL) {
    let prefs = UserDefaults.standard
    prefs.set(version, forKey: pendingUpdateVersionKey)
    prefs.set(releaseURL.absoluteString, forKey: pendingUpdateReleaseURLKey)
    if let downloadURL {
        prefs.set(downloadURL.absoluteString, forKey: pendingUpdateDownloadURLKey)
    } else {
        prefs.removeObject(forKey: pendingUpdateDownloadURLKey)
    }
}

func clearPendingUpdate() {
    let prefs = UserDefaults.standard
    prefs.removeObject(forKey: pendingUpdateVersionKey)
    prefs.removeObject(forKey: pendingUpdateDownloadURLKey)
    prefs.removeObject(forKey: pendingUpdateReleaseURLKey)
}

private func doCheckUpdate(force: Bool, completion: ((UpdateCheckResult) -> Void)? = nil) {
    var request = URLRequest(url: releasesURL)
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    let task = URLSession.shared.dataTask(with: request) { data, _, error in
        if let error {
            completion?(.failure(error.localizedDescription))
            return
        }

        guard let data else {
            completion?(.failure("No response data"))
            return
        }

        guard let releaseInfo = parseReleaseInfo(from: data) else {
            completion?(.failure("Invalid GitHub release response"))
            return
        }

        let now = Date().timeIntervalSince1970
        updateStateLock.lock()
        lastCheckAt = now
        updateStateLock.unlock()
        UserDefaults.standard.set(now, forKey: KEY)
        let result = compareVersions(releaseInfo: releaseInfo, shouldNotify: !force)
        completion?(result)
    }
    task.resume()
}

private func parseReleaseInfo(from data: Data) -> ReleaseInfo? {
    guard let json = try? JSONSerialization.jsonObject(with: data),
          let dict = json as? [String: Any],
          let version = dict["tag_name"] as? String,
          let htmlURLString = dict["html_url"] as? String,
          let releaseURL = URL(string: htmlURLString) else {
        return nil
    }

    let assets = (dict["assets"] as? [[String: Any]] ?? []).compactMap { assetDict -> ReleaseAsset? in
        guard let name = assetDict["name"] as? String,
              let downloadURLString = assetDict["browser_download_url"] as? String,
              let downloadURL = URL(string: downloadURLString) else {
            return nil
        }
        return ReleaseAsset(name: name, downloadURL: downloadURL)
    }

    return ReleaseInfo(version: version, releaseURL: releaseURL, assets: assets)
}

private func normalizedVersion(_ version: String) -> String {
    let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.lowercased().hasPrefix("v") {
        return String(trimmed.dropFirst())
    }
    return trimmed
}

private func parseVersion(_ version: String) -> (core: [Int], prerelease: String?)? {
    let normalized = normalizedVersion(version)
    let withoutBuild = normalized.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? normalized
    let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
    guard let corePart = parts.first, !corePart.isEmpty else { return nil }
    let coreComponents = corePart.split(separator: ".").map { Int($0) }
    guard !coreComponents.isEmpty, coreComponents.allSatisfy({ $0 != nil }) else { return nil }
    let prerelease = parts.count > 1 ? String(parts[1]) : nil
    return (coreComponents.compactMap { $0 }, prerelease)
}

func isVersionNewer(_ candidate: String, than current: String) -> Bool {
    if let candidateParsed = parseVersion(candidate), let currentParsed = parseVersion(current) {
        let count = max(candidateParsed.core.count, currentParsed.core.count)
        for index in 0..<count {
            let candidateValue = index < candidateParsed.core.count ? candidateParsed.core[index] : 0
            let currentValue = index < currentParsed.core.count ? currentParsed.core[index] : 0
            if candidateValue != currentValue {
                return candidateValue > currentValue
            }
        }
        switch (candidateParsed.prerelease, currentParsed.prerelease) {
        case (nil, nil):
            return false
        case (nil, .some):
            return true
        case (.some, nil):
            return false
        case (.some(let candidatePre), .some(let currentPre)):
            return candidatePre.compare(currentPre, options: .numeric) == .orderedDescending
        }
    }
    return normalizedVersion(candidate).compare(normalizedVersion(current), options: .numeric) == .orderedDescending
}

private func compareVersions(releaseInfo: ReleaseInfo, shouldNotify: Bool) -> UpdateCheckResult {
    guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
        return .failure("Missing app version")
    }

    if isVersionNewer(releaseInfo.version, than: version) {
        if shouldNotify {
            updateStateLock.lock()
            let shouldDeliverNotification = !notified
            notified = true
            updateStateLock.unlock()
            if shouldDeliverNotification {
                DispatchQueue.main.async {
                    notifyUpdateAvailable()
                }
            }
        }
        return .available(version: releaseInfo.version,
                          downloadURL: latestDMGDownloadURL(from: releaseInfo.assets),
                          releaseURL: releaseInfo.releaseURL)
    }

    return .upToDate
}

private func latestDMGDownloadURL(from assets: [ReleaseAsset]) -> URL? {
    assets.first {
        $0.name.lowercased().hasSuffix(".dmg")
    }?.downloadURL
}
