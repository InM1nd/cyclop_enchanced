import Foundation

public enum CodexCreditBalance {
    public static func formatted(_ balance: String, locale: Locale) -> String {
        let value = balance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.wholeMatch(of: #/[+-]?[0-9]+(?:\.[0-9]+)?/#) != nil,
              let amount = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
        else { return balance }
        return amount.formatted(.number.precision(.fractionLength(2)).locale(locale))
    }
}
