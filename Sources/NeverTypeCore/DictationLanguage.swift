/// The two languages a dictation can be decoded in, by whisper's code.
///
/// There is no menu for this, on purpose. Portuguese decoded with the English
/// token lost 53 of 56 words, measured 2026-12-22, so a setting the person
/// forgets to switch back ruins every dictation after it. The audio decides
/// instead: `Transcriber` asks the model which of these two it heard.
///
/// Only two, because the question compares two logits. Speech in a third
/// language comes out as one of these two.
enum DictationLanguage: String, Sendable, CaseIterable {
    case portuguese = "pt"
    case english = "en"

    /// How far the English logit has to be ahead of the Portuguese one.
    static let englishMargin: Float = 2
    /// How much speech, in seconds, an English answer needs behind it.
    static let englishMinimumSpeechSeconds: Double = 1.5

    /// The language the model heard, from its logits for the two language
    /// tokens after the start-of-transcript token and the seconds of speech
    /// the encoder had.
    ///
    /// The advantage is the English logit minus the Portuguese one. Below 2
    /// the answer is Portuguese, at any length. At 2 or more it is English
    /// with 1.5 s of speech or more; under 1.5 s nobody can tell, and
    /// `current` stays. The rule is lopsided on purpose: Portuguese decoded
    /// in English lost 53 of 56 words, while English decoded in Portuguese
    /// keeps most of them, so in doubt Portuguese is the safe side. One word
    /// is not enough to tell: 72 of 118 short Portuguese words in five macOS
    /// voices leaned English by up to 5.49, never with more than 1.12 s of
    /// speech, while human English never fell below 3.21 (measured
    /// 2026-12-22). Over 329 utterances this kept 189 of 189 Portuguese ones
    /// in Portuguese and switched right in 42 of 42 and 48 of 48 with 1.5 s
    /// or more.
    ///
    /// `nil` stands for a decoder step that failed and produced no logits.
    /// That, or an advantage that is not a number, keeps `current`:
    /// redecoding a whole dictation costs about as much as the dictation
    /// itself, and a guess is not a reason to pay it, or to switch the
    /// language the next dictation starts in.
    static func heard(portugueseLogit: Float?,
                      englishLogit: Float?,
                      speechSeconds: Double,
                      current: DictationLanguage) -> DictationLanguage {
        guard let portugueseLogit, let englishLogit else { return current }
        let advantage = englishLogit - portugueseLogit
        guard !advantage.isNaN else { return current }
        if advantage < englishMargin { return .portuguese }
        return speechSeconds >= englishMinimumSpeechSeconds ? .english : current
    }
}
