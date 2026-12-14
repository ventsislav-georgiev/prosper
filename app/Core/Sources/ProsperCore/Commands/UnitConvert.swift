import Foundation

/// Deterministic unit conversion for the command runner. Units are Foundation
/// `Dimension`s, but every one is built here with an explicit
/// `UnitConverterLinear` coefficient (and constant, for temperature), never
/// from Foundation's predefined members (`UnitLength.miles` ...): swift-
/// corelibs-foundation ships other coefficients than Darwin (mile 1609.34 vs
/// 1609.344 m), so the predefined members would print different numbers on
/// Windows. The numbers below are the values Darwin ships (the exact
/// definition where Darwin ships the exact one, Darwin's rounded value where it
/// does not: pound 0.453592, gallon 3.78541 ...), which keeps the Mac output
/// byte-identical and the Lua `units` extension in parity. Parses `"<n> <unit> to <unit>"` (also `in`,
/// `->`). Conversion only succeeds when both units share a category. Pure and
/// synchronous.
public enum UnitConvert {

    public struct Result {
        public let value: Double
        public let fromUnit: String
        public let toUnit: String
        /// Pretty result, e.g. "525960 minutes".
        public let formatted: String
    }

    /// A unit known to the converter, tagged by its category so we only convert
    /// within a category (length↔length, never length↔mass).
    private struct Entry {
        let category: String
        let unit: Dimension
        let display: String // canonical display name
    }

    /// Attempts a conversion. Returns nil if the input isn't a `<n> <unit> to
    /// <unit>` form or the units are incompatible.
    public static func convert(_ input: String) -> Result? {
        guard let parsed = parse(input) else { return nil }
        guard let from = lookup(parsed.fromUnit), let to = lookup(parsed.toUnit) else { return nil }
        guard from.category == to.category else { return nil }

        // Same display name = same unit (aliases share it): no round trip.
        let converted: Double
        if from.display == to.display {
            converted = parsed.value
        } else {
            let base = from.unit.converter.baseUnitValue(fromValue: parsed.value)
            converted = to.unit.converter.value(fromBaseUnitValue: base)
        }
        let formatted = "\(Calc.format(converted)) \(to.display)"
        return Result(
            value: converted,
            fromUnit: from.display,
            toUnit: to.display,
            formatted: formatted
        )
    }

    // MARK: - Parsing

    private struct Parsed {
        let value: Double
        let fromUnit: String
        let toUnit: String
    }

    private static func parse(_ input: String) -> Parsed? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        // Split on " to " / " in " / "->". Take the first separator occurrence.
        let separators = [" to ", " in ", "->", " → "]
        var lhs = "", rhs = ""
        var found = false
        for sep in separators {
            if let range = trimmed.range(of: sep) {
                lhs = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                rhs = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                found = true
                break
            }
        }
        guard found, !rhs.isEmpty else { return nil }

