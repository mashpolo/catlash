import Foundation
import os

enum DisplayFormat {
    // ByteCountFormatter uses the system formatting locale.
    private static let locale = Locale.autoupdatingCurrent
    private static let byteUnits = units(style: .decimal, adaptive: true)
    private static let rateUnits = units(style: .decimal, adaptive: false)
    private static let memoryUnits = units(style: .binary, adaptive: true)

    static func bytes(_ count: some BinaryInteger) -> String {
        byteAmount(Double(count), base: 1_000, units: byteUnits)
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        byteAmount(bytesPerSecond, base: 1_000, units: rateUnits) + "/s"
    }

    static func memory(_ count: some BinaryInteger) -> String {
        byteAmount(Double(count), base: 1_024, units: memoryUnits)
    }

    private struct ByteUnit {
        let symbol: String
        let formatter: OSAllocatedUnfairLock<ByteCountFormatter>

        func amount(_ bytes: Double) -> String {
            formatter.withLock { $0.string(from: Measurement(value: bytes, unit: UnitInformationStorage.bytes)) }
        }
    }

    private static func units(style: ByteCountFormatter.CountStyle, adaptive: Bool) -> [ByteUnit] {
        let units: [ByteCountFormatter.Units] = [.useBytes, .useKB, .useMB, .useGB, .useTB, .usePB, .useEB]
        let symbols = style == .binary ? ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"] :
                                         ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
        return zip(units, symbols).map { unit, symbol in
            let formatter = ByteCountFormatter()
            formatter.countStyle = style
            formatter.allowsNonnumericFormatting = false
            formatter.includesUnit = false
            formatter.allowedUnits = unit
            formatter.isAdaptive = adaptive
            return ByteUnit(symbol: symbol, formatter: .init(uncheckedState: formatter))
        }
    }

    private static func byteAmount(_ bytes: Double, base: Int, units: [ByteUnit]) -> String {
        var magnitude = abs(bytes)
        var index = 0
        while magnitude >= Double(base) && index < units.count - 1 {
            magnitude /= Double(base)
            index += 1
        }
        var amount = units[index].amount(bytes)
        if magnitude > Double(base - 1), index < units.count - 1,
           amount == integer(bytes < 0 ? -base : base) {
            index += 1
            amount = units[index].amount(bytes)
        }
        return amount + " " + units[index].symbol
    }

    static func integer<T: BinaryInteger>(_ value: T) -> String {
        value.formatted(IntegerFormatStyle<T>(locale: locale))
    }

    static func dateTime(_ date: Date, relativeTo now: Date = .now,
                         timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let timeFormat: Date.FormatString = "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)"
        let time = date.formatted(.verbatim(timeFormat, locale: locale, timeZone: timeZone, calendar: calendar))
        if calendar.isDate(date, inSameDayAs: now) { return time }

        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        let dateFormat: Date.FormatString = sameYear
            ? "\(month: .defaultDigits)月\(day: .defaultDigits)日"
            : "\(year: .defaultDigits)年\(month: .defaultDigits)月\(day: .defaultDigits)日"
        let day = date.formatted(.verbatim(dateFormat, locale: locale, timeZone: timeZone, calendar: calendar))
        return day + " " + time
    }
}
