import Foundation

enum ImportError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self { case .message(let message): message }
    }
}

struct CSVDocument {
    struct Row {
        let line: Int
        let values: [String]
        let bytes: Range<Int>
    }

    let data: Data
    let header: Row
    let rows: [Row]

    init(data: Data) throws {
        enum State { case start, plain, quoted, closed }
        let bytes = Array(data)
        let hasBOM = bytes.starts(with: [0xef, 0xbb, 0xbf])
        let encoding: String.Encoding
        if String(data: data, encoding: .utf8) != nil { encoding = .utf8 }
        else if String(data: data, encoding: .shiftJIS) != nil { encoding = .shiftJIS }
        else { throw ImportError.message("CSVの文字コードを読み取れません。") }

        var index = hasBOM ? 3 : 0
        var start = 0
        var line = 1
        var startLine = 1
        var state = State.start
        var field: [UInt8] = []
        var values: [String] = []
        var records: [Row] = []

        func finishField() throws {
            guard let text = String(bytes: field, encoding: encoding) else {
                throw ImportError.message("\(startLine)行目の文字を読み取れません。")
            }
            values.append(text)
            field.removeAll(keepingCapacity: true)
            state = .start
        }

        func finishRow(at end: Int) throws {
            try finishField()
            if values.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                records.append(Row(line: startLine, values: values, bytes: start..<end))
            }
            values.removeAll(keepingCapacity: true)
            start = end
            startLine = line
        }

        while index < bytes.count {
            let byte = bytes[index]
            switch (state, byte) {
            case (.quoted, 34) where index + 1 < bytes.count && bytes[index + 1] == 34:
                field.append(34)
                index += 2
            case (.quoted, 34):
                state = .closed
                index += 1
            case (_, 10), (_, 13):
                let end = byte == 13 && index + 1 < bytes.count && bytes[index + 1] == 10 ? index + 2 : index + 1
                line += 1
                if state == .quoted { field.append(contentsOf: bytes[index..<end]) }
                else { try finishRow(at: end) }
                index = end
            case (.quoted, _):
                field.append(byte)
                index += 1
            case (_, 44):
                try finishField()
                index += 1
            case (.start, 34):
                state = .quoted
                index += 1
            case (_, 34), (.closed, _):
                throw ImportError.message("\(line)行目の引用符が不正です。")
            default:
                state = .plain
                field.append(byte)
                index += 1
            }
        }

        if state == .quoted { throw ImportError.message("\(startLine)行目の引用符が閉じていません。") }
        if start < bytes.count { try finishRow(at: bytes.count) }
        guard let header = records.first else { throw ImportError.message("CSVが空です。") }
        self.data = Data(data)
        self.header = header
        self.rows = Array(records.dropFirst())
    }

    func mapRows<T>(_ names: [String], transform: ([String], Int) throws -> T) throws -> [T] {
        let headers = header.values.map(normalized)
        let indexes = try names.map { name in
            let matches = headers.indices.filter { headers[$0] == normalized(name) }
            guard matches.count == 1, let index = matches.first else {
                throw ImportError.message("「\(name)」列を1つ含むCSVを選んでください。")
            }
            return index
        }
        return try rows.map { row in
            do {
                guard row.values.count == headers.count else {
                    throw ImportError.message("列数が見出しと一致しません。")
                }
                return try transform(indexes.map { row.values[$0].trimmingCharacters(in: .whitespacesAndNewlines) }, row.line)
            } catch {
                throw ImportError.message("\(row.line)行目: \(error.localizedDescription)")
            }
        }
    }

    func selecting(lines: Set<Int>) -> Data {
        if rows.allSatisfy({ lines.contains($0.line) }) { return data }
        var selected = Data(data[0..<header.bytes.upperBound])
        for row in rows where lines.contains(row.line) { selected.append(data[row.bytes]) }
        return selected
    }
}

