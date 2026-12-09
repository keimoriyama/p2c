import SwiftUI
import UniformTypeIdentifiers

@main
struct PP2MFApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

private struct OutgoingCSV: Identifiable {
    var id = UUID()
    let fileID: UUID
    let url: URL
    let lines: Set<Int>
    let keys: Set<TransactionKey>
    let account: PayPayAccount?
}

private struct ContentView: View {
    private enum Selection: String { case pending, keep, skip }
    private enum ImportKind { case paypay, moneyForward, payPayHistory, moneyForwardHistory }

    private struct MEHistoryInput {
        let id: UUID
        let fileName: String
        let entries: [MEEntry]
    }

    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("registered-paypay-entries") private var history = Data()
    @AppStorage("paypay-history-initialized") private var historyInitialized = false
    @State private var files: [ReceivedCSV] = []
    @State private var current: ReceivedCSV?
    @State private var statement: PayPayStatement?
    @State private var existing: [MEEntry] = []
    @State private var moneyForwardHistory: MEHistory?
    @State private var comparisonNames: [String] = []
    @State private var choices: [Int: Selection] = [:]
    @State private var picking = false
    @State private var importKind = ImportKind.paypay
    @State private var outgoing: OutgoingCSV?
    @State private var errorMessage: String?
    @State private var showsTransactions = false

