// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ZirmetoLibrary

enum UXText {
    static var language: ZirmetoLanguage { .system }
    static var locale: Locale { .autoupdatingCurrent }
    static func mac(_ id:String,_ values:[String:String]=[:])->String {
        LibraryLocalization.shared.text("mac."+id,values,language:language,locale:locale)
    }
    static func text(_ id: String, _ values: [String: String] = [:]) -> String {
        LibraryLocalization.shared.text(id, values, language: language, locale: locale)
    }
}
