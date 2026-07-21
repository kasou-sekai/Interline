import Foundation
import FoundationModels

nonisolated struct TranslationContextItem: Sendable {
    let source: String
    let translation: String
    let intervalSincePrevious: TimeInterval?
    let recognitionConfidence: Double?

    init(
        source: String,
        translation: String,
        intervalSincePrevious: TimeInterval? = nil,
        recognitionConfidence: Double? = nil
    ) {
        self.source = source
        self.translation = translation
        self.intervalSincePrevious = intervalSincePrevious
        self.recognitionConfidence = recognitionConfidence
    }
}

nonisolated struct TranslationBatchItem: Sendable {
    let position: Int
    let source: String
    let fallbackDraft: String
    let alternatives: [String]
    let recognitionConfidence: Double?
    let intervalSincePrevious: TimeInterval?
}

@Generable
nonisolated struct ContextualTranslationOutput {
    @Guide(description: "The final translation of the current source, written only in the required target language. Preserve its meaning, intent, and register, using established context only to resolve genuinely unambiguous references.")
    let currentTranslation: String

    @Guide(description: "The corrected current source in its original language when context, a candidate recognition, or a confirmed glossary term makes an ASR word, homophone, omission, or punctuation error clear. Use it when the recognized word is contextually implausible and a clear plausible correction exists. Otherwise nil. Never paraphrase.")
    let correctedCurrentSource: String?

    @Guide(description: "True only when correcting the immediately preceding source or translation materially improves accuracy or the passage's coherence.")
    let shouldRevisePrevious: Bool

    @Guide(description: "When shouldRevisePrevious is true, the corrected PREVIOUS_SOURCE in its original language only if its ASR text has a clear error. Otherwise nil. Never copy or include CURRENT_SOURCE.")
    let revisedPreviousSource: String?

    @Guide(description: "When shouldRevisePrevious is true, translate only PREVIOUS_SOURCE again. Never copy or include CURRENT_SOURCE. Otherwise nil.")
    let revisedPreviousTranslation: String?
}

@Generable
nonisolated struct ContextualTranslationBatchItemOutput {
    @Guide(description: "The one-based position of this caption in PENDING_CAPTIONS.")
    let position: Int

    @Guide(description: "The final translation of this caption only, written only in the required target language. Preserve its meaning, intent, and register, using supplied context only to resolve genuinely unambiguous references.")
    let translation: String

    @Guide(description: "The corrected source of this caption in its original language only when a clear ASR repair is supported by context, candidate recognition, or glossary. Otherwise nil. Never paraphrase.")
    let correctedSource: String?
}

@Generable
nonisolated struct ContextualTranslationBatchOutput {
    @Guide(description: "One output item for every PENDING_CAPTIONS item, in the same order and with the same one-based positions. Never omit, merge, split, reorder, or add captions.")
    let captions: [ContextualTranslationBatchItemOutput]
}

nonisolated enum TranslationRefinementResult: Sendable {
    case success(
        current: String,
        correctedCurrentSource: String?,
        revisedPrevious: String?,
        correctedPreviousSource: String?
    )
    case unavailable(String)
    case failed(String)
}

nonisolated enum TranslationBatchRefinementResult: Sendable {
    case success([TranslationBatchRefinedItem])
    case unavailable(String)
    case failed(String)
}

nonisolated struct TranslationBatchRefinedItem: Sendable {
    let position: Int
    let translation: String
    let correctedSource: String?
}

