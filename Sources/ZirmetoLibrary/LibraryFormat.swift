// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

private final class LibraryFormatterCache: @unchecked Sendable {
    private struct NumberKey: Hashable {
        let locale: Locale
        let minIntegerDigits: Int
        let minFractionDigits: Int
        let maxFractionDigits: Int
    }
    private enum DateKind: Hashable {
        case template(String, isEnglishCommaStripped: Bool)
        case fullDate(isEnglishCommaStripped: Bool)
        case shortTime
    }
    private struct DateKey: Hashable {
        let kind: DateKind
        let formatterLocale: Locale
        let calendarLocale: Locale?
        let timeZone: TimeZone
    }
    static let shared = LibraryFormatterCache()
    private let lock = NSLock()
    private var numbers: [NumberKey: NumberFormatter] = [:]
    private var dates: [DateKey: DateFormatter] = [:]
    private var lists: [Locale: ListFormatter] = [:]
    private var measurements: [String: MeasurementFormatter] = [:]

    init() {
        NotificationCenter.default.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.clear()
        }
        NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: nil) { [weak self] _ in
            self?.clear()
        }
    }

    private func clear() {
        lock.withLock {
            numbers.removeAll(keepingCapacity: false)
            dates.removeAll(keepingCapacity: false)
            lists.removeAll(keepingCapacity: false)
            measurements.removeAll(keepingCapacity: false)
        }
    }

    private func resolvedLocale(_ locale: Locale) -> Locale {
        locale == .autoupdatingCurrent ? Locale.current : locale
    }

    private func resolvedTimeZone(_ timeZone: TimeZone) -> TimeZone {
        timeZone == .autoupdatingCurrent ? TimeZone.current : timeZone
    }

    func formatInteger(_ value: Int64, locale: Locale, padding: Int) -> String {
        let key = NumberKey(locale: resolvedLocale(locale), minIntegerDigits: padding, minFractionDigits: 0, maxFractionDigits: 0)
        return lock.withLock {
            let formatter = cachedNumberFormatter(for: key)
            return formatter.string(from: NSNumber(value: value))!
        }
    }

    func formatTenths(_ decimal: Decimal, locale: Locale) -> String {
        let key = NumberKey(locale: resolvedLocale(locale), minIntegerDigits: 1, minFractionDigits: 1, maxFractionDigits: 1)
        return lock.withLock {
            let formatter = cachedNumberFormatter(for: key)
            return formatter.string(from: NSDecimalNumber(decimal: decimal))!
        }
    }

    private func cachedNumberFormatter(for key: NumberKey) -> NumberFormatter {
        if let existing = numbers[key] { return existing }
        if numbers.count >= 256 { numbers.removeAll(keepingCapacity: true) }
        let formatter = NumberFormatter()
        formatter.locale = key.locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumIntegerDigits = key.minIntegerDigits
        formatter.minimumFractionDigits = key.minFractionDigits
        formatter.maximumFractionDigits = key.maxFractionDigits
        numbers[key] = formatter
        return formatter
    }

    func formatDateTemplate(_ value: Date, template: String, wordLocale: Locale, calendarLocale: Locale, timeZone: TimeZone, language: ZirmetoLanguage) -> String {
        let stripComma = (language == .en && template == "EEEEdMMMMyyyy")
        let key = DateKey(kind: .template(template, isEnglishCommaStripped: stripComma), formatterLocale: resolvedLocale(wordLocale), calendarLocale: resolvedLocale(calendarLocale), timeZone: resolvedTimeZone(timeZone))
        return lock.withLock {
            let formatter: DateFormatter
            if let existing = dates[key] {
                formatter = existing
            } else {
                if dates.count >= 256 { dates.removeAll(keepingCapacity: true) }
                let created = DateFormatter()
                created.locale = key.formatterLocale
                var c = Calendar(identifier: .gregorian)
                c.locale = key.calendarLocale
                c.timeZone = key.timeZone
                created.calendar = c
                created.timeZone = key.timeZone
                created.setLocalizedDateFormatFromTemplate(template)
                if stripComma { created.dateFormat = "EEEE d MMMM yyyy" }
                dates[key] = created
                formatter = created
            }
            return formatter.string(from: value)
        }
    }

    func formatAbsoluteDate(_ value: Date, wordLocale: Locale, calendarLocale: Locale, timeZone: TimeZone, language: ZirmetoLanguage) -> String {
        let stripComma = (language == .en)
        let key = DateKey(kind: .fullDate(isEnglishCommaStripped: stripComma), formatterLocale: resolvedLocale(wordLocale), calendarLocale: resolvedLocale(calendarLocale), timeZone: resolvedTimeZone(timeZone))
        return lock.withLock {
            let formatter: DateFormatter
            if let existing = dates[key] {
                formatter = existing
            } else {
                if dates.count >= 256 { dates.removeAll(keepingCapacity: true) }
                let created = DateFormatter()
                created.locale = key.formatterLocale
                var c = Calendar(identifier: .gregorian)
                c.locale = key.calendarLocale
                c.timeZone = key.timeZone
                created.calendar = c
                created.timeZone = key.timeZone
                created.dateStyle = .full
                created.timeStyle = .none
                if stripComma { created.dateFormat = "EEEE d MMMM yyyy" }
                dates[key] = created
                formatter = created
            }
            return formatter.string(from: value)
        }
    }

    func formatRowTime(_ value: Date, locale: Locale, timeZone: TimeZone) -> String {
        let key = DateKey(kind: .shortTime, formatterLocale: resolvedLocale(locale), calendarLocale: nil, timeZone: resolvedTimeZone(timeZone))
        return lock.withLock {
            let formatter: DateFormatter
            if let existing = dates[key] {
                formatter = existing
            } else {
                if dates.count >= 256 { dates.removeAll(keepingCapacity: true) }
                let created = DateFormatter()
                created.locale = key.formatterLocale
                created.timeZone = key.timeZone
                created.dateStyle = .none
                created.timeStyle = .short
                dates[key] = created
                formatter = created
            }
            return formatter.string(from: value)
        }
    }

    func formatList(_ values: [String], locale: Locale) -> String {
        let keyLocale = resolvedLocale(locale)
        return lock.withLock {
            let formatter: ListFormatter
            if let existing = lists[keyLocale] {
                formatter = existing
            } else {
                if lists.count >= 64 { lists.removeAll(keepingCapacity: true) }
                let created = ListFormatter()
                created.locale = keyLocale
                lists[keyLocale] = created
                formatter = created
            }
            return formatter.string(from: values) ?? values.joined(separator: ", ")
        }
    }

    func formatGigabytesUnit(languageRawValue: String) -> String {
        lock.withLock {
            let formatter: MeasurementFormatter
            if let existing = measurements[languageRawValue] {
                formatter = existing
            } else {
                if measurements.count >= 32 { measurements.removeAll(keepingCapacity: true) }
                let created = MeasurementFormatter()
                created.locale = Locale(identifier: languageRawValue)
                created.unitStyle = .short
                created.unitOptions = .providedUnit
                measurements[languageRawValue] = created
                formatter = created
            }
            return formatter.string(from: UnitInformationStorage.gigabytes)
        }
    }
}

