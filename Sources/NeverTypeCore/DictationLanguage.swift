/// The two languages a dictation can be decoded in, by whisper's code.
///
/// There is no menu for this, on purpose. Portuguese decoded with the English
/// token lost 53 of 56 words, measured 2026-12-22, so a setting the person
/// forgets to switch back ruins every dictation after it. The audio decides
/// instead: `Transcriber` asks the model which of these two it heard.
///
/// Only two, because the question compares two logits. Speech in a third
/// language comes out as whichever of these two the model finds closer.
enum DictationLanguage: String, Sendable, CaseIterable {
    case portuguese = "pt"
    case english = "en"

    /// The language the model heard, from its logits for the two language
    /// tokens after the start-of-transcript token.
    ///
    /// `nil` stands for a decoder step that failed and produced no logits.
    /// A tie, a NaN or a failed step keeps `current`: redecoding a whole
    /// dictation costs about as much as the dictation itself, and a guess is
    /// not a reason to pay it, or to switch the language the next dictation
    /// starts in.
    static func heard(portugueseLogit: Float?,
                      englishLogit: Float?,
                      current: DictationLanguage) -> DictationLanguage {
        guard let portugueseLogit, let englishLogit,
              !portugueseLogit.isNaN, !englishLogit.isNaN else { return current }
        if englishLogit > portugueseLogit { return .english }
        if portugueseLogit > englishLogit { return .portuguese }
        return current
    }
}