actor ContextualTranslationRefiner {
    /// Must stay aligned with the highest setting exposed by
    /// `AIRefinementPolicy`. Keeping this cap here protects live prompts while
    /// allowing the high-context slider range to do what it says.
    nonisolated static let maximumContextItems = 8

    func refine(
        source: String,
        fallbackDraft: String,
        recentContext: [TranslationContextItem],
        sourceLanguage: LanguageOption,
        targetLanguage: LanguageOption,
        glossary: String,
        alternatives: [String],
        recognitionConfidence: Double? = nil,
        intervalSincePrevious: TimeInterval? = nil
    ) async -> TranslationRefinementResult {
        guard case .available = SystemLanguageModel.default.availability else {
            return .unavailable(String(localized: "The system language model is currently unavailable"))
        }

        let instructions = """
        You are a context-aware translator and transcript repairer for live captions.
        The TARGET_LANGUAGE_BCP47 value is an immutable output constraint. Always write the final answer in that language, regardless of the language used by the source, context, glossary, user interface, or these instructions.
        First understand CURRENT_SOURCE, surrounding source context, and the glossary independently. FAST_DRAFT is deliberately supplied last and is unreliable: it may be literal, omit context, contain wrong names, or be entirely wrong. Do not use it to infer facts, names, or intent, and do not retain wording merely because it appears there.
        Speech recognition may contain wording, omission, segmentation, or punctuation errors. Repair the source only when the surrounding context, an alternative recognition, or a confirmed glossary entry provides clear independent support; otherwise translate CURRENT_SOURCE as written. Record any supported repair in correctedCurrentSource.
        Alternative recognitions are uncertain hypotheses, not facts. Never select one solely because it produces a smoother translation.
        Caption timing can indicate whether an utterance is a short continuation, but it never changes the facts being translated. Recognition confidence is only a reliability signal, never evidence by itself. Do not translate, repeat, or mention any metadata.
        Express implicit information only when it is recoverable from the supplied context and required for a grammatical, coherent translation in the target language. Do not invent new facts, quantities, identities, commitments, or conclusions.
        Preserve proper names, terminology, quantities, dates, times, identifiers, and stated relationships accurately. Apply relevant glossary entries consistently without importing unrelated glossary text.
        Follow the supplied target-language style rules while preserving the speaker's formality, tone, emphasis, and degree of certainty.
        The previous and current sentences are distinct. currentTranslation must translate only CURRENT_SOURCE. revisedPreviousTranslation must translate only PREVIOUS_SOURCE and must never copy, include, summarize, or paraphrase CURRENT_SOURCE.
        You may revise PREVIOUS_SOURCE and its translation when this caption supplies clear evidence of an ASR error, missing referent, broken segmentation, or a materially incoherent connection. Never rewrite either source sentence for style alone or invent facts. In every other case set shouldRevisePrevious to false and both revised previous fields to nil.
        Return only the requested structured translations, without explanations, labels, notes, or quotation marks.
        """
        let limitedContext = Array(recentContext.suffix(Self.maximumContextItems))
        let previousContext = limitedContext.last
        let earlierContext = limitedContext.dropLast().enumerated().map { index, item in
            let translation = item.translation.isEmpty ? "(none)" : item.translation
            let interval = Self.displayInterval(item.intervalSincePrevious)
            let confidence = Self.displayConfidence(item.recognitionConfidence)
            return """
            \(index + 1). Source: \(item.source)
               Target-language translation: \(translation)
               Time since previous caption: \(interval); ASR confidence: \(confidence)
            """
        }.joined(separator: "\n")
        let glossaryBlock = glossary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "(none)"
            : glossary
        let alternativesBlock = alternatives.isEmpty
            ? "(none)"
            : alternatives.prefix(3).enumerated().map { index, alternative in
                "\(index + 1). \(alternative)"
            }.joined(separator: "\n")
        let targetStyleInstructions = Self.targetStyleInstructions(for: targetLanguage)
        let prompt = """
        SOURCE_LANGUAGE_BCP47: \(sourceLanguage.rawValue)
        TARGET_LANGUAGE_BCP47: \(targetLanguage.rawValue)
        REQUIRED_OUTPUT_LANGUAGE: \(targetLanguage.modelLanguageName)

        \(targetStyleInstructions)

        EARLIER_CONTEXT:
        \(earlierContext.isEmpty ? "(none)" : earlierContext)

        PREVIOUS_SOURCE: \(previousContext?.source ?? "(none)")
        PREVIOUS_TRANSLATION: \(previousContext?.translation ?? "(none)")

        GLOSSARY:
        \(glossaryBlock)

        ALTERNATIVE_RECOGNITIONS:
        \(alternativesBlock)

        CURRENT_CAPTION_METADATA:
        Time since previous caption: \(Self.displayInterval(intervalSincePrevious))
        ASR confidence: \(Self.displayConfidence(recognitionConfidence))

        CURRENT_SOURCE: \(source)

        FAST_DRAFT (UNTRUSTED; consult only after independently interpreting the source):
        \(fallbackDraft)

        Translate CURRENT_SOURCE into \(targetLanguage.modelLanguageName). Re-translate PREVIOUS_SOURCE only if the strict revision condition is met.
        """

        do {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(
                to: prompt,
                generating: ContextualTranslationOutput.self
            )
            let current = Self.clean(response.content.currentTranslation)
            guard !current.isEmpty else {
                return .failed(String(localized: "The model did not return a translation"))
            }
            guard Self.isLanguageConsistent(
                current,
                draft: fallbackDraft,
                targetLanguage: targetLanguage
            ) else {
                return .failed(String(localized: "The refined text was not in the target language"))
            }
            let correctedCurrentSource = Self.safeSourceCorrection(
                response.content.correctedCurrentSource,
                original: source
            )
            let previousDraft = recentContext.last?.translation ?? ""
            let previousSource = recentContext.last?.source ?? ""
            let revisedPrevious: String?
            let correctedPreviousSource: String?
            if response.content.shouldRevisePrevious {
                if let rawRevision = response.content.revisedPreviousTranslation {
                    let revision = Self.clean(rawRevision)
                    revisedPrevious = Self.isSafePreviousRevision(
                        revision,
                        currentTranslation: current,
                        previousTranslation: previousDraft,
                        otherTranslations: recentContext.dropLast().map(\.translation),
                        targetLanguage: targetLanguage
                    )
                        ? revision
                        : nil
                } else {
                    revisedPrevious = nil
                }
                correctedPreviousSource = Self.safeSourceCorrection(
                    response.content.revisedPreviousSource,
                    original: previousSource
                )
            } else {
                revisedPrevious = nil
                correctedPreviousSource = nil
            }
            return .success(
                current: current,
                correctedCurrentSource: correctedCurrentSource,
                revisedPrevious: revisedPrevious,
                correctedPreviousSource: correctedPreviousSource
            )
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Periodic refinement sends a complete completed-caption batch in one
    /// request. This keeps its compute cadence low while giving the model the
    /// whole passage that accumulated between periodic checkpoints.
    func refineBatch(
        items: [TranslationBatchItem],
        precedingContext: [TranslationContextItem],
        sourceLanguage: LanguageOption,
        targetLanguage: LanguageOption,
        glossary: String
    ) async -> TranslationBatchRefinementResult {
        guard !items.isEmpty else { return .success([]) }
        guard case .available = SystemLanguageModel.default.availability else {
            return .unavailable(String(localized: "The system language model is currently unavailable"))
        }

        let contextBlock = Array(precedingContext.suffix(Self.maximumContextItems))
            .enumerated()
            .map { index, item in
                """
                \(index + 1). Source: \(item.source)
                   Target-language translation: \(item.translation.isEmpty ? "(none)" : item.translation)
                """
            }
            .joined(separator: "\n")
        let pendingBlock = items.map { item in
            let alternatives = item.alternatives.isEmpty
                ? "(none)"
                : item.alternatives.prefix(3).enumerated().map { index, value in
                    "\(index + 1). \(value)"
                }.joined(separator: " | ")
            return """
            \(item.position). SOURCE: \(item.source)
               FAST_DRAFT (UNTRUSTED): \(item.fallbackDraft)
               ALTERNATIVES: \(alternatives)
               Time since previous caption: \(Self.displayInterval(item.intervalSincePrevious)); ASR confidence: \(Self.displayConfidence(item.recognitionConfidence))
            """
        }.joined(separator: "\n")
        let glossaryBlock = glossary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "(none)"
            : glossary
        let instructions = """
        You are a context-aware translator and transcript repairer for a completed sequence of live captions.
        The required output language is immutable. Independently understand every source caption, the preceding context, and glossary before consulting any fast draft. Fast drafts are unreliable and must not supply facts, names, or intended meaning.
        Sources may contain wording, omission, punctuation, or segmentation errors. Repair a source only when preceding context, an alternative recognition, or a confirmed glossary entry provides clear independent support; otherwise translate it as written.
        Resolve only unambiguous cross-caption references, and apply the supplied target-language style rules consistently. Preserve each speaker's formality, tone, emphasis, and degree of certainty without inventing information.
        Preserve proper names, terminology, quantities, dates, times, identifiers, and stated relationships accurately. Apply relevant glossary entries consistently without importing unrelated glossary text.
        Translate every pending caption separately, in input order. Never merge, omit, split, or reorder captions. Return only the requested structured output.
        """
        let prompt = """
        SOURCE_LANGUAGE_BCP47: \(sourceLanguage.rawValue)
        TARGET_LANGUAGE_BCP47: \(targetLanguage.rawValue)
        REQUIRED_OUTPUT_LANGUAGE: \(targetLanguage.modelLanguageName)

        \(Self.targetStyleInstructions(for: targetLanguage))

        PRECEDING_CONTEXT:
        \(contextBlock.isEmpty ? "(none)" : contextBlock)

        GLOSSARY:
        \(glossaryBlock)

        PENDING_CAPTIONS:
        \(pendingBlock)

        Translate every PENDING_CAPTIONS item into \(targetLanguage.modelLanguageName).
        """

        do {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(
                to: prompt,
                generating: ContextualTranslationBatchOutput.self
            )
            let expectedPositions = Set(items.map(\.position))
            let returnedPositions = response.content.captions.map(\.position)
            guard response.content.captions.count == items.count,
                  Set(returnedPositions) == expectedPositions else {
                return .failed(String(localized: "The model did not return every caption in the batch"))
            }
            let itemByPosition = Dictionary(uniqueKeysWithValues: items.map { ($0.position, $0) })
            var refined: [TranslationBatchRefinedItem] = []
            for output in response.content.captions.sorted(by: { $0.position < $1.position }) {
                guard let item = itemByPosition[output.position] else {
                    return .failed(String(localized: "The model returned an invalid batch caption"))
                }
                let translation = Self.clean(output.translation)
                guard !translation.isEmpty,
                      Self.isLanguageConsistent(
                          translation,
                          draft: item.fallbackDraft,
                          targetLanguage: targetLanguage
                      ) else {
                    return .failed(String(localized: "The model returned an invalid batch translation"))
                }
                refined.append(
                    TranslationBatchRefinedItem(
                        position: output.position,
                        translation: translation,
                        correctedSource: Self.safeSourceCorrection(
                            output.correctedSource,
                            original: item.source
                        )
                    )
                )
            }
            return .success(refined)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    nonisolated private static func clean(_ text: String) -> String {
        var result = text
        let prefixes = ["译文：", "翻译：", "Translation:", "Translated text:"]
        for prefix in prefixes where result.hasPrefix(prefix) {
            result.removeFirst(prefix.count)
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if result.count >= 2,
           let first = result.first,
           let last = result.last,
           (first == "\"" && last == "\"") || (first == "“" && last == "”") {
            result.removeFirst()
            result.removeLast()
        }
        return result
    }

    nonisolated private static func displayInterval(_ interval: TimeInterval?) -> String {
        guard let interval else { return "(unknown)" }
        return String(format: "%.1f seconds", interval)
    }

    nonisolated private static func displayConfidence(_ confidence: Double?) -> String {
        guard let confidence else { return "(unknown)" }
        return String(format: "%.0f%%", min(max(confidence, 0), 1) * 100)
    }

    nonisolated static func targetStyleInstructions(
        for targetLanguage: LanguageOption
    ) -> String {
        switch targetLanguage {
        case .arabic:
            return """
            TARGET_LANGUAGE_STYLE_RULES — ARABIC (SAUDI ARABIA):
            - Use clear, contemporary Modern Standard Arabic that reads naturally as live spoken captions; retain a more colloquial tone only when the source clearly calls for it.
            - Maintain natural Arabic agreement, reference, connective flow, and word order instead of reproducing the source language's syntax.
            - Preserve the speaker's level of respect and certainty, and avoid adding gender, number, or identity information that context does not establish.
            """
        case .brazilianPortuguese:
            return """
            TARGET_LANGUAGE_STYLE_RULES — BRAZILIAN PORTUGUESE:
            - Use contemporary Brazilian vocabulary, grammar, and rhythm suitable for natural spoken captions, avoiding constructions associated mainly with other Portuguese varieties.
            - Use idiomatic contractions and omit repeated subjects when Brazilian Portuguese naturally allows it.
            - Keep forms of address, politeness, and informality consistent with the relationship and register established by the source.
            """
        case .dutch:
            return """
            TARGET_LANGUAGE_STYLE_RULES — DUTCH (NETHERLANDS):
            - Use contemporary Netherlands Dutch with direct, idiomatic phrasing and natural spoken rhythm.
            - Apply native clause order, verb placement, particles, prepositions, and compound formation rather than copying source-language structure.
            - Preserve the established level of formality and forms of address consistently without making the wording stiffer than the source.
            """
        case .english:
            return """
            TARGET_LANGUAGE_STYLE_RULES — ENGLISH (UNITED STATES):
            - Use clear, contemporary US English that sounds natural when spoken and avoids translation-shaped syntax.
            - Supply grammatical subjects and connectors only when English requires them and their meaning is supported by the source or context.
            - Match the speaker's register; use conversational phrasing where appropriate without making formal speech casual or adding emphasis.
            """
        case .french:
            return """
            TARGET_LANGUAGE_STYLE_RULES — FRENCH (FRANCE):
            - Use contemporary France French with idiomatic phrasing, natural information order, and fluent spoken rhythm.
            - Apply French agreement, articles, pronoun placement, elision, and connective phrasing without imitating source-language syntax.
            - Preserve the established level of formality and forms of address consistently; do not switch register unless the source does.
            """
        case .german:
            return """
            TARGET_LANGUAGE_STYLE_RULES — GERMAN (GERMANY):
            - Use contemporary Germany German with idiomatic vocabulary and sentence structure suitable for readable live captions.
            - Apply natural clause order, verb placement, case, agreement, capitalization, and compound formation rather than mirroring the source.
            - Preserve directness, modal force, formality, and forms of address without making the translation more categorical than the speaker.
            """
        case .italian:
            return """
            TARGET_LANGUAGE_STYLE_RULES — ITALIAN (ITALY):
            - Use contemporary Italian as spoken in Italy, with idiomatic phrasing and a fluid conversational rhythm.
            - Omit subjects when they are naturally recoverable, and use native pronoun placement, agreement, articles, and connective phrasing.
            - Keep forms of address, courtesy, emotional tone, and formality consistent with the source and established context.
            """
        case .japanese:
            return """
            TARGET_LANGUAGE_STYLE_RULES — JAPANESE:
            - Use natural contemporary Japanese for spoken captions, choosing phrasing and information order that a native speaker would use.
            - Keep the established speech level and honorific stance consistent; do not alternate between polite and plain styles without source support.
            - Omit recoverable subjects and objects when natural, use appropriate particles and counters, and avoid unnecessary explicit references.
            """
        case .korean:
            return """
            TARGET_LANGUAGE_STYLE_RULES — KOREAN:
            - Use natural contemporary Korean with standard spacing, idiomatic endings, and phrasing suited to spoken captions.
            - Maintain a consistent speech level and honorific relationship based on the source; do not raise or lower politeness without evidence.
            - Omit recoverable subjects and objects when natural, and apply native particles, agreement, and connective endings instead of source-language order.
            """
        case .simplifiedChinese:
            return """
            TARGET_LANGUAGE_STYLE_RULES — SIMPLIFIED CHINESE:
            - Use concise, idiomatic Simplified Chinese with natural spoken rhythm and information order; prefer broadly understood wording unless context establishes a regional register.
            - Omit recoverable references when that is natural; make a reference explicit only when context establishes it and clarity requires it.
            - Use natural Chinese aspect, measure-word, connective, and punctuation patterns while preserving the speaker's register and degree of certainty.
            """
        case .traditionalChinese:
            return """
            TARGET_LANGUAGE_STYLE_RULES — TRADITIONAL CHINESE:
            - Use idiomatic Traditional Chinese characters with concise, natural spoken rhythm; avoid mixing in Simplified Chinese forms.
            - Prefer broadly understood Traditional Chinese wording unless the source clearly establishes a regional register, and preserve that register consistently when it does.
            - Omit recoverable references when natural, and use native aspect, measure-word, connective, and punctuation patterns without adding unsupported detail.
            """
        case .spanish:
            return """
            TARGET_LANGUAGE_STYLE_RULES — SPANISH (SPAIN):
            - Use contemporary Spain Spanish with idiomatic vocabulary, syntax, and a natural spoken cadence.
            - Apply native subject omission, clitic placement, agreement, tense, and connective phrasing rather than following source-language order.
            - Preserve the established distinction between familiar and formal address, including singular and plural forms, without changing register.
            """
        }
    }

    nonisolated private static func safeSourceCorrection(
        _ proposed: String?,
        original: String
    ) -> String? {
        guard let proposed else { return nil }
        let cleaned = clean(proposed)
        guard !cleaned.isEmpty,
              cleaned != original,
              !cleaned.contains(where: { $0.isNewline }),
              cleaned.count >= max(1, original.count / 2),
              cleaned.count <= max(12, original.count * 2) else {
            return nil
        }
        return cleaned
    }

    /// Foundation Models can occasionally follow the language of its surrounding
    /// prompt instead of the requested output language. Reject that result before
    /// it overwrites the Translation framework's already-correct draft.
    nonisolated static func isLanguageConsistent(
        _ result: String,
        draft: String,
        targetLanguage: LanguageOption
    ) -> Bool {
        let resultHanCount = hanCharacterCount(in: result)
        let draftHanCount = hanCharacterCount(in: draft)
        switch targetLanguage {
        case .english:
            // Permit a Chinese proper name only when the system draft already
            // contained it; newly introduced Han text indicates wrong-language output.
            return resultHanCount <= max(draftHanCount, 1)
        case .simplifiedChinese, .traditionalChinese:
            // A Chinese draft becoming entirely non-Chinese is the inverse failure.
            return draftHanCount < 2 || resultHanCount > 0
        case .arabic, .brazilianPortuguese, .dutch, .french, .german,
             .italian, .japanese, .korean, .spanish:
            return true
        }
    }

    nonisolated static func isSafePreviousRevision(
        _ revision: String,
        currentTranslation: String,
        previousTranslation: String,
        otherTranslations: [String],
        targetLanguage: LanguageOption
    ) -> Bool {
        let normalizedRevision = normalizedForComparison(revision)
        let normalizedCurrent = normalizedForComparison(currentTranslation)
        let normalizedPrevious = normalizedForComparison(previousTranslation)
        guard !normalizedRevision.isEmpty,
              !normalizedPrevious.isEmpty,
              normalizedRevision != normalizedPrevious,
              normalizedRevision != normalizedCurrent,
              isLanguageConsistent(
                  revision,
                  draft: previousTranslation,
                  targetLanguage: targetLanguage
              ) else {
            return false
        }

        // Reject the common failure where the model copies or appends the current
        // sentence into the field intended exclusively for the previous sentence.
        if normalizedCurrent.count >= 4,
           normalizedRevision.count >= 4,
           (normalizedRevision.contains(normalizedCurrent)
               || normalizedCurrent.contains(normalizedRevision)) {
            return false
        }
        let otherNormalized = Set(otherTranslations.map(normalizedForComparison))
        guard !otherNormalized.contains(normalizedRevision) else { return false }

        // Allow a substantial rephrasing when it makes the preceding caption
        // coherent with new evidence. The duplicate and language checks above
        // still reject the common model-drift failures.
        if normalizedPrevious.count >= 5 {
            guard similarity(normalizedPrevious, normalizedRevision) >= 0.50 else {
                return false
            }
        }
        let maximumLength = max(normalizedPrevious.count * 2, normalizedPrevious.count + 40)
        return normalizedRevision.count <= maximumLength
    }

    nonisolated private static func normalizedForComparison(_ text: String) -> String {
        String(
            text.lowercased().unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0)
            }
        )
    }

    nonisolated private static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let left = Array(lhs)
        let right = Array(rhs)
        guard !left.isEmpty || !right.isEmpty else { return 1 }
        var previous = Array(0...right.count)
        for (leftIndex, leftCharacter) in left.enumerated() {
            var current = [leftIndex + 1]
            current.reserveCapacity(right.count + 1)
            for (rightIndex, rightCharacter) in right.enumerated() {
                current.append(
                    min(
                        current[rightIndex] + 1,
                        previous[rightIndex + 1] + 1,
                        previous[rightIndex] + (leftCharacter == rightCharacter ? 0 : 1)
                    )
                )
            }
            previous = current
        }
        let distance = previous[right.count]
        return 1 - Double(distance) / Double(max(left.count, right.count))
    }

    nonisolated private static func hanCharacterCount(in text: String) -> Int {
        text.unicodeScalars.reduce(into: 0) { count, scalar in
            switch scalar.value {
            case 0x3400...0x4DBF,
                 0x4E00...0x9FFF,
                 0xF900...0xFAFF,
                 0x20000...0x2FA1F,
                 0x30000...0x323AF:
                count += 1
            default:
                break
            }
        }
    }
}

private extension LanguageOption {
    nonisolated var modelLanguageName: String {
        switch self {
        case .arabic: "Arabic"
        case .brazilianPortuguese: "Brazilian Portuguese"
        case .dutch: "Dutch"
        case .english: "English"
        case .french: "French"
        case .german: "German"
        case .italian: "Italian"
        case .japanese: "Japanese"
        case .korean: "Korean"
        case .simplifiedChinese: "Simplified Chinese"
        case .traditionalChinese: "Traditional Chinese"
        case .spanish: "Spanish"
        }
    }
}
