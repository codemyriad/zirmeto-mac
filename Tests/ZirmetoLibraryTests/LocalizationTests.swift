// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import ZirmetoKit
import Testing
@testable import ZirmetoLibrary

@Suite struct LocalizationTests {
    private func placeholders(_ text:String)->Set<String> {
        let regex=try! NSRegularExpression(pattern:#"\{([A-Za-z0-9_]+)\}"#)
        let value=text as NSString
        return Set(regex.matches(in:text,range:NSRange(location:0,length:value.length)).map {value.substring(with:$0.range(at:1))})
    }
    @Test func offlineHelpUsesMacSystemTrashCopyAndSubstitutesCurrentShortcut() {
        let strings = LibraryLocalization.shared
        let trash = strings.text("help.trash.systemBody", language: .en)
        #expect(trash == "Deleted meetings go to the Trash. Choose Edit › Undo right away, or later open the Trash in Finder and choose Put Back.")
        #expect(!trash.contains("30"))
        #expect(!trash.contains("Recently Deleted"))
        for language in ZirmetoLanguage.allCases {
            let body = strings.text("help.trash.systemBody", language: language)
            #expect(body.contains("Finder"))
            #expect(!body.contains("30"))
            for shortcut in ["⌘R", "⌥⌘R"] {
                let record = strings.text("help.record.body", ["shortcut": shortcut], language: language)
                #expect(record.contains(shortcut))
                #expect(!record.contains("{shortcut}"))
            }
        }
    }
    @Test func osLanguageAndPortugueseRegions() {
        let expected:[String:ZirmetoLanguage]=["en-GB":.en,"it-CH":.it,"fr-CA":.fr,"es-MX":.es,
            "pt":.ptBR,"pt-BR":.ptBR,"pt_br":.ptBR,"pt-PT":.ptPT,"pt-AO":.ptPT,"pt-MZ":.ptPT,
            "pt_BR@rg=dezzzz":.ptBR,"pt_PT@rg=uszzzz":.ptPT,"pt-CV":.ptPT,"pt-TL":.ptPT,"de-DE":.en,"zh-Hans-CN":.en,"":.en]
        for (tag,language) in expected {#expect(ZirmetoLanguage(languageTag:tag) == language,"Language \(tag)")}
    }
    @Test func cardinalCategoriesFollowCLDRIncludingVisibleFractionDigits() {
        let vectors:[(ZirmetoLanguage,String,String)]=[
            (.en,"0","other"),(.en,"1","one"),(.en,"1.0","other"),(.en,"2","other"),
            (.it,"0","other"),(.it,"1","one"),(.it,"1.0","other"),(.it,"1000000","many"),
            (.fr,"0","one"),(.fr,"0.5","one"),(.fr,"1.0","one"),(.fr,"1.9","one"),(.fr,"2","other"),(.fr,"1000000","many"),
            (.es,"1.0","one"),(.es,"1.1","other"),(.es,"1000000","many"),
            (.ptBR,"0","one"),(.ptBR,"1.5","one"),(.ptBR,"2","other"),(.ptBR,"1000000","many"),
            (.ptPT,"0","other"),(.ptPT,"1","one"),(.ptPT,"1.0","other"),(.ptPT,"1.5","other"),(.ptPT,"1000000","many"),
            (.fr,"1000000.0","other"),(.ptPT,"-1","one"),(.fr,"-0.5","one"),(.it,"1000001","other")]
        for (language,value,expected) in vectors {#expect(language.pluralCategory(value) == expected,"\(language.rawValue) \(value)")}
    }
    @Test func everyCatalogIDResolvesInAllSixLanguagesWithMatchingPlaceholders() throws {
        let catalog=LibraryLocalization.shared
        #expect(Set(catalog.entries.map(\.id)).count == catalog.entries.count)
        for entry in catalog.entries {
            let source=placeholders(entry.en),macSource=placeholders(entry.mac ?? entry.en)
            for language in ZirmetoLanguage.allCases {
                if language != .en {
                    let translated=try #require(entry.l10n?[language.rawValue],"\(entry.id) \(language.rawValue)")
                    #expect(placeholders(translated.text) == source,"\(entry.id) \(language.rawValue) text")
                    if let mac=translated.mac {#expect(placeholders(mac) == macSource,"\(entry.id) \(language.rawValue) mac")}
                    if let plural=entry.plural {
                        let forms=try #require(translated.plural)
                        // Upstream cassini-ux 160fb92 (D106) omits `many` on `savedVoices.stale.title` for `it`,
                        // and 60ac93d (D112) uses `one`/`other` with literal "1" (counts are always >= 1) on
                        // the three background-voice plural entries; lines 74-79 still verify `n = "1000000"` resolves cleanly.
                        let d112BackgroundPlurals: Set<String> = [
                            "speakers.backgroundVoice.hidden",
                            "speakers.backgroundVoice.toast.namedAndBackground",
                            "speakers.backgroundVoice.toast.count",
                        ]
                        let expectedCategories: Set<String> = ((entry.id == "savedVoices.stale.title" && language == .it) || d112BackgroundPlurals.contains(entry.id))
                            ? ["one","other"] : language.pluralCategories
                        #expect(Set(forms.keys) == expectedCategories,"\(entry.id) \(language.rawValue)")
                        for (category,text) in forms {
                            let tokens=placeholders(text)
                            #expect(tokens.isSubset(of:source),"Unexpected placeholder: \(entry.id) \(language) \(category)")
                            #expect(source.subtracting(["n","m"]).isSubset(of:tokens),"Lost non-count placeholder: \(entry.id)")
                            if category != "one" {#expect(tokens == placeholders(plural["other"]!),"\(entry.id) \(language) \(category)")}
                            if category == "one" && (language == .fr || language == .ptBR) && !d112BackgroundPlurals.contains(entry.id) {
                                #expect(tokens.contains(source.contains("count") ? "count" : "n"),"Zero/one must preserve the actual count")
                            }
                        }
                    }
                }
                for n in ["0","1","2","1000000"] {
                    let substitutions=Dictionary(uniqueKeysWithValues:source.union(macSource).map {($0,$0 == "n" || $0 == "count" ? n : ($0 == "m" ? "2" : "value-"+$0))})
                    let rendered=catalog.text(entry.id,substitutions,language:language,locale:Locale(identifier:language.rawValue))
                    #expect(!rendered.isEmpty,"\(entry.id) \(language)")
                    #expect(placeholders(rendered).isEmpty,"Unresolved placeholder: \(entry.id) \(language) \(rendered)")
                }
            }
        }
    }
    @Test func translatedPluralZeroAndPlatformCopyAreUsed() {
        let strings=LibraryLocalization.shared
        #expect(strings.text("settings.title",language:.fr) == "Réglages")
        #expect(strings.text("format.today",language:.it) == "Oggi")
        #expect(strings.text("savedVoices.row.meetingCount",["n":"0"],language:.fr) == "0 réunion")
        #expect(strings.text("savedVoices.row.meetingCount",["n":"0"],language:.ptBR) == "0 reunião")
        #expect(strings.text("savedVoices.row.meetingCount",["n":"0"],language:.ptPT) == "0 reuniões")
        // D70: a plural whose count is named {count} picks its form from it too.
        #expect(strings.text("speakers.when.times",["count":"1","position":"00:25:18"],language:.fr) == "1 fois, à 00:25:18")
        #expect(strings.text("speakers.when.times",["count":"4","position":"00:01:02"],language:.en) == "4 times, first at 00:01:02")
    }
    @Test func downloadedModelRemovalConfirmationCopyResolvesInAllLanguages() {
        let strings = LibraryLocalization.shared
        #expect(strings.text("models.remove",language:.en) == "Remove…")
        #expect(strings.text("confirm.removeModel.title",["model":"Parakeet Ultra"],language:.en) == "Remove Parakeet Ultra?")
        #expect(strings.text("confirm.removeModel.body",["size":"640 MB"],language:.en) == "Its files (640 MB) are deleted. You can download it again later.")
        #expect(strings.text("confirm.removeModel.primary",language:.en) == "Remove")
        for language in ZirmetoLanguage.allCases {
            let trigger = strings.text("models.remove",language:language)
            let title = strings.text("confirm.removeModel.title",["model":"Parakeet Ultra"],language:language)
            let body = strings.text("confirm.removeModel.body",["size":"640 MB"],language:language)
            let primary = strings.text("confirm.removeModel.primary",language:language)
            #expect(trigger.hasSuffix("…"),"\(language)")
            #expect(title.contains("Parakeet Ultra") && !title.contains("{model}"),"\(language)")
            #expect(body.contains("640 MB") && !body.contains("{size}"),"\(language)")
            #expect(!primary.isEmpty && !primary.hasSuffix("…"),"\(language)")
        }
    }
    @Test func searchPluralizesPlacesAndMeetingsIndependentlyInEveryLanguage() {
        let examples:[(String,Int64,Int64,String)]=[
            ("en_GB",1,2,"1 place in 2 meetings"),("en_GB",2,1,"2 places in 1 meeting"),
            ("it_IT",1,2,"1 risultato in 2 riunioni"),("it_IT",2,1,"2 risultati in 1 riunione"),
            ("fr_FR",1,2,"1 occurrence dans 2 réunions"),("fr_FR",2,1,"2 occurrences dans 1 réunion"),
            ("es_ES",1,2,"1 coincidencia en 2 reuniones"),("es_ES",2,1,"2 coincidencias en 1 reunión"),
            ("pt_BR",1,2,"1 trecho em 2 reuniões"),("pt_BR",2,1,"2 trechos em 1 reunião"),
            ("pt_PT",1,2,"1 ocorrência em 2 reuniões"),("pt_PT",2,1,"2 ocorrências em 1 reunião"),
            ("fr_FR",0,2,"0 occurrence dans 2 réunions"),("pt_BR",0,2,"0 trecho em 2 reuniões"),
            ("pt_PT",0,2,"0 ocorrências em 2 reuniões")]
        for (locale,places,meetings,expected) in examples {
            #expect(LibraryFormat.searchCount(places:places,meetings:meetings,locale:Locale(identifier:locale),language:ZirmetoLanguage(languageTag:locale))==expected)
        }
        #expect(LibraryFormat.searchCount(places:12345,meetings:2,locale:Locale(identifier:"fr_FR"),language:.fr)=="12\u{202f}345 occurrences dans 2 réunions")
    }
    @Test func insertedTextIsNeverReinterpretedAsAnotherPlaceholder() throws {
        let data=Data(#"{"entries":[{"id":"test","en":"{title} in {folder}"}]}"#.utf8)
        let strings=try LibraryLocalization(data:data)
        #expect(strings.text("test",["title":"{folder}","folder":"Library"],language:.en) == "{folder} in Library")
    }
    @Test func localeFormattersPreserveTheRulesAndTranslateLabels() {
        let date=Date(timeIntervalSince1970:0),zone=TimeZone(secondsFromGMT:0)!
        let french=LibraryFormat(timeZone:zone,now:date,locale:Locale(identifier:"fr_FR"),language:.fr)
        #expect(french.dayGroup(date)=="Aujourd’hui")
        #expect(french.searchContext(date,durationMs:nil,positionMs:300000)=="Aujourd’hui, 00:00 · à 00:05:00")
        #expect(LibraryFormat.meetingDuration(59000,locale:Locale(identifier:"it_IT"),language:.it)=="meno di 1 min")
        #expect(LibraryFormat.size(bytes:1_288_490_189,approximate:true,locale:Locale(identifier:"fr_FR"),language:.fr)=="environ 1,2 Go")
        #expect(LibraryFormat.size(bytes:458*1024,locale:Locale(identifier:"fr_FR"),language:.fr)=="458 Ko")
        #expect(LibraryFormat.position(Int64.max,locale:Locale(identifier:"fr_FR"),language:.fr)=="2562047788015:12:55")
    }
    @Test func uiLanguageAndRegionalFormatsAreIndependent() {
        let date=Date(timeIntervalSince1970:0),zone=TimeZone(secondsFromGMT:0)!
        let american=Locale(identifier:"en_US"),french=Locale(identifier:"fr_FR")
        let format=LibraryFormat(timeZone:zone,now:date,locale:american,language:.fr)
        #expect(format.dayGroup(date)=="Aujourd’hui")
        #expect(format.searchDate(date)=="Aujourd’hui")
        let nativeTime=DateFormatter();nativeTime.locale=american;nativeTime.timeZone=zone;nativeTime.timeStyle = .short;nativeTime.dateStyle = .none
        #expect(format.rowTime(date)==nativeTime.string(from:date))
        #expect(format.searchContext(date,durationMs:59000,positionMs:300000)=="Aujourd’hui, "+nativeTime.string(from:date)+" · moins de 1 min · à 00:05:00")
        #expect(LibraryFormat.size(bytes:1_288_490_189,approximate:true,locale:american,language:.fr)=="environ 1.2 Go")
        #expect(LibraryFormat.size(bytes:1_288_490_189,approximate:true,locale:french,language:.en)=="about 1,2 GB")
        #expect(LibraryFormat.eta(2,locale:american,language:.fr)=="Transcription · 2 min")
        #expect(LibraryFormat.searchCount(places:12345,meetings:2,locale:american,language:.fr)=="12,345 occurrences dans 2 réunions")
        #expect(LibraryFormat.searchCount(places:12345,meetings:2,locale:french,language:.en)=="12\u{202f}345 places in 2 meetings")
        // Portuguese zero follows the UI variant even when the regional locale disagrees.
        #expect(LibraryFormat.searchCount(places:0,meetings:2,locale:Locale(identifier:"pt_PT"),language:.ptBR)=="0 trecho em 2 reuniões")
        #expect(LibraryFormat.searchCount(places:0,meetings:2,locale:Locale(identifier:"pt_BR"),language:.ptPT)=="0 ocorrências em 2 reuniões")
    }
    @Test func dateWordsFollowTheUILanguageAndTheClockFollowsTheRegion() {
        // D50.3: Sunday 1 November 2026, 09:00 UTC; "now" is a later year so the year shows.
        let zone=TimeZone(secondsFromGMT:0)!,at=Date(timeIntervalSince1970:1_793_523_600),later=Date(timeIntervalSince1970:1_830_000_000)
        let american=Locale(identifier:"en_US"),french=Locale(identifier:"fr_FR")
        let frenchUI=LibraryFormat(timeZone:zone,now:later,locale:american,language:.fr)
        #expect(frenchUI.dayGroup(at)=="dimanche 1 novembre 2026")
        #expect(frenchUI.searchDate(at)=="1 novembre 2026")
        #expect(frenchUI.rowTime(at)=="9:00\u{202f}AM")
        let englishUI=LibraryFormat(timeZone:zone,now:later,locale:american,language:.en)
        #expect(englishUI.dayGroup(at)=="Sunday 1 November 2026")
        #expect(englishUI.searchDate(at)=="1 November 2026")
        #expect(englishUI.rowTime(at)=="9:00\u{202f}AM")
        let englishFrenchRegion=LibraryFormat(timeZone:zone,now:later,locale:french,language:.en)
        #expect(englishFrenchRegion.dayGroup(at)=="Sunday 1 November 2026")
        #expect(englishFrenchRegion.rowTime(at)=="09:00")
        let sameYear=LibraryFormat(timeZone:zone,now:at.addingTimeInterval(7*86400),locale:american,language:.ptPT)
        #expect(sameYear.dayGroup(at)=="domingo, 1 de novembro")
    }
    @Test func absoluteDateUsesUILanguageWordsWithoutTime() {
        // D50.3, legacy viewer and QuickLook: 1 November 2026 in the UI language, whatever the region.
        let zone=TimeZone(secondsFromGMT:0)!,at=Date(timeIntervalSince1970:1_793_523_600),us=Locale(identifier:"en_US")
        #expect(LibraryFormat(timeZone:zone,locale:us,language:.fr).absoluteDate(at)=="dimanche 1 novembre 2026")
        #expect(LibraryFormat(timeZone:zone,locale:us,language:.en).absoluteDate(at)=="Sunday 1 November 2026")
        #expect(LibraryFormat(timeZone:zone,locale:us,language:.it).absoluteDate(at)=="domenica 1 novembre 2026")
    }
    /// The date line's date wording comes from absoluteDate (one D50.3 source); the clock
    /// follows the locale and the duration the UI language.
    @Test func absoluteDateLineBuildsOnAbsoluteDate() {
        let zone=TimeZone(identifier:"UTC")!, at=Date(timeIntervalSince1970:1793541600), us=Locale(identifier:"en_US")
        for language in [ZirmetoLanguage.en,.fr,.it] {
            let format=LibraryFormat(timeZone:zone,locale:us,language:language)
            #expect(format.absoluteDateLine(at,durationMs:nil)==format.absoluteDate(at)+", "+format.rowTime(at))
            #expect(format.absoluteDateLine(at,durationMs:5*60_000)==format.absoluteDate(at)+", "+format.rowTime(at)+" · "+LibraryFormat.meetingDuration(5*60_000,locale:us,language:language))
        }
        #expect(LibraryFormat(timeZone:zone,locale:us,language:.fr).absoluteDateLine(at,durationMs:nil).hasPrefix("dimanche 1 novembre 2026, "))
    }
    @Test func listConjunctionsFollowTheUILanguageWithAmericanRegions() {
        let french=LibraryFormat(locale:Locale(identifier:"en_US"),language:.fr)
        #expect(french.list(["Chrome","Edge"])=="Chrome et Edge")
        #expect(french.list(["Dario","Ana","Lea"])=="Dario, Ana et Lea")
        // Export substitutes styled names after formatting opaque tokens.
        let tokens=["\u{F0000}0\u{F0001}","\u{F0000}1\u{F0001}","\u{F0000}2\u{F0001}"]
        #expect(french.list(tokens)==tokens[0]+", "+tokens[1]+" et "+tokens[2])
        let english=LibraryFormat(locale:Locale(identifier:"fr_FR"),language:.en)
        #expect(english.list(["Dario","Ana","Lea"])=="Dario, Ana and Lea")
    }
    /// VoiceOver turn announcements join speaker names in the UI language, whatever the region.
    @Test func speakerAnnouncementsJoinNamesInTheUILanguageNotTheRegion() throws {
        #expect(LibraryFormat(locale:Locale(identifier:"en_US"),language:.fr).list(["Marta","Dario"])=="Marta et Dario")
        #expect(LibraryFormat(locale:Locale(identifier:"fr_FR"),language:.en).list(["Marta","Dario"])=="Marta and Dario")
        #expect(LibraryFormat(locale:Locale(identifier:"en_US"),language:.it).list(["Marta","Dario"])=="Marta e Dario")
        // App sources never join names with the region-driven Foundation list style.
        let root=URL(fileURLWithPath:#filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app=root.appendingPathComponent("Zirmeto")
        let files=try #require(FileManager.default.enumerator(at:app,includingPropertiesForKeys:nil)).compactMap {$0 as? URL}.filter {$0.pathExtension=="swift"}
        #expect(!files.isEmpty)
        for file in files {
            let source=try String(contentsOf:file,encoding:.utf8)
            #expect(!source.contains(".list(type:"),"\(file.lastPathComponent) joins a list by region; use LibraryFormat.list")
        }
        let transcript=try String(contentsOf:app.appendingPathComponent("Transcript/TranscriptView.swift"),encoding:.utf8)
        #expect(transcript.contains("LibraryFormat(locale: UXText.locale, language: UXText.language).list(names)"))
    }
    @Test func storedSpeakerLabelsSurviveAnEditAndAreDisplayedVerbatim() throws {
        let fixture=try Fixture()
        let words:[String:Any]=["language":"fr","items":[["speaker":"remote","startMs":0,"endMs":100,"text":"Original words"]]]
        try JSONSerialization.data(withJSONObject:words).write(to:fixture.folder.appendingPathComponent("transcript.json"))
        try fixture.metadata { value in
            value["speakers"]=[["id":"remote","name":NSNull(),"provenance":"unnamed","colourIndex":0,"label":"Intervenant 1"]]
            value["transcript"]=["status":"done","reference":["kind":"sidecar","file":"transcript.json","format":"cassini.words.v1"]]
        }
        let writer=try MeetingMetadataWriter(directory:fixture.folder,id:fixture.id)
        try writer.transaction {$0["title"]="Edited title"}
        let result=try #require(LibraryScanner(root:fixture.root).scan().meetings.first)
        #expect(result.speakers.first?.displayName=="Intervenant 1")
        #expect(result.speakers.first?.name==nil)
        #expect(result.transcriptItems.first?.text=="Original words")
    }
    @Test(arguments:["Speaker 7","Intervenant 4","  Ana  "]) func receivedLabelsAreDisplayedExactlyAsWritten(label:String) throws {
        let fixture=try Fixture()
        let base=try Data(contentsOf:fixture.repository.appendingPathComponent("Tests/ZirmetoKitTests/Conformance/opus/001-minimal-v1.opus"))
        let parsed=try ZirmetoReader.read(base)
        var manifest=try #require(parsed.manifest?.raw)
        let original=try #require(manifest["speakers"]?.array?.first)
        let speaker=try #require(original["id"]?.string)
        manifest=try manifest.setting("speakers",to:.array([try original.setting("label",to:.string(label))]))
        let body=try JSONSerialization.data(withJSONObject:["language":"en","items":[["speaker":speaker,"startMs":0,"endMs":100,"text":"Stored words"]]])
        let source=fixture.root.appendingPathComponent("Received.opus")
        _=try OpusStreamFile.rewrite(base,tags:PortableMeetingTags.make(manifest:manifest,transcript:body,wordCount:1),to:source)
        let imported=try LibraryImport.copy(source,into:fixture.root.appendingPathComponent("Library"))
        #expect(imported.speakerNames==[label])
        #expect(imported.transcriptItems.map(\.text)==["Stored words"])
        let writer=try MeetingMetadataWriter(directory:imported.folder,id:imported.id)
        try writer.transaction {$0["title"]="Edited title"}
        #expect(try LibraryScanner(root:fixture.root.appendingPathComponent("Library")).scan().meetings.first?.speakerNames==[label])
        // An existing metadata entry without an original-label replacement is
        // not a Clear action. Keep the verified embedded label verbatim.
        try writer.transaction {$0["speakers"]=[["id":speaker,"name":NSNull(),"provenance":"unnamed","colourIndex":0]]}
        let scanned=try #require(LibraryScanner(root:fixture.root.appendingPathComponent("Library")).scan().meetings.first)
        #expect(scanned.speakerNames==[label])
        #expect(scanned.speakers.first?.label==label)
        // An explicit Clear is distinguishable from absent optional metadata.
        try writer.transaction {$0["speakers"]=[["id":speaker,"name":NSNull(),"provenance":"unnamed","colourIndex":0,"nameCleared":true]]}
        #expect(try LibraryScanner(root:fixture.root.appendingPathComponent("Library")).scan().meetings.first?.speakers.first?.label==nil)
        try writer.transaction {$0["speakers"]=[["id":speaker,"name":NSNull(),"provenance":"unnamed","colourIndex":0,"nameCleared":true,"label":"Intervenant 1"]]}
        #expect(try LibraryScanner(root:fixture.root.appendingPathComponent("Library")).scan().meetings.first?.speakerNames==["Intervenant 1"])
    }
    @Test func everyLanguageHasNativePermissionCopyAndDeclaredBundleSupport() throws {
        let root=URL(fileURLWithPath:#filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plist=try #require(PropertyListSerialization.propertyList(from:Data(contentsOf:root.appendingPathComponent("Zirmeto/Info.plist")),format:nil) as? [String:Any])
        #expect(Set(try #require(plist["CFBundleLocalizations"] as? [String])) == Set(ZirmetoLanguage.allCases.map(\.rawValue)))
        #expect(plist["NSMicrophoneUsageDescription"] as? String == LibraryLocalization.shared.text("permissionPrompt.microphone.mac",language:.en))
        #expect(plist["NSAudioCaptureUsageDescription"] as? String == LibraryLocalization.shared.text("permissionPrompt.systemAudio.mac",language:.en))
        for language in ZirmetoLanguage.allCases {
            let url=root.appendingPathComponent("Zirmeto/Resources/Localization/\(language.rawValue).lproj/InfoPlist.strings")
            let strings=try #require(PropertyListSerialization.propertyList(from:Data(contentsOf:url),format:nil) as? [String:String])
            #expect(strings["NSMicrophoneUsageDescription"] == LibraryLocalization.shared.text("permissionPrompt.microphone.mac",language:language))
            #expect(strings["NSAudioCaptureUsageDescription"] == LibraryLocalization.shared.text("permissionPrompt.systemAudio.mac",language:language))
        }
    }
    @Test func bundledAndApplicationCatalogsHaveTheExactCoordinatorDigest() throws {
        let root=URL(fileURLWithPath:#filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app=root.appendingPathComponent("Zirmeto/Resources/UX")
        let pin=try #require(JSONSerialization.jsonObject(with:Data(contentsOf:app.appendingPathComponent("UPSTREAM.json"))) as? [String:String])
        let bytes=try Data(contentsOf:app.appendingPathComponent("strings.json"))
        let expected=try Data(contentsOf:root.appendingPathComponent("Sources/ZirmetoLibrary/Localization/strings.json"))
        #expect(bytes == expected)
        #expect(SHA256.hash(data:bytes).map {String(format:"%02x",$0)}.joined() == pin["sha256"])
    }
}
