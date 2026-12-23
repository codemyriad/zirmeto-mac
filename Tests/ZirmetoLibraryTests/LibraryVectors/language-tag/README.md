# Transcript language tag vectors — D53 item 3 / D53.2 Q2

`cases.json` is plain JSON with no generator. It needs no network, desktop, audio
device, app module or clock. Every expected value was written from the decision
text (DECISIONS-UX.md, D53.2 Q2), using literal values. No app output has been
used to generate or bless them. Each app reads the file in its own tests and
checks its own rules against every case; an app vendors a byte-identical copy
and pins its SHA-256.

The rule. A transcript variant's language is the language of the recognizer run
that made its words. It is written identically in three places: the word body's
`language`, the transcript descriptor's `language` and the processing step's
`language` (`provenance.speechToText.<variant>`). It never comes from the
speech-language picker in Settings (`picker` in a case is there to prove that).

- A run whose recognizer reports no language (Parakeet; Whistle when it detects
  none) writes `und`, explicitly, in all three places.
- Apple SpeechAnalyzer writes the BCP-47 tag of the locale that actually ran:
  the result of `supportedLocale(equivalentTo:)` (`ranLocale`), region kept,
  never the requested tag.
- Whistle writes the language it detected (`ranLocale`), as reported.
- A variant keeps its own run's language after later runs over the same
  recording have made other variants.
- A version made from other words keeps the language of the words it came
  from: a passage edited by hand, two speakers merged, or speakers told apart
  again over the same words.
- An imported variant keeps its stored value verbatim. No `Locale` rewriting:
  `""`, `und`, `auto` and `en_US` stay as stored.
- A processing step names a language only for a recognizer run the app made.
  A hand edit is no run, and imported words were made by a run the app did not
  make, so the step written for either has no `language` member.

Writer cases. `origin` is either a recognizer run or an imported variant.

- `run`: `engine` is `parakeet`, `appleSpeech` or `whistle`; `ranLocale` is
  absent when the engine reports no language. An optional `laterRun` (same
  members) is a second run over the same recording after it, whose words differ;
  the app then shows the first run's variant again (or derives from it), so
  the variant it writes is the first run's.
- `imported`: a verified Zirmeto document with one variant, whose body holds
  `language` as `stored` (null: the member is absent; `""`: present and
  empty, in the body and the descriptor) and whose processing step has no
  `language` member.

`derivation` is what made the variant the app writes: `fresh` (the words as the
run made them, or as imported, written as a variant), `passageEdit`, `merge` or
`reassign`. An app skips the derivations it does not offer: `passageEdit` is
iOS-only (D53.1), so Android and other apps skip those rows.

`expect` gives the value each place must hold in the variant the app writes:

- a non-empty string: the member is present with exactly that value;
- `""`: the member is absent or an empty string (the spec reads both as
  "nobody said"; Go and iOS leave it out; Android leaves it out of the body
  and writes `""` in the descriptor);
- `null` (provenance only): the processing step is present and has no
  `language` member: a hand edit, or imported words. An app that writes a step
  of its own for imported words gives it no `language`; one that copies the
  source's step unchanged has none either, since the source step has none.

An app runs the cases its recognizers can produce through its real pipeline and
checks the rest (`whistle` on mobile, say) against its pure rule.

Reader cases. `stored` is the value in any of the three places (null: absent).
`known` is false for absent, `""`, `und` and `auto` (an earlier Mac build's "not
detected"). `und` and `auto` match in any case (`UND`, `Auto`), as BCP-47 tags
are case-insensitive. A reader shows a language only when it is known; `display`
is the tag it shows, as stored, which a reader may render as the language's
localized name.

All files are CC0-1.0.