    private let ink = Color(red: 0.06, green: 0.15, blue: 0.18)
    private let mint = Color(red: 0.53, green: 0.94, blue: 0.78)
    private let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.53, green: 0.94, blue: 0.78, alpha: 1)
            : UIColor(red: 0.04, green: 0.38, blue: 0.31, alpha: 1)
    })

    private var registered: Set<TransactionKey> {
        (try? JSONDecoder().decode(Set<TransactionKey>.self, from: history)) ?? []
    }

    private var checked: [ReviewedEntry] {
        review(statement?.entries ?? [], against: existing, registered: registered,
               history: moneyForwardHistory ?? MEHistory()).map { row in
            guard current?.recordedLines?.contains(row.id) == true, row.status != .duplicate else { return row }
            return ReviewedEntry(entry: row.entry, status: .registered, matches: [])
        }
    }

    var body: some View {
        let rows = checked
        let selected = rows.filter { action(for: $0) == .keep }
        let remaining = rows.filter { action(for: $0) == .pending }.count
        NavigationStack {
            List {
                brandHeader
                if historyInitialized {
                    transactionSections(rows: rows, selected: selected, remaining: remaining)
                    meImportHistorySection
                } else {
                    Section {
                        primaryAction("MEの履歴CSVを取り込む", systemImage: "clock.arrow.circlepath") { pick(.moneyForwardHistory) }
                        Button("履歴を追加せずに始める", action: finishHistorySetup)
                    } header: {
                        Text("初期履歴を設定")
                    } footer: {
                        Text("マネーフォワード MEの入出金CSVを選びます。以降はPayPayのCSVを取り込むたびに照合します。")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if historyInitialized {
                    Menu("履歴", systemImage: "clock.arrow.circlepath") {
                        Button("MEの履歴CSVを追加") { pick(.moneyForwardHistory) }
                        Button("保存済みのPayPay CSVを追加") { pick(.payPayHistory) }
                    }
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.commaSeparatedText], allowsMultipleSelection: importKind != .paypay, onCompletion: importFiles)
            .sheet(item: $outgoing, onDismiss: { refresh() }) { item in
                VStack(spacing: 0) {
                    if let account = item.account {
                        Text("MEの保存先：\(account.rawValue)")
                            .font(.headline)
                            .padding()
                    }
                    SystemShare(url: item.url) { sharedWithME, error in
                        try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent())
                        if sharedWithME { recordShare(item) }
                        if let error { errorMessage = error.localizedDescription }
                    }
                    .ignoresSafeArea(edges: .bottom)
                }
            }
            .alert("処理できませんでした", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) {
                Button("閉じる", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .task { refresh(openIncoming: true) }
            .onChange(of: phase) { _, phase in if phase == .active { refresh(openIncoming: true) } }
        }
        .tint(accent)
    }

    private var brandHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: -3) {
                Text("P").foregroundStyle(.white)
                Text("2").foregroundStyle(mint)
                Text("C").foregroundStyle(.white)
            }
            .font(.system(size: 54, weight: .black, design: .rounded))
            Text("PayPayの明細をマネーフォワード MEへ")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.86))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
        .background(ink, in: RoundedRectangle(cornerRadius: 22))
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("P2C、PayPayの明細をマネーフォワード MEへ")
        .accessibilityAddTraits(.isHeader)
    }

    private func primaryAction(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .foregroundStyle(ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 15)
                .padding(.vertical, 12)
                .background(mint, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var meImportHistorySection: some View {
        Section("MEの反映履歴") {
            if let moneyForwardHistory, !moneyForwardHistory.entries.isEmpty {
                LabeledContent("照合に使用中", value: "\(moneyForwardHistory.entries.count.formatted())件")
                if moneyForwardHistory.entriesWithoutImportRecord > 0 {
                    LabeledContent("以前に反映した明細",
                                   value: "\(moneyForwardHistory.entriesWithoutImportRecord.formatted())件")
                }
                let records = moneyForwardHistory.importRecords.reversed()
                ForEach(Array(records.prefix(3))) { record in
                    meImportHistoryRow(record)
                }
                if records.count > 3 {
                    NavigationLink("すべての反映履歴") {
                        List(Array(records)) { record in meImportHistoryRow(record) }
                            .navigationTitle("MEの反映履歴")
                    }
                }
            } else {
                Text("MEのCSVはまだ反映されていません。")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func meImportHistoryRow(_ record: MEHistory.ImportRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(record.fileName)
            Text(record.importedAt, format: .dateTime.year().month().day().hour().minute())
                .foregroundStyle(.secondary)
                .font(.footnote)
            Text("\(record.readCount.formatted())件読み込み · \(record.addedCount.formatted())件追加")
                .foregroundStyle(.secondary)
                .font(.footnote)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func transactionSections(rows: [ReviewedEntry], selected: [ReviewedEntry], remaining: Int) -> some View {
        Section {
            primaryAction("PayPayのCSVを取り込む", systemImage: "square.and.arrow.down") { pick(.paypay) }
            ForEach(files) { file in
                Button {
                    open(file)
                } label: {
                    Label(file.name, systemImage: current?.id == file.id ? "checkmark.circle.fill" : "doc.text")
                        .foregroundStyle(.primary)
                }
            }
        } header: {
            Text("CSVを取り込む")
        } footer: {
            Text("PayPayの共有シートから「P2C」を選んでも取り込めます。")
        }

        if current != nil {
            Section {
                if selected.isEmpty && remaining == 0 {
                    Button("このCSVを閉じる", systemImage: "checkmark") { finishCurrent() }
                } else if selected.isEmpty {
                    Text("共有できる明細はまだありません。")
                        .foregroundStyle(.secondary)
                }
                let destinations: [PayPayAccount?] = PayPayAccount.allCases.map { $0 } + [nil]
                ForEach(destinations, id: \.self) { account in
                    let count = selected.filter { $0.entry.destination == account }.count
                    if count > 0 {
                        Button {
                            prepareMEImport(for: account)
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(account?.rawValue ?? "口座未判定").font(.headline)
                                    Text("\(min(count, 100))件を共有").font(.subheadline)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "square.and.arrow.up")
                                    .accessibilityHidden(true)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            } header: {
                Text("MEへ共有")
            } footer: {
                if remaining > 0 {
                    Text("重複候補は選択するまで共有対象に入りません。")
                }
                if !selected.isEmpty {
                    Text("MEの「支出元・入金先一括変更」で、表示された保存先を選びます。1回につき最大100件です。")
                }
            }

            Section("照合結果") {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                    : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    resultCount("共有対象", count: selected.count, icon: "arrow.up.right.circle", color: accent)
                    resultCount("要確認", count: remaining, icon: "exclamationmark.circle", color: .primary)
                    resultCount("除外", count: rows.count - selected.count - remaining, icon: "minus.circle", color: .secondary)
                }
                DisclosureGroup("明細と照合条件", isExpanded: $showsTransactions) {
                    Button("照合用のME CSVを追加", systemImage: "plus") { pick(.moneyForward) }
                    if !comparisonNames.isEmpty {
                        Text(comparisonNames.joined(separator: "、")).font(.footnote)
                        Button("照合用のME CSVを解除") {
                            existing = []
                            comparisonNames = []
                            choices = [:]
                        }
                    }
                    if rows.isEmpty { Text("取引明細がありません。") }
                    ForEach(rows) { row in rowView(row) }
                }
            }
        }
    }

    private func resultCount(_ label: String, count: Int, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(label, systemImage: icon)
                .font(.caption)
                .foregroundStyle(color)
            Text("\(count.formatted())件")
                .font(.headline.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private func action(for row: ReviewedEntry) -> Selection {
        switch row.status {
        case .duplicate: .skip
        case .registered: choices[row.id] ?? .skip
        case .candidate: choices[row.id] ?? .pending
        case .new: choices[row.id] ?? .keep
        }
    }

    @ViewBuilder
    private func rowView(_ row: ReviewedEntry) -> some View {
        let entry = row.entry
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                VStack(alignment: .trailing) {
                    if entry.expense > 0 { Text("−\(entry.expense.formatted()) 円") }
                    if entry.income > 0 { Text("+\(entry.income.formatted()) 円") }
                    if entry.expense == 0 && entry.income == 0 { Text("0 円") }
                }
                .monospacedDigit()
            } label: {
                Text(entry.merchant.isEmpty ? entry.type : entry.merchant).font(.headline)
            }
            Text([entry.date, entry.time, entry.method].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.footnote).foregroundStyle(.secondary)
            if let account = entry.destination {
                Text("MEの保存先：\(account.rawValue)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Text(row.status == .registered && action(for: row) == .keep ? "再共有の対象" : row.status.rawValue)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(row.status == .candidate ? Color.orange : Color.secondary)
            if row.status == .candidate {
                DisclosureGroup("同日・同額の明細 \(row.matches.count)件") {
                    ForEach(Array(row.matches.enumerated()), id: \.offset) { pair in
                        Text("\(pair.element.name) · \(pair.element.account) · \(pair.element.amount.formatted()) 円")
                            .font(.footnote)
                    }
                }
            }
            if row.status == .new || row.status == .candidate {
                Picker("共有する明細", selection: Binding(
                    get: { action(for: row) },
                    set: { choices[row.id] = $0 }
                )) {
                    if row.status == .candidate { Text("要確認").tag(Selection.pending) }
                    Text("含める").tag(Selection.keep)
                    Text("除外する").tag(Selection.skip)
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("\(entry.merchant) CSV \(row.id)行目の共有設定")
            }
        }
        .padding(.vertical, 4)
        .swipeActions(allowsFullSwipe: false) {
            if row.status == .registered {
                if action(for: row) == .keep {
                    Button("再共有から外す") { choices[row.id] = .skip }
                } else {
                    Button("再共有に含める") { choices[row.id] = .keep }
                }
            }
        }
    }

    private func pick(_ kind: ImportKind) {
        importKind = kind
        picking = true
    }

    private func importPayPayCSV(_ data: Data, name: String) throws {
        let parsed = try PayPayStatement(data: data)
        let queued = try Inbox.list()
        let file: ReceivedCSV
        if let previous = queued.first(where: { $0.isMoneyForwardHistory != true && $0.data == data }) {
            file = previous
        } else {
            file = ReceivedCSV(name: name, data: data)
            try Inbox.store(file)
        }
        try setCurrent(file, parsed: parsed)
        refresh()
        prepareIncomingShare()
    }

    private func importFiles(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard !urls.isEmpty else { return }
            var comparisons: [MEEntry] = []
            var historyInputs: [MEHistoryInput] = []
            var initialKeys: Set<TransactionKey> = []
            for url in urls {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let data = try Inbox.readFile(url)
                switch importKind {
                case .paypay:
                    try importPayPayCSV(data, name: url.lastPathComponent)
                case .moneyForward:
                    comparisons += try MEEntry.read(data)
                case .moneyForwardHistory:
                    historyInputs.append(try MEHistoryInput(id: UUID(), fileName: url.lastPathComponent,
                                                            entries: MEEntry.read(data)))
                case .payPayHistory:
                    initialKeys.formUnion(try PayPayStatement(data: data).entries.compactMap(\.key))
                }
            }
            switch importKind {
            case .paypay:
                break
            case .moneyForward:
                existing += comparisons
                comparisonNames += urls.map(\.lastPathComponent)
                choices = [:]
            case .moneyForwardHistory:
                let needsSetup = !historyInitialized
                try importMoneyForwardHistory(historyInputs)
                if needsSetup { finishHistorySetup() }
            case .payPayHistory:
                guard !initialKeys.isEmpty else {
                    throw ImportError.message("選んだPayPay CSVに取引番号のある明細がありません。")
                }
                try addToHistory(initialKeys)
                choices = [:]
                if !historyInitialized { finishHistorySetup() }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importMoneyForwardHistory(_ inputs: [MEHistoryInput]) throws {
        guard inputs.contains(where: { !$0.entries.isEmpty }) else {
            throw ImportError.message("MEのCSVに入出金明細がありません。")
        }
        var updated = try loadMoneyForwardHistory()
        for input in inputs {
            updated.add(input.entries, fileID: input.id, fileName: input.fileName)
        }
        if let statement { _ = updated.match(statement.entries) }
        try Inbox.storeMoneyForwardHistory(updated)
        moneyForwardHistory = updated
        choices = [:]
        historyInitialized = true
    }

    private func loadMoneyForwardHistory() throws -> MEHistory {
        if let moneyForwardHistory { return moneyForwardHistory }
        let history = try Inbox.loadMoneyForwardHistory()
        moneyForwardHistory = history
        return history
    }

    private func addToHistory(_ keys: Set<TransactionKey>) throws {
        let existing = history.isEmpty ? [] : try JSONDecoder().decode(Set<TransactionKey>.self, from: history)
        history = try JSONEncoder().encode(existing.union(keys))
    }

    private func finishHistorySetup() {
        historyInitialized = true
        refresh()
        prepareIncomingShare()
    }

    private func refresh(openIncoming: Bool = false) {
        do {
            _ = try loadMoneyForwardHistory()
            try Inbox.collectSharedFiles()
            let previousIDs = Set(files.map(\.id))
            let queued = try Inbox.list()
            files = queued.filter { $0.isMoneyForwardHistory != true }
            guard outgoing == nil else { return }
            let historyFiles = queued.filter { $0.isMoneyForwardHistory == true }
            let completesSetup = !historyInitialized && !historyFiles.isEmpty
            if !historyFiles.isEmpty {
                let inputs = try historyFiles.reversed().map { file in
                    try MEHistoryInput(id: file.id, fileName: file.name, entries: MEEntry.read(file.data))
                }
                try importMoneyForwardHistory(inputs)
                for file in historyFiles { try Inbox.remove(file) }
            }
            if openIncoming, let incoming = files.first(where: { !previousIDs.contains($0.id) }) {
                open(incoming)
                if current?.id == incoming.id { prepareIncomingShare() }
            } else if current == nil, let next = files.first {
                open(next)
            }
            if completesSetup { prepareIncomingShare() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func open(_ file: ReceivedCSV) {
        guard current?.id != file.id else { return }
        do {
            try setCurrent(file, parsed: PayPayStatement(data: file.data))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func setCurrent(_ file: ReceivedCSV, parsed: PayPayStatement) throws {
        var updated = try loadMoneyForwardHistory()
        if updated.match(parsed.entries) {
            try Inbox.storeMoneyForwardHistory(updated)
            moneyForwardHistory = updated
        }
        current = file
        statement = parsed
        choices = [:]
        showsTransactions = false
    }

    private func prepareIncomingShare() {
        let accounts = Set(checked.lazy.filter { action(for: $0) == .keep }.map(\.entry.destination))
        guard accounts.count == 1, let account = accounts.first ?? nil else { return }
        prepareMEImport(for: account)
    }

    private func prepareMEImport(for account: PayPayAccount?) {
        guard historyInitialized, moneyForwardHistory != nil, let current, let statement, outgoing == nil else { return }
        let rows = checked
        let entries = rows.lazy.filter { $0.entry.destination == account && action(for: $0) == .keep }.prefix(100)
        guard !entries.isEmpty else { return }
        do {
            let lines = Set(entries.map(\.id))
            let keys = Set(entries.compactMap(\.entry.key))
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ME-CSV", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let filename = URL(fileURLWithPath: current.name).lastPathComponent
            let url = directory.appendingPathComponent(filename.lowercased().hasSuffix(".csv") ? filename : "PayPay.csv")
            try statement.document.selecting(lines: lines).write(to: url, options: [.atomic, .completeFileProtection])
            outgoing = OutgoingCSV(fileID: current.id, url: url, lines: lines, keys: keys, account: account)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func recordShare(_ sent: OutgoingCSV) {
        do {
            try addToHistory(sent.keys)
            guard var file = files.first(where: { $0.id == sent.fileID }) else { return }
            let isCurrent = current?.id == file.id
            let hasMoreToShare = !isCurrent || checked.contains { !sent.lines.contains($0.id) && action(for: $0) != .skip }
            if hasMoreToShare {
                file.recordedLines = (file.recordedLines ?? []).union(sent.lines)
                try Inbox.store(file)
                if isCurrent {
                    current = file
                    for line in sent.lines { choices.removeValue(forKey: line) }
                }
            } else {
                try close(file)
            }
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func finishCurrent() {
        guard let current else { return }
        do {
            try close(current)
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func close(_ file: ReceivedCSV) throws {
        try Inbox.remove(file)
        current = nil
        statement = nil
    }
}

private struct SystemShare: UIViewControllerRepresentable {
    private static let moneyForwardBundleID = "com.moneyforward.moneyfwd"

    let url: URL
    let completion: (Bool, Error?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { activity, completed, _, error in
            let destination = activity?.rawValue
            let isMoneyForward = destination == Self.moneyForwardBundleID
                || destination?.hasPrefix(Self.moneyForwardBundleID + ".") == true
            completion(completed && error == nil && isMoneyForward, error)
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
