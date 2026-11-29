import Foundation
import PDFKit

struct CalEvent {
    var group: String
    var week: Int
    var weekday: Int
    var kind: String
    var label: String
}

struct PageParse {
    var events: [CalEvent]
    var hasWeekRow: Bool
    var groups: Int
}

/// Разбор PDF «Календарный учебный график».
/// В файле пустая ячейка = обычная учёба, коды стоят только в особые недели:
/// К, ПА, УП1, ПП2, ПДП, Д, ЭМ, ДЭ, ГИА, ЭК/КЭ, х.
/// Строки таблицы определяем по подписям «Пн…Сб» слева, группы — по названию рядом
/// с блоком из шести строк, колонки — по номерам недель 1–52 вверху страницы.
enum CalendarParser {

    private struct Row {
        var cy: Double
        var g: [Glyph]
    }

    private struct NameWord {
        var t: String
        var cx: Double
        var cy: Double
    }

    private static let weekdayNames: [String] = ["пн", "вт", "ср", "чт", "пт", "сб"]

    private static let legend: [String: String] = [
        "к": "Каникулы",
        "па": "Промежуточная аттестация (сессия)",
        "гиа": "Государственная итоговая аттестация",
        "пдп": "Преддипломная практика",
        "д": "Демонстрационный экзамен",
        "эм": "Экзамен по модулю",
        "эк": "Квалификационный экзамен",
        "кэ": "Квалификационный экзамен",
        "дэ": "Демонстрационный экзамен",
        "х": "Выходной день"
    ]

    private static let practiceRe: NSRegularExpression = {
        return try! NSRegularExpression(pattern: "^(уп|пп)[\\s\\-]*(\\d*)$")
    }()

    private static let romanRe: NSRegularExpression = {
        return try! NSRegularExpression(pattern: "^[IVX]+(?=[А-ЯЁ])")
    }()

    // MARK: - Публичный вход

    static func parse(data: Data) -> CalendarData? {
        guard let doc = PDFDocument(data: data), doc.pageCount > 0 else { return nil }

        let firstText = doc.page(at: 0)?.string ?? ""
        var note = ""
        var startYear = findStartYear(firstText) ?? 0
        if startYear == 0 {
            let c = AppTime.calendar.dateComponents([.year, .month], from: Date())
            let y = c.year ?? 2026
            startYear = (c.month ?? 9) >= 7 ? y : y - 1
            note += "учебный год в PDF не найден, взят \(startYear)–\(startYear + 1); "
        }

        var events: [CalEvent] = []
        var pages = 0
        var withWeekRow = 0
        var blocksFound = 0
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            pages += 1
            let glyphs = PDFGlyphs.glyphs(of: page)
            if glyphs.count < 200 { continue }
            let r = parsePage(glyphs)
            if r.hasWeekRow { withWeekRow += 1 }
            blocksFound += r.groups
            events.append(contentsOf: r.events)
        }

