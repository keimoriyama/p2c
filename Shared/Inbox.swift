import Foundation
import Security

struct ReceivedCSV: Codable, Identifiable {
    var id = UUID()
    var receivedAt = Date()
    let name: String
    let data: Data
    var isMoneyForwardHistory: Bool?
    var recordedLines: Set<Int>?
}

enum Inbox {
    static let maxBytes = 5 * 1024 * 1024

    static var appGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "SharedCSVGroup") as? String,
              !group.isEmpty else { return nil }
        return group
    }

    private static var keychainGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "CSVKeychainGroup") as? String,
              !group.isEmpty else { return nil }
        return group
    }

    static func receiveShared(_ file: ReceivedCSV) throws {
        if appGroup != nil {
            try store(file)
        } else if let keychainGroup {
            try SharedCSVKeychain(group: keychainGroup).store(file)
        } else {
            throw ImportError.message("共有拡張とアプリの共有設定を確認してください。")
        }
    }

    static func collectSharedFiles() throws {
        guard let keychainGroup else { return }
        try SharedCSVKeychain(group: keychainGroup).collect(into: store)
    }

    private static func moneyForwardHistoryURL() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("MoneyForwardHistory.json")
    }

    static func loadMoneyForwardHistory() throws -> MEHistory {
        let url = try moneyForwardHistoryURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return MEHistory() }
        return try JSONDecoder().decode(MEHistory.self, from: Data(contentsOf: url))
    }

    static func storeMoneyForwardHistory(_ history: MEHistory) throws {
        try JSONEncoder().encode(history).write(to: moneyForwardHistoryURL(), options: [.atomic, .completeFileProtection])
    }

    private static func directory() throws -> URL {
        let container: URL
        if let group = appGroup {
            guard let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
                throw ImportError.message("共有フォルダを開けません。アプリと共有拡張のApp Groups設定を確認してください。")
            }
            container = shared
        } else {
            container = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        }
        let directory = container.appendingPathComponent("CSVInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func readFile(_ url: URL) throws -> Data {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maxBytes else { throw ImportError.message("5 MB以下のCSVを選んでください。") }
        let data = try Data(contentsOf: url)
        guard data.count <= maxBytes else { throw ImportError.message("5 MB以下のCSVを選んでください。") }
        return data
    }

    static func store(_ file: ReceivedCSV) throws {
        let destination = try directory().appendingPathComponent(file.id.uuidString + ".json")
        try JSONEncoder().encode(file).write(to: destination, options: [.atomic, .completeFileProtection])
    }

    static func list() throws -> [ReceivedCSV] {
        let files = try FileManager.default.contentsOfDirectory(at: directory(), includingPropertiesForKeys: nil)
        return try files.filter { $0.pathExtension == "json" }.map {
            try JSONDecoder().decode(ReceivedCSV.self, from: Data(contentsOf: $0))
        }.sorted { $0.receivedAt > $1.receivedAt }
    }

    static func remove(_ file: ReceivedCSV) throws {
        let url = try directory().appendingPathComponent(file.id.uuidString + ".json")
        try FileManager.default.removeItem(at: url)
    }
}

private struct SharedCSVKeychain {
    let group: String
    private let receipts = "PP2MF.CSV.receipts"
    private let partSize = 8 * 1024

    func store(_ file: ReceivedCSV) throws {
        let data = try PropertyListEncoder().encode(file)
        let id = file.id.uuidString
        let service = partsService(id)
        let count = (data.count + partSize - 1) / partSize
        do {
            for index in 0..<count {
                let start = index * partSize
                let end = min(start + partSize, data.count)
                try add(data.subdata(in: start..<end), service: service, account: String(index))
            }
            // Publish the receipt only after all parts are available.
            try add(Data(String(count).utf8), service: receipts, account: id)
        } catch {
            try? delete(service: service)
            throw error
        }
    }

    func collect(into save: (ReceivedCSV) throws -> Void) throws {
        for (id, receipt) in try items(service: receipts) {
            let service = partsService(id)
            let parts = try items(service: service)
            guard let text = String(data: receipt, encoding: .utf8), let count = Int(text),
                  count > 0, count == parts.count else {
                throw ImportError.message("共有されたCSVのデータが不足しています。")
            }
            var data = Data()
            for index in 0..<count {
                guard let part = parts[String(index)] else {
                    throw ImportError.message("共有されたCSVのデータが不足しています。")
                }
                data.append(part)
            }
            let file = try PropertyListDecoder().decode(ReceivedCSV.self, from: data)
            guard file.id.uuidString == id, file.data.count <= Inbox.maxBytes else {
                throw ImportError.message("共有されたCSVを読み込めません。")
            }
            try save(file)
            try delete(service: receipts, account: id)
            try delete(service: service)
        }
    }

    private func partsService(_ id: String) -> String {
        "PP2MF.CSV.parts." + id
    }

    private func query(service: String, account: String? = nil) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: group,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
        if let account { attributes[kSecAttrAccount as String] = account }
        return attributes
    }

    private func add(_ data: Data, service: String, account: String) throws {
        var attributes = query(service: service, account: account)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        try check(SecItemAdd(attributes as CFDictionary, nil))
    }

    private func items(service: String) throws -> [String: Data] {
        var attributes = query(service: service)
        attributes[kSecReturnAttributes as String] = true
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        guard status != errSecItemNotFound else { return [:] }
        try check(status)
        guard let rows = result as? [[String: Any]] else {
            throw ImportError.message("共有されたCSVの一覧を読み込めません。")
        }
        var items: [String: Data] = [:]
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  let data = row[kSecValueData as String] as? Data else {
                throw ImportError.message("共有されたCSVの一覧を読み込めません。")
            }
            items[account] = data
        }
        return items
    }

    private func delete(service: String, account: String? = nil) throws {
        let status = SecItemDelete(query(service: service, account: account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw ImportError.message("共有されたCSVをアプリに渡せませんでした（\(status)）。")
        }
    }
}
