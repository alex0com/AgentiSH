import Foundation
import Security

/// Moves data from the app's earlier names to the current ones, once, before anything opens it:
/// the `Application Support` folder (database, models, containers), settings in UserDefaults and
/// secrets in the Keychain. Runs at every launch; it only does something on the first launch after
/// an update.
enum LegacyData {
    static let folderName = "LocalAgentShell"
    static let keychainService = "localagent"
    static let defaultsPrefix = "localagent."

    private static let oldFolderName = "agentios"
    private static let oldKeychainService = "agentios"
    private static let oldDefaultsPrefix = "agentios."

    static func migrate() {
        moveSupportFolder()
        moveDefaults()
        moveKeychainItems()
    }

    /// `Application Support/agentios` → `LocalAgentShell`, and its database file with it. The root
    /// filesystem iSH used before projects had containers is deleted on the way.
    private static func moveSupportFolder() {
        let fileManager = FileManager.default
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let old = support.appendingPathComponent(oldFolderName, isDirectory: true)
        let new = support.appendingPathComponent(folderName, isDirectory: true)
        if fileManager.fileExists(atPath: old.path) {
            try? fileManager.removeItem(at: old.appendingPathComponent("rootfs", isDirectory: true))
            if !fileManager.fileExists(atPath: new.path) {
                try? fileManager.moveItem(at: old, to: new)
            }
        }
        for suffix in ["", "-wal", "-shm"] {
            let from = new.appendingPathComponent("\(oldFolderName).sqlite\(suffix)")
            let to = new.appendingPathComponent("\(folderName).sqlite\(suffix)")
            if fileManager.fileExists(atPath: from.path), !fileManager.fileExists(atPath: to.path) {
                try? fileManager.moveItem(at: from, to: to)
            }
        }
    }

    private static func moveDefaults() {
        let defaults = UserDefaults.standard
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(oldDefaultsPrefix) {
            let newKey = defaultsPrefix + key.dropFirst(oldDefaultsPrefix.count)
            if defaults.object(forKey: newKey) == nil {
                defaults.set(value, forKey: newKey)
            }
            defaults.removeObject(forKey: key)
        }
    }

    /// Generic passwords of the old service are copied to the new one, then deleted.
    private static func moveKeychainItems() {
        let find: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: oldKeychainService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(find as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return }
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String else { continue }
            let old: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: oldKeychainService,
                kSecAttrAccount as String: account,
            ]
            var dataQuery = old
            dataQuery[kSecReturnData as String] = true
            dataQuery[kSecMatchLimit as String] = kSecMatchLimitOne
            var data: AnyObject?
            guard SecItemCopyMatching(dataQuery as CFDictionary, &data) == errSecSuccess, let value = data as? Data else { continue }
            let new: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: account,
                kSecValueData as String: value,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecAttrLabel as String: "Local Agent Shell: \(account)",
            ]
            let status = SecItemAdd(new as CFDictionary, nil)
            if status == errSecSuccess || status == errSecDuplicateItem {
                SecItemDelete(old as CFDictionary)
            }
        }
    }
}
