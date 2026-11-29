import Foundation
import PDFKit

enum CalendarFileError: LocalizedError {
    case empty
    case badFormat

    var errorDescription: String? {
        switch self {
        case .empty: return "В файле нет данных учебного графика"
        case .badFormat: return "Не удалось прочитать файл. Нужен calendar.json из бота (команда /export_calendar)"
        }
    }
}

/// Учебный график: приложение само находит PDF на сайте колледжа, скачивает и разбирает его.
/// Запасные пути: ссылка на calendar.json из настроек или файл, импортированный из бота.
@MainActor
final class CalendarStore: ObservableObject {
    enum State: Equatable {
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .loading
    @Published private(set) var data: CalendarData?
    @Published private(set) var sourceNote: String = ""
    @Published private(set) var statusText: String = "Загружаю учебный график…"
    @Published private(set) var document: PDFDocument?
    @Published private(set) var pdfLoading = false
    @Published var message: String?

    // MARK: - Файлы

    private func documentsURL() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("calendar.json")
    }

    private func pdfCacheURL() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("academic-calendar.pdf")
    }

    // MARK: - Загрузка

    private func parsedURL() -> URL {
        return pdfCacheURL().deletingLastPathComponent().appendingPathComponent("academic-calendar-parsed.json")
    }

    private struct ParsedCache: Codable {
        var hash: String
        var version: Int
        var data: CalendarData
    }

    private static let parserVersion = 2
    private static let maxAge: TimeInterval = 24 * 3600

    /// Порядок: ссылка на calendar.json из настроек → импортированный файл → автоматический разбор PDF.
    func load(pageURL: String, remoteURL: String, force: Bool = false) async {
        state = .loading
        statusText = "Ищу учебный график на сайте…"

        // 1. calendar.json по ссылке
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let url = URL(string: trimmed) {
            statusText = "Скачиваю обновление графика…"
            do {
                let (raw, resp) = try await URLSession.shared.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode != 200 { throw CalendarFileError.badFormat }
                let decoded = try CalendarStore.decode(raw, source: "из сети")
                try? raw.write(to: documentsURL(), options: .atomic)
                data = decoded
                sourceNote = "Источник: ссылка из настроек"
                state = .ready
                return
            } catch {
                message = "Не удалось скачать график по ссылке — использую другой источник"
            }
        }

        // 2. Импортированный файл
        if let raw = try? Data(contentsOf: documentsURL()),
           let decoded = try? CalendarStore.decode(raw, source: "файл") {
            data = decoded
            sourceNote = "Источник: загруженный файл"
            state = .ready
            return
        }

        // 3. Автоматический разбор PDF
        let cache = pdfCacheURL()
        var pdfBytes: Data? = nil

        let fresh: Bool = {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: cache.path),
                  let modified = attrs[.modificationDate] as? Date else { return false }
            return Date().timeIntervalSince(modified) < CalendarStore.maxAge
        }()

        if !force && fresh {
            pdfBytes = try? Data(contentsOf: cache)
        }

        var downloadError = ""
        if pdfBytes == nil {
            do {
                let pdfURL = try await CalendarStore.findPDFURL(pageURL: pageURL)
                statusText = "Скачиваю PDF…"
                let (downloaded, _) = try await URLSession.shared.data(from: pdfURL)
                guard downloaded.prefix(5) == Data("%PDF-".utf8) else {
                    throw SyncError.network("по ссылке лежит не PDF")
                }
                try? downloaded.write(to: cache, options: .atomic)
                pdfBytes = downloaded
            } catch {
                downloadError = error.localizedDescription
                pdfBytes = try? Data(contentsOf: cache)   // нет сети — берём сохранённую копию
            }
        }

        guard let bytes = pdfBytes, let doc = PDFDocument(data: bytes) else {
            state = .failed(downloadError.isEmpty ? "не удалось открыть PDF" : downloadError)
            return
        }
        document = doc

        let hash = md5Hex(bytes)
        if let cached = try? Data(contentsOf: parsedURL()),
           let parsed = try? JSONDecoder().decode(ParsedCache.self, from: cached),
           parsed.hash == hash, parsed.version == CalendarStore.parserVersion,
           !parsed.data.groups.isEmpty {
            data = parsed.data
            sourceNote = "Источник: PDF с сайта колледжа"
            state = .ready
            return
        }

        statusText = "Разбираю таблицу графика…"
        let result: CalendarData? = await Task.detached(priority: .userInitiated) {
            return CalendarParser.parse(data: bytes)
        }.value

        if let r = result, !r.groups.isEmpty {
            data = r
            sourceNote = "Источник: PDF с сайта колледжа · \(r.diagnostics)"
            let payload = ParsedCache(hash: hash, version: CalendarStore.parserVersion, data: r)
            if let enc = try? JSONEncoder().encode(payload) {
                try? enc.write(to: parsedURL(), options: .atomic)
            }
            state = .ready
        } else {
            data = nil
            state = .failed(result?.diagnostics ?? "таблица не распознана")
        }
    }

    /// Импорт файла, который прислал бот.
    func importFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let raw = try Data(contentsOf: url)
            let decoded = try CalendarStore.decode(raw, source: "файл")
            try raw.write(to: documentsURL(), options: .atomic)
            data = decoded
            sourceNote = "Источник: загруженный файл"
            state = .ready
            message = "График загружен: групп \(decoded.groups.count)"
        } catch {
            message = error.localizedDescription
        }
    }

    func reset() {
        try? FileManager.default.removeItem(at: documentsURL())
        data = nil
    }

    // MARK: - Разбор calendar.json

    /// Понимает два формата:
    /// 1) список строк как в базе бота: [{"group","kind","label","start_date","end_date"}]
    /// 2) {"groups": {"ГРУППА": [{"kind","label","start","end"}]}}
    static func decode(_ raw: Data, source: String) throws -> CalendarData {
        guard let obj = try? JSONSerialization.jsonObject(with: raw) else { throw CalendarFileError.badFormat }

        var rows: [(String, String, String, String, String)] = []

        func add(_ d: [String: Any], group: String?) {
            let g = group ?? (d["group"] as? String) ?? (d["group_name"] as? String)
            let kind = (d["kind"] as? String) ?? ""
            let label = (d["label"] as? String) ?? ""
            let s = (d["start_date"] as? String) ?? (d["start"] as? String)
            let e = (d["end_date"] as? String) ?? (d["end"] as? String)
            if let g = g, let s = s, let e = e {
                rows.append((g, kind, label, s, e))
            }
        }

        if let arr = obj as? [[String: Any]] {
            for d in arr { add(d, group: nil) }
        } else if let dict = obj as? [String: Any] {
            if let groups = dict["groups"] as? [String: Any] {
                for (g, v) in groups {
                    if let items = v as? [[String: Any]] {
                        for d in items { add(d, group: g) }
                    }
                }
            } else if let arr = dict["ranges"] as? [[String: Any]] {
                for d in arr { add(d, group: nil) }
            }
        } else {
            throw CalendarFileError.badFormat
        }
        if rows.isEmpty { throw CalendarFileError.empty }

        var byGroup: [String: [CalPeriod]] = [:]
        var earliest: Date? = nil
        for r in rows {
            guard let a = parseISO(r.3), let b = parseISO(r.4) else { continue }
            byGroup[r.0, default: []].append(CalPeriod(kind: r.1, label: r.2, start: a, end: b))
            if earliest == nil || a < earliest! { earliest = a }
        }
        if byGroup.isEmpty { throw CalendarFileError.empty }
        for g in byGroup.keys {
            byGroup[g]?.sort { $0.start < $1.start }
        }

        var startYear = AppTime.calendar.component(.year, from: Date())
        if let e = earliest {
            let y = AppTime.calendar.component(.year, from: e)
            let m = AppTime.calendar.component(.month, from: e)
            startYear = m >= 7 ? y : y - 1
        }
        return CalendarData(startYear: startYear, groups: byGroup, diagnostics: source)
    }

    private static func parseISO(_ s: String) -> Date? {
        let head = String(s.prefix(10))
        let parts = head.split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        var c = DateComponents()
        c.year = y
        c.month = m
        c.day = d
        guard let date = AppTime.calendar.date(from: c) else { return nil }
        return AppTime.calendar.startOfDay(for: date)
    }

    // MARK: - Оригинал PDF (для сверки)

    func loadPDF(pageURL: String) async {
        if document != nil || pdfLoading { return }
        pdfLoading = true
        defer { pdfLoading = false }

        let cache = pdfCacheURL()
        do {
            let pdfURL = try await CalendarStore.findPDFURL(pageURL: pageURL)
            let (downloaded, _) = try await URLSession.shared.data(from: pdfURL)
            guard downloaded.prefix(5) == Data("%PDF-".utf8), let doc = PDFDocument(data: downloaded) else {
                throw SyncError.network("по ссылке лежит не PDF")
            }
            try? downloaded.write(to: cache, options: .atomic)
            document = doc
        } catch {
            if let doc = PDFDocument(url: cache) {
                document = doc
            } else {
                message = "Не удалось загрузить PDF: \(error.localizedDescription)"
            }
        }
    }

    private static func findPDFURL(pageURL: String) async throws -> URL {
        guard let base = URL(string: pageURL) else { throw SyncError.network("неверный адрес страницы графика") }
        let (data, _) = try await URLSession.shared.data(from: base)
        let html = String(decoding: data, as: UTF8.self)

        guard let re = try? NSRegularExpression(pattern: "href=\"([^\"]+\\.pdf)\"[^>]*>([^<]*)",
                                                options: [.caseInsensitive]) else {
            throw SyncError.network("не удалось разобрать страницу")
        }
        var candidates: [(String, String)] = []
        let ns = html as NSString
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            if m.numberOfRanges >= 3 {
                candidates.append((ns.substring(with: m.range(at: 1)), ns.substring(with: m.range(at: 2))))
            }
        }
        if let bare = try? NSRegularExpression(pattern: "href=\"([^\"]+\\.pdf)\"", options: [.caseInsensitive]) {
            for m in bare.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
                let u = ns.substring(with: m.range(at: 1))
                if !candidates.contains(where: { $0.0 == u }) { candidates.append((u, "")) }
            }
        }
        if candidates.isEmpty { throw SyncError.network("на странице нет ссылки на PDF") }

        let negative = ["трудоустройств", "вакан", "работодател", "банк", "заявк", "стипенд"]
        func score(_ c: (String, String)) -> Int {
            let combined = (c.0 + " " + c.1).lowercased()
            if combined.contains("kug") || combined.contains("график") { return 0 }
            if negative.contains(where: { combined.contains($0) }) { return 2 }
            return 1
        }
        let best = candidates.enumerated().sorted { a, b in
            let sa = score(a.element)
            let sb = score(b.element)
            if sa != sb { return sa < sb }
            return a.offset < b.offset
        }.first?.element

        guard let raw = best?.0 else { throw SyncError.network("ссылка на график не найдена") }
        var link = raw
        if link.hasPrefix("//") { link = "https:" + link }
        guard let url = URL(string: link, relativeTo: base)?.absoluteURL else {
            throw SyncError.network("неверная ссылка на график")
        }
        return url
    }
}