/// Phrases follow the UI language; dates/numbers follow the independent regional locale.
/// Explicit clocks/zones keep fixtures deterministic.
public struct LibraryFormat: Sendable {
    public let timeZone: TimeZone
    public let now: Date
    public let locale: Locale
    public let language: ZirmetoLanguage
    public init(timeZone: TimeZone = .current, now: Date = Date(), locale: Locale = .current, language: ZirmetoLanguage = .system) { self.timeZone = timeZone; self.now = now; self.locale = locale; self.language = language }
    private var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.locale = locale; c.timeZone = timeZone; return c }
    /// D50.3: date words and their pattern follow the UI language (English is en-GB);
    /// the clock, separators and all-numeric dates stay with `locale`.
    private var wordLocale: Locale { Locale(identifier: language == .en ? "en_GB" : language.rawValue) }
    private func date(_ value: Date, template: String) -> String {
        LibraryFormatterCache.shared.formatDateTemplate(value, template: template, wordLocale: wordLocale, calendarLocale: locale, timeZone: timeZone, language: language)
    }
    static func text(_ id:String,_ values:[String:String]=[:],locale:Locale,language:ZirmetoLanguage,omitting:Set<String>=[])->String {
        LibraryLocalization.shared.text(id,values,language:language,locale:locale,omitting:omitting)
    }
    private static func number(_ value:Int64,locale:Locale,padding:Int=1)->String {
        LibraryFormatterCache.shared.formatInteger(value, locale: locale, padding: padding)
    }
    public static func position(_ ms:Int64,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        let s=max(0,ms)/1000
        return text("format.position",["hh":number(s/3600,locale:locale,padding:2),"mm":number((s/60)%60,locale:locale,padding:2),"ss":number(s%60,locale:locale,padding:2)],locale:locale,language:language)
    }
    /// D-1172: compact timestamp dropping hours under an hour (`00:12` / `0:12`), keeping `h:mm:ss` (`1:02:15`) at or above an hour.
    public static func compactPosition(_ ms: Int64, durationMs: Int64? = nil, padMinutes: Bool = true, locale: Locale = .current) -> String {
        let s = max(0, ms) / 1000
        let totalSeconds = max(s, max(0, durationMs ?? 0) / 1000)
        if totalSeconds >= 3600 {
            return [number(s / 3600, locale: locale), number((s / 60) % 60, locale: locale, padding: 2), number(s % 60, locale: locale, padding: 2)].joined(separator: ":")
        }
        return [number(s / 60, locale: locale, padding: padMinutes ? 2 : 1), number(s % 60, locale: locale, padding: 2)].joined(separator: ":")
    }
    /// D108 §10 (Mac player only): `m:ss` (unpadded minutes) for meetings under an hour;
    /// `h:mm:ss` (unpadded hours, 2-digit minutes and seconds) for meetings of an hour or longer.
    public static func playerTime(_ ms:Int64,durationMs:Int64,locale:Locale = .current)->String {
        let s=max(0,ms)/1000
        let totalSeconds=max(0,durationMs)/1000
        if totalSeconds>=3600 {
            return [number(s/3600,locale:locale),number((s/60)%60,locale:locale,padding:2),number(s%60,locale:locale,padding:2)].joined(separator:":")
        }
        return [number(s/60,locale:locale),number(s%60,locale:locale,padding:2)].joined(separator:":")
    }
    public static func liveBadge(_ ms:Int64,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        let s=max(0,ms)/1000
        if s>=3600 {return [number(s/3600,locale:locale),number((s/60)%60,locale:locale,padding:2),number(s%60,locale:locale,padding:2)].joined(separator:":")}
        return [number(s/60,locale:locale),number(s%60,locale:locale,padding:2)].joined(separator:":")
    }
    public static func liveBig(_ ms:Int64,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {position(ms,locale:locale,language:language)}
    public static func meetingDuration(_ ms:Int64,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        let m=max(0,ms)/60000
        if m==0 {return text("format.meetingDuration.underMinute",locale:locale,language:language)}
        if m<60 {return text("format.meetingDuration.minutes",["m":number(m,locale:locale)],locale:locale,language:language)}
        return text("format.meetingDuration.hours",["h":number(m/60,locale:locale),"mm":number(m%60,locale:locale,padding:2)],locale:locale,language:language)
    }
    public static func talkTime(_ ms:Int64,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        let s=max(0,ms)/1000
        // h/min/s are invariant symbols in the shared glossary; numbers still
        // use the platform formatter. Full phrases come from the catalog.
        if s<60 {return number(s,locale:locale)+" s"}
        if s<3600 {return text("format.talkTime",["m":number(s/60,locale:locale),"s":number(s%60,locale:locale)],locale:locale,language:language)}
        return meetingDuration(ms,locale:locale,language:language)
    }
    /// Recording details (D58.4): never rounded down to whole minutes. Whole seconds under a
    /// minute, minutes and seconds under an hour (talkTime). A positive amount under one second
    /// shows as 1 s, never as 0 s; the low-audio line has its own words for that (underSecond).
    public static func detailsDuration(_ ms:Int64,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        talkTime(ms > 0 ? max(1000,ms) : ms,locale:locale,language:language)
    }
    public static func confirmedSpeech(_ ms:Int64,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        text("format.confirmedSpeech",["duration":meetingDuration(ms,locale:locale,language:language)],locale:locale,language:language)
    }
    public func dayGroup(_ at:Date)->String {
        if calendar.isDate(at,inSameDayAs:now) {return Self.text("format.today",locale:locale,language:language)}
        if let yesterday=calendar.date(byAdding:.day,value:-1,to:now),calendar.isDate(at,inSameDayAs:yesterday) {return Self.text("format.yesterday",locale:locale,language:language)}
        return date(at,template:calendar.component(.year,from:at)==calendar.component(.year,from:now) ? "EEEEdMMMM" : "EEEEdMMMMyyyy")
    }
    /// D50.3 absolute date (no time): the full-date words and CLDR pattern follow the UI
    /// language (en-GB for English, without the optional comma).
    public func absoluteDate(_ at:Date)->String {
        LibraryFormatterCache.shared.formatAbsoluteDate(at, wordLocale: wordLocale, calendarLocale: locale, timeZone: timeZone, language: language)
    }
    /// D50.3 absolute date line: `absoluteDate`, then the clock (which follows `locale`) and
    /// the duration.
    public func absoluteDateLine(_ at:Date,durationMs:Int64?)->String {
        absoluteDate(at)+", "+rowTime(at)+(durationMs.map {" · "+Self.meetingDuration($0,locale:locale,language:language)} ?? "")
    }
    public func rowTime(_ at:Date)->String {
        LibraryFormatterCache.shared.formatRowTime(at, locale: locale, timeZone: timeZone)
    }
    /// List conjunctions belong to the UI language, independently of the region.
    public func list(_ values:[String])->String {
        LibraryFormatterCache.shared.formatList(values, locale: wordLocale)
    }
    static func subtitleID(received: Bool, transcribedOnAnotherDevice: Bool) -> String {
        received ? (transcribedOnAnotherDevice ? "format.previewSubtitle.importedOtherDevice" : "format.previewSubtitle.received") : "format.previewSubtitle"
    }
    public func previewSubtitle(_ at:Date,durationMs:Int64?,received:Bool=false,transcribedOnAnotherDevice:Bool=false)->String {
        Self.text(Self.subtitleID(received: received, transcribedOnAnotherDevice: transcribedOnAnotherDevice),
            ["day":dayGroup(at),"time":rowTime(at),"duration":durationMs.map {Self.meetingDuration($0,locale:locale,language:language)} ?? ""],
            locale:locale,language:language,omitting:durationMs == nil ? ["duration"] : [])
    }

    public func searchDate(_ at:Date)->String {
        if calendar.isDate(at,inSameDayAs:now) {return Self.text("format.today",locale:locale,language:language)}
        if let yesterday=calendar.date(byAdding:.day,value:-1,to:now),calendar.isDate(at,inSameDayAs:yesterday) {return Self.text("format.yesterday",locale:locale,language:language)}
        return date(at,template:calendar.component(.year,from:at)==calendar.component(.year,from:now) ? "dMMMM" : "dMMMMyyyy")
    }
    public func searchContext(_ at:Date,durationMs:Int64?,positionMs:Int64)->String {
        Self.text("format.searchContext",["day":dayGroup(at),"time":rowTime(at),"duration":durationMs.map {Self.meetingDuration($0,locale:locale,language:language)} ?? "",
            "position":Self.position(positionMs,locale:locale,language:language)],locale:locale,language:language,omitting:durationMs == nil ? ["duration"] : [])
    }
    public static func rowMeta(durationMs:Int64?,names:[String],locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        let first=names.prefix(3).joined(separator:", ")
        let namesText=names.count>3 ? text("format.rowMeta.overflow",["names":first,"k":String(names.count-3)],locale:locale,language:language) : first
        return [durationMs.map {meetingDuration($0,locale:locale,language:language)},namesText.isEmpty ? nil : namesText].compactMap {$0}.joined(separator:" · ")
    }
    public static func eta(_ minutes:Int64,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        minutes<=0 ? text("states.badge.transcribing.underMinute",locale:locale,language:language) : text("states.badge.transcribing",["n":String(minutes)],locale:locale,language:language)
    }
    public static func searchCount(places:Int64,meetings:Int64,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        let placeCount=text("format.searchCount.places",["n":String(places)],locale:locale,language:language)
        let meetingCount=text("format.searchCount.meetings",["n":String(meetings)],locale:locale,language:language)
        return text("format.searchCount.join",["places":placeCount,"meetings":meetingCount],locale:locale,language:language)
    }
    public static func size(bytes:Int64,approximate:Bool=false,locale:Locale = .current,language:ZirmetoLanguage = .system)->String {
        let bytes=max(0,bytes),unit:Int64=1_048_576
        let mb=bytes/unit+(bytes%unit>=unit/2 ? 1 : 0),kb=bytes/1024+(bytes%1024>=512 ? 1 : 0)
        let value:String
        if bytes<unit && kb<1000 {value=text("format.size.kb",["n":String(bytes==0 ? 0 : max(1,kb))],locale:locale,language:language)}
        else if mb<1000 {value=text("format.size",["n":String(mb)],locale:locale,language:language)}
        else {
            let gb:Int64=1_073_741_824,fractional=(bytes%gb)*10
            let tenths=(bytes/gb)*10+fractional/gb+(fractional%gb>=gb/2 ? 1 : 0)
            let count=LibraryFormatterCache.shared.formatTenths(Decimal(tenths)/10, locale: locale)
            let unit=LibraryFormatterCache.shared.formatGigabytesUnit(languageRawValue: language.rawValue)
            value=[count,unit].joined(separator:" ")
        }
        return approximate ? text("format.size.approx",["size":value],locale:locale,language:language) : value
    }
}