        let groups = buildPeriods(events, startYear: startYear)
        note += "год \(startYear); страниц \(pages), со строкой недель \(withWeekRow), блоков групп \(blocksFound), "
        note += "групп с периодами \(groups.count), периодов \(groups.values.reduce(0) { $0 + $1.count })"
        return CalendarData(startYear: startYear, groups: groups, diagnostics: note)
    }

    // MARK: - Учебный год

    static func findStartYear(_ text: String) -> Int? {
        guard let re = try? NSRegularExpression(pattern: "(\\d{4})\\s*[-–—/]\\s*(\\d{4})") else { return nil }
        let ns = text as NSString
        var best: Int? = nil
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges == 3,
                  let y1 = Int(ns.substring(with: m.range(at: 1))),
                  let y2 = Int(ns.substring(with: m.range(at: 2))) else { continue }
            if y2 != y1 + 1 { continue }
            let from = max(0, m.range.location - 60)
            let to = min(ns.length, m.range.location + m.range.length + 60)
            let near = ns.substring(with: NSRange(location: from, length: to - from)).lowercased()
            if near.contains("учебн") || near.contains("график") { return y1 }
            if best == nil { best = y1 }
        }
        return best
    }

    // MARK: - Коды

    /// Берём только известные коды — никакого постороннего текста (легенда, заголовки).
    private static func classify(_ raw: String) -> (String, String)? {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty || v == "*" { return nil }
        let low = v.lowercased()
        if let l = legend[low] { return (low, l) }
        let ns = low as NSString
        if let m = practiceRe.firstMatch(in: low, range: NSRange(location: 0, length: ns.length)),
           m.numberOfRanges == 3 {
            let prefix = ns.substring(with: m.range(at: 1))
            var digits = ns.substring(with: m.range(at: 2))
            let trimmed = String(digits.drop(while: { $0 == "0" }))
            if !trimmed.isEmpty { digits = trimmed }
            let base = prefix == "уп" ? "Учебная практика" : "Производственная практика"
            return (prefix, (base + " " + digits).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func cleanName(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = t as NSString
        if let m = romanRe.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) {
            t = ns.replacingCharacters(in: m.range, with: "")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isGroupCode(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count < 2 || t.count > 25 { return false }
        if !t.contains(where: { $0.isNumber }) { return false }
        if !t.contains(where: { $0.isLetter }) { return false }
        let bad = ["отделение", "программ", "направлен", "дни недел", "сервиса", "питания", "красоты",
                   "моды", "управления", "коммерции", "экономики", "обучение", "практика", "аттестация"]
        let low = t.lowercased()
        for b in bad where low.contains(b) { return false }
        return true
    }

    // MARK: - Геометрия

    private static func median(_ xs: [Double]) -> Double {
        if xs.isEmpty { return 0 }
        let s = xs.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    private static func clusterRows(_ glyphs: [Glyph], tol: Double) -> [Row] {
        let gs = glyphs.sorted { $0.cy > $1.cy }
        var rows: [Row] = []
        for g in gs {
            if let li = rows.indices.last, abs(rows[li].cy - g.cy) <= tol {
                rows[li].g.append(g)
                let n = Double(rows[li].g.count)
                rows[li].cy += (g.cy - rows[li].cy) / n
            } else {
                rows.append(Row(cy: g.cy, g: [g]))
            }
        }
        return rows
    }

    /// Слова по зазору: новый символ начинает новое слово, если зазор ≥ ratio × ширины.
    private static func splitWords(_ glyphs: [Glyph], ratio: Double) -> [[Glyph]] {
        let gl = glyphs.sorted { $0.cx < $1.cx }
        var words: [[Glyph]] = []
        var cur: [Glyph] = []
        for g in gl {
            if let last = cur.last, (g.cx - g.w / 2) - (last.cx + last.w / 2) >= ratio * g.w {
                words.append(cur)
                cur = []
            }
            cur.append(g)
        }
        if !cur.isEmpty { words.append(cur) }
        return words
    }

    private static func nearestColumn(_ xs: [Double], _ x: Double) -> Int {
        var best = 0
        var bestD = Double.greatestFiniteMagnitude
        for (i, v) in xs.enumerated() {
            let d = abs(v - x)
            if d < bestD {
                bestD = d
                best = i
            }
        }
        return best
    }

    private static func findWeekRow(_ rows: [Row]) -> (Int, [Double])? {
        for (ri, r) in rows.enumerated() {
            let gl = r.g.sorted { $0.cx < $1.cx }
            var words: [[Glyph]] = []
            var cur: [Glyph] = []
            for g in gl {
                if let last = cur.last, (g.cx - g.w / 2) - (last.cx + last.w / 2) > max(0.8 * g.w, 1.0) {
                    words.append(cur)
                    cur = []
                }
                cur.append(g)
            }
            if !cur.isEmpty { words.append(cur) }

            var nums: [(Int, Double)?] = []
            for w in words {
                let t = String(w.map { $0.ch })
                if let v = Int(t), t.allSatisfy({ $0.isNumber }) {
                    nums.append((v, w.reduce(0) { $0 + $1.cx } / Double(w.count)))
                } else {
                    nums.append(nil)
                }
            }
            for (i, n) in nums.enumerated() {
                guard let first = n, first.0 == 1 else { continue }
                var seq: [Double] = [first.1]
                var ok = true
                for k in 1..<52 {
                    let j = i + k
                    if j >= nums.count { ok = false; break }
                    guard let item = nums[j], item.0 == k + 1 else { ok = false; break }
                    seq.append(item.1)
                }
                if ok { return (ri, seq) }
            }
        }
        return nil
    }

    /// Содержимое ячеек одной строки: колонка (0…51) → код.
    private static func cells(_ gl: [Glyph], xs: [Double], pitch: Double) -> [Int: String] {
        var d: [Int: String] = [:]
        for w in splitWords(gl, ratio: 0.25) {
            guard let f = w.first, let l = w.last else { continue }
            let width = (l.cx + l.w / 2) - (f.cx - f.w / 2)
            if width <= 1.4 * pitch {
                let cx = w.reduce(0) { $0 + $1.cx } / Double(w.count)
                let ci = nearestColumn(xs, cx)
                if abs(xs[ci] - cx) <= 0.6 * pitch {
                    d[ci, default: ""] += String(w.map { $0.ch })
                }
            } else {
                for g in w {
                    let ci = nearestColumn(xs, g.cx)
                    if abs(xs[ci] - g.cx) <= 0.6 * pitch {
                        d[ci, default: ""] += String(g.ch)
                    }
                }
            }
        }
        return d
    }

    // MARK: - Одна страница

    static func parsePage(_ glyphs: [Glyph]) -> PageParse {
        let medH = median(glyphs.map { $0.h })
        let medW = median(glyphs.map { $0.w })
        let tol = 0.55 * medH
        let rows = clusterRows(glyphs, tol: tol)
        guard let found = findWeekRow(rows) else {
            return PageParse(events: [], hasWeekRow: false, groups: 0)
        }
        let xs = found.1
        var diffs: [Double] = []
        for i in 0..<(xs.count - 1) { diffs.append(xs[i + 1] - xs[i]) }
        let pitch = median(diffs)
        if pitch <= 0 { return PageParse(events: [], hasWeekRow: true, groups: 0) }
        let left = xs[0] - pitch / 2
        let right = xs[xs.count - 1] + pitch / 2
        let weekY = rows[found.0].cy

        let below = glyphs.filter { $0.cy < weekY - tol }
        let area = below.filter { $0.cx >= left && $0.cx <= right }
        let lefty = below.filter { $0.cx < left }

        // Подписи дней недели рядом с таблицей — якоря строк
        let near = lefty.filter { $0.cx >= left - 8 * pitch }
        var labels: [(wd: Int, cy: Double)] = []
        for r in clusterRows(near, tol: tol) {
            for w in splitWords(r.g, ratio: 0.25) {
                let t = String(w.map { $0.ch }).lowercased()
                if let wd = weekdayNames.firstIndex(of: t) {
                    labels.append((wd: wd, cy: r.cy))
                }
            }
        }
        labels.sort { $0.cy > $1.cy }

        var blocks: [[(wd: Int, cy: Double)]] = []
        var cur: [(wd: Int, cy: Double)] = []
        func flush() {
            var ok = cur.count == 6
            if ok {
                for (i, l) in cur.enumerated() where l.wd != i { ok = false }
            }
            if ok { blocks.append(cur) }
            cur = []
        }
        for lab in labels {
            if let last = cur.last, lab.wd != last.wd + 1 { flush() }
            cur.append(lab)
        }
        flush()
        if blocks.isEmpty { return PageParse(events: [], hasWeekRow: true, groups: 0) }

        var gaps: [Double] = []
        for b in blocks {
            for i in 0..<5 { gaps.append(b[i].cy - b[i + 1].cy) }
        }
        let rowPitch = median(gaps)
        let rtol = 0.5 * rowPitch

        // Названия групп слева
        var names: [NameWord] = []
        for r in clusterRows(lefty, tol: tol) {
            let gl = r.g.sorted { $0.cx < $1.cx }
            var words: [[Glyph]] = []
            var curW: [Glyph] = []
            for g in gl {
                if let last = curW.last, (g.cx - g.w / 2) - (last.cx + last.w / 2) > max(1.5 * medW, 2.0) {
                    words.append(curW)
                    curW = []
                }
                curW.append(g)
            }
            if !curW.isEmpty { words.append(curW) }
            for w in words {
                names.append(NameWord(t: String(w.map { $0.ch }),
                                      cx: w.reduce(0) { $0 + $1.cx } / Double(w.count),
                                      cy: r.cy))
            }
        }
        names.sort { $0.cy > $1.cy }
        var joined: [NameWord] = []
        for n in names {
            var target: Int? = nil
            for (i, j) in joined.enumerated() {
                let wraps = j.t.hasSuffix("-") || j.t.hasSuffix("–")
                let dy = j.cy - n.cy
                if wraps && dy > 0 && dy < 2.2 * medH + rowPitch && abs(j.cx - n.cx) < 25 {
                    target = i
                    break
                }
            }
            if let ti = target {
                joined[ti].t += n.t
                joined[ti].cy = (joined[ti].cy + n.cy) / 2
            } else {
                joined.append(n)
            }
        }
        var cand: [(String, Double)] = []
        for n in joined {
            let t = cleanName(n.t)
            if isGroupCode(t) { cand.append((t, n.cy)) }
        }

        var events: [CalEvent] = []
        var used = 0
        for b in blocks {
            let top = b[0].cy + rowPitch / 2
            let bottom = b[5].cy - rowPitch / 2
            let mid = (top + bottom) / 2
            let inside = cand.filter { $0.1 >= bottom && $0.1 <= top }
            guard let pick = inside.min(by: { abs($0.1 - mid) < abs($1.1 - mid) }) else { continue }
            used += 1
            for lab in b {
                let rowGlyphs = area.filter { abs($0.cy - lab.cy) <= rtol }
                for (ci, text) in cells(rowGlyphs, xs: xs, pitch: pitch) {
                    if let c = classify(text) {
                        events.append(CalEvent(group: pick.0, week: ci + 1, weekday: lab.wd, kind: c.0, label: c.1))
                    }
                }
            }
        }
        return PageParse(events: events, hasWeekRow: true, groups: used)
    }

    // MARK: - События → периоды (как в боте)

    static func buildPeriods(_ events: [CalEvent], startYear: Int) -> [String: [CalPeriod]] {
        let cal = AppTime.calendar
        var comps = DateComponents()
        comps.year = startYear
        comps.month = 9
        comps.day = 1
        guard let sept1 = cal.date(from: comps) else { return [:] }
        let anchor = AppTime.monday(of: sept1)

        var byGroup: [String: [(Date, String, String)]] = [:]
        for e in events {
            let off = 7 * (e.week - 1) + e.weekday
            byGroup[e.group, default: []].append((AppTime.addDays(anchor, off), e.kind, e.label))
        }

        var result: [String: [CalPeriod]] = [:]
        for (group, recsRaw) in byGroup {
            let recs = recsRaw.sorted { $0.0 < $1.0 }
            var out: [CalPeriod] = []
            var cur: CalPeriod? = nil
            var prev: Date? = nil
            for (d, kind, label) in recs {
                var continuous = false
                if let p = prev, let c = cur, c.kind == kind {
                    let days = cal.dateComponents([.day], from: p, to: d).day ?? 99
                    continuous = days <= 2
                }
                if continuous, var c = cur {
                    c.end = d
                    cur = c
                } else {
                    if let c = cur { out.append(c) }
                    cur = CalPeriod(kind: kind, label: label, start: d, end: d)
                }
                prev = d
            }
            if let c = cur { out.append(c) }
            result[group] = out
        }
        return result
    }
}
