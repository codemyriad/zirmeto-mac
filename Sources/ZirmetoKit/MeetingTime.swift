// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// D95: an actual recording instant or an unzoned label, never an artifact stamp.
public struct MeetingTime: Sendable, Equatable {
    public enum Source:String,Sendable {case startedAt,recordedAtUtc,date="DATE",recordedAtLocal}
    public let source:Source
    public let value:String
    public let instant:Date?
    /// One total-order representation for instants and sort-only civil components.
    public let orderingKey:String
    public init(instant:Date) {
        source = .recordedAtUtc;value=Self.utcString(instant);self.instant=instant
        orderingKey=Self.sortKey(for:instant)
    }
    private init(source:Source,value:String,instant:Date? = nil) {
        self.source=source;self.value=value;self.instant=instant
        orderingKey=Self.parsed(source == .recordedAtLocal ? value+"Z" : value)?.key ?? ""
    }
    /// D112 (L-87, S-12 Q17): strict RFC 3339 with explicit offset (-12:00..+14:00 or Z,
    /// never -00:00, seconds floored, no fractional seconds) and a valid Gregorian date/clock.
    private static let strictStartedAtPattern = #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:Z|\+(?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00)|-(?:00:(?:0[1-9]|[1-5][0-9])|(?:0[1-9]|1[01]):[0-5][0-9]|12:00))$"#
    public static func isValidStartedAt(_ value:String) -> Bool {
        guard !value.hasSuffix("-00:00"),
              value.range(of:strictStartedAtPattern,options:.regularExpression) != nil else {return false}
        return stamp(value) != nil
    }
    public static func userStartedAt(_ value:String) -> Self? {
        guard isValidStartedAt(value), let parsed=stamp(value) else {return nil}
        return .init(source:.startedAt,value:value,instant:parsed.date)
    }
    public static func utcOffsetMinutes(of startedAt:String) -> Int? {
        guard isValidStartedAt(startedAt) else {return nil}
        let suffix = startedAt.dropFirst(19)
        if suffix == "Z" { return 0 }
        let sign = suffix.first == "-" ? -1 : 1
        let h = Int(suffix.dropFirst().prefix(2)) ?? 0
        let m = Int(suffix.suffix(2)) ?? 0
        return sign * (h * 60 + m)
    }
    public static func localLabel(ofStartedAt startedAt:String) -> String? {
        guard isValidStartedAt(startedAt) else {return nil}
        return String(startedAt.prefix(19))
    }
    public static func formatStartedAt(_ date:Date,timeZone:TimeZone) -> String {
        let floored = Date(timeIntervalSince1970:date.timeIntervalSince1970.rounded(.down))
        let offsetMinutes = timeZone.secondsFromGMT(for:floored) / 60
        let clampedOffset = min(840,max(-720,offsetMinutes))
        let zone = TimeZone(secondsFromGMT:clampedOffset * 60) ?? TimeZone(secondsFromGMT:0)!
        var calendar = Calendar(identifier:.gregorian); calendar.timeZone = zone
        let c = calendar.dateComponents([.year,.month,.day,.hour,.minute,.second],from:floored)
        let base = String(format:"%04d-%02d-%02dT%02d:%02d:%02d",c.year!,c.month!,c.day!,c.hour!,c.minute!,c.second!)
        if clampedOffset == 0 { return base + "Z" }
        let sign = clampedOffset < 0 ? "-" : "+"
        let absMin = abs(clampedOffset)
        return base + String(format:"%@%02d:%02d",sign,absMin / 60,absMin % 60)
    }
    public static func resolve(meeting:Meeting?,dateTag:String?,x:JSON? = nil,excludeLegacyImportTime:Bool = false) -> Self? {
        if x?["meeting"]?["startedAtSource"]?.string == "user",
           let value = x?["meeting"]?["startedAt"]?.string,
           let resolved = userStartedAt(value) {
            return resolved
        }
        let excludeLegacy = excludeLegacyImportTime || x?["namePrefixSource"]?.string == "import-time"
        if !excludeLegacy, let value = meeting?.startedAt, let resolved = userStartedAt(value) {
            return resolved
        }
        if let value=meeting?.recordedAtUtc,normalizedUTC(value) != nil,let parsed=parsed(value) {
            return .init(source:.recordedAtUtc,value:trimmed(value),instant:parsed.date)
        }
        if excludeLegacy {
            return nil
        }
        if let tag=dateTag,let date=parsed(tag),date.key != meeting.flatMap({parsed($0.createdAtUtc)?.key}) {
            return .init(source:.date,value:trimmed(tag),instant:date.date)
        }
        if let label=meeting?.recordedAtLocal,isValidLocalLabel(label) {return .init(source:.recordedAtLocal,value:label)}
        return nil
    }
    private final class LockedISO8601Formatter: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter: ISO8601DateFormatter
        init() {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            self.formatter = formatter
        }
        func string(from date: Date) -> String {
            lock.withLock { formatter.string(from: date) }
        }
    }
    private static let utcFormatter = LockedISO8601Formatter()
    public static func utcString(_ date:Date) -> String {
        utcFormatter.string(from: date)
    }
    private static func trimmed(_ value:String) -> String {value.trimmingCharacters(in:.whitespacesAndNewlines)}
    /// Legacy DATE accepts the pinned reference reader's spaces and surrounding whitespace.
    /// Shape normalization never substitutes for strict calendar/clock/offset validation.
    public static func normalizedRFC3339(_ value:String) -> String? {
        let value=trimmed(value)
        guard !value.hasSuffix("-00:00"),value.range(of:#"^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt ][0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?([Zz]|[+-][0-9]{2}:[0-9]{2})$"#,options:.regularExpression) != nil else {return nil}
        let normalized=String(value.prefix(10))+"T"+value.dropFirst(11).uppercased()
        return stamp(normalized) == nil ? nil : normalized
    }
    /// Read valid RFC3339 UTC forms, including the reference reader's space separator and
    /// surrounding whitespace; producers write the returned canonical T/Z form.
    public static func normalizedUTC(_ value:String) -> String? {
        guard let normalized=normalizedRFC3339(value),normalized.hasSuffix("Z") else {return nil}
        return normalized
    }
    public static func parseInstant(_ value:String) -> Date? {parsed(value)?.date}
    /// Canonical UTC output, retaining all fractional digits and the same instant.
    public static func canonicalUTC(_ value:String) -> String? {
        guard let parsed=parsed(value) else {return nil}
        let parts=utcParts(parsed.seconds)
        guard (1...9999).contains(parts.year) else {return nil}
        return text(parts,yearWidth:4)+(parsed.fraction.isEmpty ? "" : "."+parsed.fraction)+"Z"
    }
    public static func isValidLocalLabel(_ value:String) -> Bool {civilComponents(value) != nil}
    public var localComponents:DateComponents? {source == .recordedAtLocal ? Self.civilComponents(value) : nil}
    private static func civilComponents(_ value:String) -> DateComponents? {
        guard value.utf8.count==19,value.range(of:#"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}$"#,options:.regularExpression) != nil else {return nil}
        let b=Array(value.utf8),n=fields(b)
        guard valid(n) else {return nil}
        var calendar=Calendar(identifier:.gregorian);calendar.timeZone=TimeZone(secondsFromGMT:0)!
        return DateComponents(calendar:calendar,year:n[0],month:n[1],day:n[2],hour:n[3],minute:n[4],second:n[5])
    }
    /// D112: omit DATE when start is unknown (never mirror createdAtUtc as DATE).
    public static func dateTag(startedAt:String? = nil,recordedAtUtc:String?,createdAtUtc:String,legacy:String?) -> String? {
        if let startedAt, isValidStartedAt(startedAt) {return startedAt}
        if let recordedAtUtc {return recordedAtUtc}
        if let legacy,let date=parsed(legacy),date.key != parsed(createdAtUtc)?.key {return legacy}
        return nil
    }
    private struct Stamp {
        let seconds:Int64
        let fraction:String
        var key:String {
            var fraction=fraction
            while fraction.last=="0" {fraction.removeLast()}
            return MeetingTime.text(MeetingTime.utcParts(seconds),yearWidth:6)+"."+(fraction.isEmpty ? "0" : fraction)
        }
        var date:Date {
            let base=Double(seconds),next=Double(seconds+1)
            let fraction=Double("0."+fraction.prefix(16)) ?? 0
            // Date is display scaffolding. Never let floating rounding cross a day/second.
            return Date(timeIntervalSince1970:min(base+fraction,next.nextDown))
        }
    }
    private static func parsed(_ value:String) -> Stamp? {normalizedRFC3339(value).flatMap(stamp)}
    private static func fields(_ b:[UInt8]) -> [Int] {
        func n(_ a:Int,_ z:Int) -> Int {b[a..<z].reduce(0) {$0*10+Int($1-48)}}
        return [n(0,4),n(5,7),n(8,10),n(11,13),n(14,16),n(17,19)]
    }
    private static func valid(_ n:[Int]) -> Bool {
        guard (1...9999).contains(n[0]),(1...12).contains(n[1]),(0...23).contains(n[3]),(0...59).contains(n[4]),(0...59).contains(n[5]) else {return false}
        let leap=n[0]%4==0 && (n[0]%100 != 0 || n[0]%400==0)
        let days=[31,leap ? 29 : 28,31,30,31,30,31,31,30,31,30,31]
        return (1...days[n[1]-1]).contains(n[2])
    }
    private static func stamp(_ normalized:String) -> Stamp? {
        let b=Array(normalized.utf8),n=fields(b)
        guard valid(n) else {return nil}
        var end=19,fraction=""
        if b[end]==46 {
            end+=1;let first=end
            while b[end]>=48 && b[end]<=57 {end+=1}
            fraction=String(decoding:b[first..<end],as:UTF8.self)
        }
        var offset=0
        if b[end] != 90 {
            let h=Int(b[end+1]-48)*10+Int(b[end+2]-48),m=Int(b[end+4]-48)*10+Int(b[end+5]-48)
            guard h<=23,m<=59 else {return nil}
            offset=(h*3600+m*60)*(b[end]==45 ? -1 : 1)
        }
        let seconds=daysFromCivil(Int64(n[0]),Int64(n[1]),Int64(n[2]))*86400+Int64(n[3]*3600+n[4]*60+n[5]-offset)
        return .init(seconds:seconds,fraction:fraction)
    }
    // Proleptic Gregorian civil/epoch transforms: integer days, no lenient DateFormatter rollover.
    private static func daysFromCivil(_ year:Int64,_ month:Int64,_ day:Int64) -> Int64 {
        let y=year-(month<=2 ? 1 : 0),era=y/400,yoe=y-era*400
        let doy=(153*(month+(month>2 ? -3 : 9))+2)/5+day-1
        return era*146097+yoe*365+yoe/4-yoe/100+doy-719468
    }
    private typealias Parts=(year:Int64,month:Int64,day:Int64,hour:Int64,minute:Int64,second:Int64)
    private static func utcParts(_ seconds:Int64) -> Parts {
        let days=seconds>=0 ? seconds/86400 : (seconds-86399)/86400
        let clock=seconds-days*86400,z=days+719468,era=(z>=0 ? z : z-146096)/146097,doe=z-era*146097
        let yoe=(doe-doe/1460+doe/36524-doe/146096)/365
        var y=yoe+era*400
        let doy=doe-(365*yoe+yoe/4-yoe/100),mp=(5*doy+2)/153,d=doy-(153*mp+2)/5+1,m=mp+(mp<10 ? 3 : -9)
        y += m<=2 ? 1 : 0
        return (y,m,d,clock/3600,clock/60%60,clock%60)
    }
    private static func text(_ p:Parts,yearWidth:Int) -> String {
        String(format:yearWidth==6 ? "%06lld-%02lld-%02lldT%02lld:%02lld:%02lld" : "%04lld-%02lld-%02lldT%02lld:%02lld:%02lld",p.year,p.month,p.day,p.hour,p.minute,p.second)
    }
    /// Sort-only key without allocating a date formatter in comparator hot paths.
    public static func sortKey(for date:Date) -> String {
        let value=date.timeIntervalSince1970,floor=value.rounded(.down)
        guard value.isFinite,abs(floor)<1e15 else {return ""}
        var seconds=Int64(floor),nanoseconds=Int64(((value-floor)*1e9).rounded())
        if nanoseconds==1_000_000_000 {seconds+=1;nanoseconds=0}
        return Stamp(seconds:seconds,fraction:String(format:"%09lld",nanoseconds)).key
    }
}

extension ZirmetoFile {
    public var meetingTime:MeetingTime? {
        meetingTime(excludeLegacyImportTime: false)
    }
    public func meetingTime(excludeLegacyImportTime: Bool) -> MeetingTime? {
        guard state != .invalidZirmetoMetadata,state != .unknownZirmetoFormat else {return nil}
        return MeetingTime.resolve(meeting:manifest?.meeting,dateTag:tags?["DATE"],x:manifest?.raw["x"]?["codemyriad.io"],excludeLegacyImportTime:excludeLegacyImportTime)
    }
    public var userStartedAt:String? {
        guard state != .invalidZirmetoMetadata,state != .unknownZirmetoFormat,
              let x = manifest?.raw["x"]?["codemyriad.io"],
              x["meeting"]?["startedAtSource"]?.string == "user",
              let value = x["meeting"]?["startedAt"]?.string,
              MeetingTime.isValidStartedAt(value) else {return nil}
        return value
    }
}