        // LHS = "<number> <unit>". Pull a leading number off the front.
        var numStr = ""
        var idx = lhs.startIndex
        while idx < lhs.endIndex {
            let c = lhs[idx]
            if c.isNumber || c == "." || c == "-" || c == "+" || c == "," || c == "_" {
                if c != "," && c != "_" { numStr.append(c) }
                idx = lhs.index(after: idx)
            } else {
                break
            }
        }
        guard let value = Double(numStr) else { return nil }
        let fromUnit = String(lhs[idx...]).trimmingCharacters(in: .whitespaces)
        guard !fromUnit.isEmpty else { return nil }
        return Parsed(value: value, fromUnit: fromUnit, toUnit: rhs)
    }

    // MARK: - Registry

    private static func lookup(_ raw: String) -> Entry? {
        let key = normalizeUnit(raw)
        return registry[key]
    }

    /// Strips a trailing plural "s" so "minutes" matches "minute".
    private static func normalizeUnit(_ raw: String) -> String {
        let k = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if k.count > 2, k.hasSuffix("s"), registry[String(k.dropLast())] != nil {
            return String(k.dropLast())
        }
        return k
    }

    /// Alias → Entry. Keys are singular/abbreviation forms; plurals handled by
    /// `normalizeUnit`.
    private static let registry: [String: Entry] = {
        var r: [String: Entry] = [:]
        func add(_ aliases: [String], _ category: String, _ unit: Dimension, _ display: String) {
            for a in aliases { r[a] = Entry(category: category, unit: unit, display: display) }
        }

        // Length
        add(["mm", "millimeter", "millimetre"], "length", UnitLength(symbol: "mm", converter: UnitConverterLinear(coefficient: 0.001)), "mm")
        add(["cm", "centimeter", "centimetre"], "length", UnitLength(symbol: "cm", converter: UnitConverterLinear(coefficient: 0.01)), "cm")
        add(["m", "meter", "metre"], "length", UnitLength(symbol: "m", converter: UnitConverterLinear(coefficient: 1)), "m")
        add(["km", "kilometer", "kilometre"], "length", UnitLength(symbol: "km", converter: UnitConverterLinear(coefficient: 1000)), "km")
        add(["in", "inch", "\""], "length", UnitLength(symbol: "in", converter: UnitConverterLinear(coefficient: 0.0254)), "in")
        add(["ft", "foot", "feet"], "length", UnitLength(symbol: "ft", converter: UnitConverterLinear(coefficient: 0.3048)), "ft")
        add(["yd", "yard"], "length", UnitLength(symbol: "yd", converter: UnitConverterLinear(coefficient: 0.9144)), "yd")
        add(["mi", "mile"], "length", UnitLength(symbol: "mi", converter: UnitConverterLinear(coefficient: 1609.344)), "mi")
        add(["nmi", "nauticalmile"], "length", UnitLength(symbol: "nmi", converter: UnitConverterLinear(coefficient: 1852)), "nmi")

        // Mass
        add(["mg", "milligram"], "mass", UnitMass(symbol: "mg", converter: UnitConverterLinear(coefficient: 0.000001)), "mg")
        add(["g", "gram", "gramme"], "mass", UnitMass(symbol: "g", converter: UnitConverterLinear(coefficient: 0.001)), "g")
        add(["kg", "kilogram"], "mass", UnitMass(symbol: "kg", converter: UnitConverterLinear(coefficient: 1)), "kg")
        add(["t", "tonne", "metricton"], "mass", UnitMass(symbol: "t", converter: UnitConverterLinear(coefficient: 1000)), "t")
        add(["oz", "ounce"], "mass", UnitMass(symbol: "oz", converter: UnitConverterLinear(coefficient: 0.0283495)), "oz")
        add(["lb", "lbs", "pound"], "mass", UnitMass(symbol: "lb", converter: UnitConverterLinear(coefficient: 0.453592)), "lb")
        add(["st", "stone"], "mass", UnitMass(symbol: "st", converter: UnitConverterLinear(coefficient: 6.35029)), "st")

        // Duration
        add(["ns", "nanosecond"], "duration", UnitDuration(symbol: "ns", converter: UnitConverterLinear(coefficient: 1e-9)), "ns")
        add(["us", "µs", "microsecond"], "duration", UnitDuration(symbol: "µs", converter: UnitConverterLinear(coefficient: 1e-6)), "µs")
        add(["ms", "millisecond"], "duration", UnitDuration(symbol: "ms", converter: UnitConverterLinear(coefficient: 0.001)), "ms")
        add(["s", "sec", "second"], "duration", UnitDuration(symbol: "s", converter: UnitConverterLinear(coefficient: 1)), "seconds")
        add(["min", "minute"], "duration", UnitDuration(symbol: "min", converter: UnitConverterLinear(coefficient: 60)), "minutes")
        add(["h", "hr", "hour"], "duration", UnitDuration(symbol: "hr", converter: UnitConverterLinear(coefficient: 3600)), "hours")
        // Durations beyond Foundation's built-ins (day/week/month/year).
        add(["day", "d"], "duration", customDuration(86_400), "days")
        add(["week", "wk"], "duration", customDuration(604_800), "weeks")
        add(["month", "mo"], "duration", customDuration(2_629_800), "months") // avg Gregorian month
        add(["year", "yr", "y"], "duration", customDuration(31_557_600), "years") // Julian year

        // Data
        add(["bit"], "data", UnitInformationStorage(symbol: "bit", converter: UnitConverterLinear(coefficient: 0.125)), "bit")
        add(["byte", "b"], "data", UnitInformationStorage(symbol: "B", converter: UnitConverterLinear(coefficient: 1)), "B")
        add(["kb", "kilobyte"], "data", UnitInformationStorage(symbol: "KB", converter: UnitConverterLinear(coefficient: 1000)), "KB")
        add(["mb", "megabyte"], "data", UnitInformationStorage(symbol: "MB", converter: UnitConverterLinear(coefficient: 1000000)), "MB")
        add(["gb", "gigabyte"], "data", UnitInformationStorage(symbol: "GB", converter: UnitConverterLinear(coefficient: 1000000000)), "GB")
        add(["tb", "terabyte"], "data", UnitInformationStorage(symbol: "TB", converter: UnitConverterLinear(coefficient: 1000000000000)), "TB")
        add(["kib"], "data", UnitInformationStorage(symbol: "KiB", converter: UnitConverterLinear(coefficient: 1024)), "KiB")
        add(["mib"], "data", UnitInformationStorage(symbol: "MiB", converter: UnitConverterLinear(coefficient: 1048576)), "MiB")
        add(["gib"], "data", UnitInformationStorage(symbol: "GiB", converter: UnitConverterLinear(coefficient: 1073741824)), "GiB")

        // Temperature
        add(["c", "celsius", "°c"], "temp", UnitTemperature(symbol: "°C", converter: UnitConverterLinear(coefficient: 1, constant: 273.15)), "°C")
        add(["f", "fahrenheit", "°f"], "temp", UnitTemperature(symbol: "°F", converter: UnitConverterLinear(coefficient: 0.55555555555556, constant: 255.37222222222428)), "°F")
        add(["k", "kelvin"], "temp", UnitTemperature(symbol: "K", converter: UnitConverterLinear(coefficient: 1)), "K")

        // Speed
        add(["mps", "m/s"], "speed", UnitSpeed(symbol: "m/s", converter: UnitConverterLinear(coefficient: 1)), "m/s")
        add(["kph", "kmh", "km/h"], "speed", UnitSpeed(symbol: "km/h", converter: UnitConverterLinear(coefficient: 0.277778)), "km/h")
        add(["mph"], "speed", UnitSpeed(symbol: "mph", converter: UnitConverterLinear(coefficient: 0.44704)), "mph")
        add(["knot", "kn"], "speed", UnitSpeed(symbol: "kn", converter: UnitConverterLinear(coefficient: 0.514444)), "kn")

        // Area
        add(["sqm", "m2", "squaremeter"], "area", UnitArea(symbol: "m²", converter: UnitConverterLinear(coefficient: 1)), "m²")
        add(["sqkm", "km2"], "area", UnitArea(symbol: "km²", converter: UnitConverterLinear(coefficient: 1000000)), "km²")
        add(["sqft", "ft2"], "area", UnitArea(symbol: "ft²", converter: UnitConverterLinear(coefficient: 0.09290304)), "ft²")
        add(["acre"], "area", UnitArea(symbol: "ac", converter: UnitConverterLinear(coefficient: 4046.8564224)), "acres")
        add(["hectare", "ha"], "area", UnitArea(symbol: "ha", converter: UnitConverterLinear(coefficient: 10000)), "ha")

        // Volume
        add(["ml", "milliliter", "millilitre"], "volume", UnitVolume(symbol: "mL", converter: UnitConverterLinear(coefficient: 0.001)), "mL")
        add(["l", "liter", "litre"], "volume", UnitVolume(symbol: "L", converter: UnitConverterLinear(coefficient: 1)), "L")
        add(["gal", "gallon"], "volume", UnitVolume(symbol: "gal", converter: UnitConverterLinear(coefficient: 3.78541)), "gal")
        add(["pt", "pint"], "volume", UnitVolume(symbol: "pt", converter: UnitConverterLinear(coefficient: 0.473176)), "pt")
        add(["cup"], "volume", UnitVolume(symbol: "cup", converter: UnitConverterLinear(coefficient: 0.24)), "cups")

        return r
    }()

    /// Builds a `UnitDuration` with a custom seconds-per-unit coefficient, for
    /// day/week/month/year which Foundation doesn't ship.
    private static func customDuration(_ secondsPerUnit: Double) -> UnitDuration {
        UnitDuration(symbol: "s", converter: UnitConverterLinear(coefficient: secondsPerUnit))
    }
}