private func normalized(_ string: String) -> String {
    string.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func timestamp(_ value: String) throws -> (String, String) {
    let text = normalized(value)
    guard text.range(of: #"^[0-9]{4}[-/][0-9]{1,2}[-/][0-9]{1,2}([ T][0-9]{1,2}:[0-9]{2}(:[0-9]{2})?)?$"#,
                     options: .regularExpression) != nil else {
        throw ImportError.message("日付の形式が不正です。")
    }
    let parts = text.split(whereSeparator: { "-/ T:".contains($0) }).compactMap { Int($0) }
    let year = parts[0], month = parts[1], day = parts[2]
    let clock = parts.count > 3 ? Array(parts.dropFirst(3)) : []
    let components = DateComponents(year: year, month: month, day: day)
    let calendar = Calendar(identifier: .gregorian)
    guard components.isValidDate(in: calendar),
          clock.isEmpty || (clock[0] < 24 && clock[1] < 60 && (clock.count == 2 || clock[2] < 60)) else {
        throw ImportError.message("日付または時刻が不正です。")
    }
    let time = clock.isEmpty ? "" : String(format: "%02d:%02d:%02d", clock[0], clock[1], clock.count == 3 ? clock[2] : 0)
    return (String(format: "%04d/%02d/%02d", year, month, day), time)
}

private func yen(_ value: String, emptyIsZero: Bool = false) throws -> Int {
    let text = normalized(value)
    if emptyIsZero && ["", "-", "–", "—", "−"].contains(text) { return 0 }
    guard text.range(of: #"^[+-]?([0-9]+|[0-9]{1,3}(,[0-9]{3})+)$"#, options: .regularExpression) != nil,
          let amount = Int(text.replacingOccurrences(of: ",", with: "")) else {
        throw ImportError.message("金額が不正です。")
    }
    return amount
}

struct TransactionKey: Codable, Hashable {
    let number: String
    let date: String
    let time: String
    let expense: Int
    let income: Int
    let type: String
}

enum PayPayAccount: String, CaseIterable {
    case card = "PAYPAYカード"
    case balance = "paypay"

    init?(moneyForwardName: String) {
        switch normalized(moneyForwardName).lowercased() {
        case "paypayカード": self = .card
        case "paypay", "paypay残高", "paypayマネー": self = .balance
        default: return nil
        }
    }
}

struct PayPayEntry: Identifiable {
    let id: Int
    let date: String
    let time: String
    let expense: Int
    let income: Int
    let type: String
    let merchant: String
    let method: String
    let key: TransactionKey?

    var destination: PayPayAccount? {
        let method = normalized(method).lowercased()
        let usesCard = ["paypayカード", "paypayクレジット", "paypayあと払い"].contains { method.contains($0) }
        let usesBalance = ["paypay", "残高"].contains(method)
            || ["paypay残高", "paypayマネー"].contains { method.contains($0) }
        guard !(usesCard && usesBalance) else { return nil }
        if usesCard { return .card }
        if usesBalance { return .balance }
        if normalized(merchant) == "お店" { return .card }
        return method.hasPrefix("paypayポイント") && !method.contains("paypayデビット")
            && !method.contains("paypay銀行") ? .balance : nil
    }
}

struct PayPayStatement {
    let document: CSVDocument
    let entries: [PayPayEntry]

    init(data: Data) throws {
        try self.init(document: CSVDocument(data: data))
    }

    fileprivate init(document: CSVDocument) throws {
        entries = try document.mapRows(["取引日", "出金金額（円）", "入金金額（円）", "取引内容", "取引先", "取引方法", "取引番号"]) { values, line in
            let (date, time) = try timestamp(values[0])
            let expense = try yen(values[1], emptyIsZero: true)
            let income = try yen(values[2], emptyIsZero: true)
            guard expense >= 0 && income >= 0 else { throw ImportError.message("出金・入金欄に負の金額があります。") }
            let number = normalized(values[6])
            let key = ["", "-", "–", "—", "−"].contains(number) ? nil :
                TransactionKey(number: number, date: date, time: time, expense: expense, income: income, type: normalized(values[3]))
            return PayPayEntry(id: line, date: date, time: time, expense: expense, income: income,
                               type: values[3], merchant: values[4], method: values[5], key: key)
        }
        self.document = document
    }
}

struct MEEntry: Codable, Hashable {
    let date: String
    let amount: Int
    let name: String
    let account: String
    let id: String

    var payPayAccount: PayPayAccount? { PayPayAccount(moneyForwardName: account) }

    func matchesMerchant(_ merchant: String) -> Bool {
        let merchant = normalized(merchant).lowercased()
        return !merchant.isEmpty && !["-", "–", "—", "−"].contains(merchant)
            && merchant == normalized(name).lowercased()
    }

    static func read(_ data: Data) throws -> [MEEntry] {
        try read(CSVDocument(data: data))
    }

    fileprivate static func read(_ document: CSVDocument) throws -> [MEEntry] {
        try document.mapRows(["日付", "金額（円）", "内容", "保有金融機関", "ID"]) { values, _ in
            try MEEntry(date: timestamp(values[0]).0, amount: yen(values[1]), name: values[2], account: values[3], id: values[4])
        }
    }
}

enum SharedCSV {
    case payPay(PayPayStatement)
    case moneyForward([MEEntry])

    init(data: Data) throws {
        let document = try CSVDocument(data: data)
        let columns = Set(document.header.values.map(normalized))
        if columns.contains("取引日") {
            self = try .payPay(PayPayStatement(document: document))
        } else if columns.contains("日付") {
            let entries = try MEEntry.read(document)
            guard !entries.isEmpty else { throw ImportError.message("MEのCSVに入出金明細がありません。") }
            self = .moneyForward(entries)
        } else {
            throw ImportError.message("PayPayの取引履歴CSVか、マネーフォワード MEの入出金CSVを選んでください。")
        }
    }
}

struct MEHistory: Codable {
    struct ImportRecord: Codable, Identifiable {
        let id: UUID
        let fileName: String
        let importedAt: Date
        let readCount: Int
        let addedCount: Int
    }

    private(set) var entries: [MEEntry] = []
    private(set) var links: [String: TransactionKey] = [:]
    private var imports: [ImportRecord]?

    var availableEntries: [MEEntry] { entries.filter { links[$0.id] == nil } }
    var importRecords: [ImportRecord] { imports ?? [] }
    var entriesWithoutImportRecord: Int {
        entries.count - importRecords.reduce(0) { $0 + $1.addedCount }
    }

    mutating func add(_ newEntries: [MEEntry], fileID: UUID, fileName: String, importedAt: Date = .now) {
        guard !newEntries.isEmpty, !importRecords.contains(where: { $0.id == fileID }) else { return }
        var knownIDs = Set(entries.map(\.id).filter { !$0.isEmpty })
        var anonymous = Set(entries.filter { $0.id.isEmpty })
        let additions = newEntries.filter { entry in
            entry.id.isEmpty ? anonymous.insert(entry).inserted : knownIDs.insert(entry.id).inserted
        }
        entries += additions
        imports = importRecords + [ImportRecord(id: fileID, fileName: fileName, importedAt: importedAt,
                                                 readCount: newEntries.count, addedCount: additions.count)]
    }

    mutating func match(_ paypay: [PayPayEntry]) -> Bool {
        guard !entries.isEmpty else { return false }
        struct Match: Hashable {
            let account: PayPayAccount?
            let date: String
            let amount: Int
            let merchant: String
        }
        let byMatch = Dictionary(grouping: entries) {
            Match(account: $0.payPayAccount, date: $0.date, amount: $0.amount, merchant: normalized($0.name).lowercased())
        }
        let payPayMatches = Dictionary(grouping: paypay.filter { ($0.expense == 0) != ($0.income == 0) }) {
            Match(account: $0.destination, date: $0.date, amount: $0.income - $0.expense,
                  merchant: normalized($0.merchant).lowercased())
        }
        let accountsByID = Dictionary(entries.compactMap { row in row.payPayAccount.map { (row.id, $0) } },
                                      uniquingKeysWith: { first, _ in first })
        let destinationsByKey = Dictionary(paypay.compactMap { row -> (TransactionKey, PayPayAccount)? in
            guard let key = row.key, let destination = row.destination else { return nil }
            return (key, destination)
        }, uniquingKeysWith: { first, _ in first })
        let previousLinkCount = links.count
        links = links.filter { id, key in
            guard let destination = destinationsByKey[key] else { return true }
            return accountsByID[id] == destination
        }
        var linkedKeys = Set(links.values)
        var changed = links.count != previousLinkCount
        for (match, payPayRows) in payPayMatches {
            let keys = Set(payPayRows.compactMap(\.key))
            guard match.account != nil, keys.count == 1, payPayRows.allSatisfy({ $0.key != nil }), let key = keys.first,
                  !linkedKeys.contains(key),
                  let moneyForwardRows = byMatch[match], moneyForwardRows.count == 1, let row = moneyForwardRows.first,
                  !row.id.isEmpty, links[row.id] == nil,
                  row.matchesMerchant(payPayRows[0].merchant) else { continue }
            links[row.id] = key
            linkedKeys.insert(key)
            changed = true
        }
        return changed
    }
}

struct ReviewedEntry: Identifiable {
    enum Status: String {
        case new = "一致なし"
        case candidate = "重複候補"
        case duplicate = "CSV内で重複"
        case registered = "履歴に一致"
    }

    var id: Int { entry.id }
    let entry: PayPayEntry
    let status: Status
    let matches: [MEEntry]
}

func review(_ paypay: [PayPayEntry], against existing: [MEEntry], registered: Set<TransactionKey>,
            history: MEHistory = MEHistory()) -> [ReviewedEntry] {
    struct DateAmount: Hashable { let date: String; let amount: Int }
    var existingIDs: Set<String> = []
    let unique = existing.filter { $0.id.isEmpty || existingIDs.insert($0.id).inserted }
    let byDateAmount = Dictionary(grouping: unique) { DateAmount(date: $0.date, amount: $0.amount) }
    let historicalByDateAmount = Dictionary(grouping: history.availableEntries) { DateAmount(date: $0.date, amount: $0.amount) }
    let historicalKeys = Set(history.links.values)
    var seen: Set<TransactionKey> = []
    return paypay.map { entry in
        let duplicate = entry.key.map { !seen.insert($0).inserted } ?? false
        let amounts = [-entry.expense, entry.income].filter { $0 != 0 }
        let matches = amounts.flatMap { amount in
            let signature = DateAmount(date: entry.date, amount: amount)
            let destination = entry.destination
            var candidates = (byDateAmount[signature] ?? []).filter { row in
                row.payPayAccount == nil || destination == nil || row.payPayAccount == destination
            }
            var seenCandidates = Set(candidates)
            for row in historicalByDateAmount[signature] ?? [] {
                if let account = row.payPayAccount {
                    guard destination == nil || destination == account else { continue }
                } else {
                    guard row.matchesMerchant(entry.merchant) else { continue }
                }
                if seenCandidates.insert(row).inserted { candidates.append(row) }
            }
            return candidates
        }
        let status: ReviewedEntry.Status
        if duplicate { status = .duplicate }
        else if let key = entry.key, registered.contains(key) || historicalKeys.contains(key) { status = .registered }
        else if !matches.isEmpty { status = .candidate }
        else { status = .new }
        return ReviewedEntry(entry: entry, status: status, matches: matches)
    }
}
