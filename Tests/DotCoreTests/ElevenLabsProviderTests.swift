import XCTest
@testable import DotCore

final class ElevenLabsProviderTests: XCTestCase {
    func testElevenLabsProviderPropertiesAndDefaults() {
        let provider = ElevenLabsProvider()
        XCTAssertEqual(provider.id, "elevenlabs")
        XCTAssertEqual(provider.displayName, "ElevenLabs")
        XCTAssertTrue(ProviderPreset.requiresKey(for: provider.id))
        XCTAssertEqual(provider.maxSegmentSeconds, 30)
        XCTAssertEqual(ElevenLabsProvider.defaultModel, "scribe_v2")
        XCTAssertEqual(ElevenLabsProvider.defaultBaseURL, URL(string: "https://api.elevenlabs.io/v1")!)
        XCTAssertFalse(provider.tagAudioEvents)
        XCTAssertFalse(provider.noVerbatim)
        XCTAssertFalse(provider.diarize)
        XCTAssertNil(provider.numSpeakers)
        XCTAssertFalse(provider.detectSpeakerRoles)
        XCTAssertFalse(provider.useSpeakerLibrary)
        XCTAssertEqual(provider.timestampsGranularity, "word")
        XCTAssertNil(provider.entityDetection)
        XCTAssertNil(provider.keyterms)
        XCTAssertNil(provider.transcriptEdit)
        XCTAssertTrue(provider.zeroDataRetention)
    }

    func testSupportedModelsAndGranularities() {
        XCTAssertFalse(ElevenLabsProvider.supportedModels.isEmpty)
        XCTAssertTrue(ElevenLabsProvider.supportedModels.contains { $0.id == "scribe_v2" })
        XCTAssertTrue(ElevenLabsProvider.supportedModels.contains { $0.id == "scribe_v1" })

        XCTAssertFalse(ElevenLabsProvider.granularityOptions.isEmpty)
        XCTAssertTrue(ElevenLabsProvider.granularityOptions.contains { $0.id == "word" })

        XCTAssertFalse(ElevenLabsProvider.entityDetectionOptions.isEmpty)
    }

    func testBuildMultipartBodySetsZDRAndOptions() {
        let provider = ElevenLabsProvider(
            tagAudioEvents: true,
            noVerbatim: true,
            diarize: true,
            numSpeakers: 4,
            detectSpeakerRoles: true,
            useSpeakerLibrary: false,
            timestampsGranularity: "word",
            entityDetection: "pii",
            keyterms: "acme, confidential",
            transcriptEdit: "Capitalize brand names",
            zeroDataRetention: true
        )

        let boundary = "Boundary-123456"
        let dummyWav = Data([0x52, 0x49, 0x46, 0x46])
        let request = provider.buildTranscriptionRequest(
            apiKey: "test-key-123",
            wav: dummyWav,
            model: "scribe_v2",
            language: "en",
            boundary: boundary
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "test-key-123")
        let bodyString = String(decoding: request.httpBody ?? Data(), as: UTF8.self)

        XCTAssertTrue(bodyString.contains("name=\"model_id\"\r\n\r\nscribe_v2"))
        XCTAssertTrue(bodyString.contains("name=\"language_code\"\r\n\r\nen"))
        XCTAssertTrue(bodyString.contains("name=\"tag_audio_events\"\r\n\r\ntrue"))
        XCTAssertTrue(bodyString.contains("name=\"no_verbatim\"\r\n\r\ntrue"))
        XCTAssertTrue(bodyString.contains("name=\"diarize\"\r\n\r\ntrue"))
        XCTAssertTrue(bodyString.contains("name=\"num_speakers\"\r\n\r\n4"))
        XCTAssertTrue(bodyString.contains("name=\"detect_speaker_roles\"\r\n\r\ntrue"))
        XCTAssertFalse(
            bodyString.contains("entity_detection"),
            "the service rejects entity detection together with a transcript edit"
        )
        XCTAssertTrue(bodyString.contains("name=\"keyterms\"\r\n\r\nacme"))
        XCTAssertTrue(bodyString.contains("name=\"keyterms\"\r\n\r\nconfidential"))
        XCTAssertTrue(bodyString.contains("name=\"transcript_edit\"\r\n\r\nCapitalize brand names"))
        XCTAssertTrue(bodyString.contains("name=\"enable_logging\"\r\n\r\nfalse"), "ZDR must pass enable_logging=false")
    }

    func testEntityDetectionIsSentWithoutATranscriptEdit() {
        let request = ElevenLabsProvider(entityDetection: "pii", transcriptEdit: "  ").buildTranscriptionRequest(
            apiKey: "dot-test-key", wav: Data(), model: nil, language: nil
        )
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"entity_detection\"\r\n\r\npii"))
        XCTAssertFalse(body.contains("transcript_edit"))
    }

    func testTheTranscriptIsTheTextOfTheAnswer() throws {
        let answer = Data(#"{"text": " Meet on the third of May. ", "language_code": "eng"}"#.utf8)
        XCTAssertEqual(try ElevenLabsProvider.transcript(in: answer), "Meet on the third of May.")
    }

    func testAnEditedTranscriptReplacesTheRawText() throws {
        let answer = Data(#"""
        {"text": "Meet on the third of May.",
         "edited_transcript": {"kind": "transcript", "text": "Meet on the third of May.", "edited_text": "Meet on 2026-05-03. "}}
        """#.utf8)
        XCTAssertEqual(try ElevenLabsProvider.transcript(in: answer), "Meet on 2026-05-03.")
    }

    func testAnEditOfASilentClipIsNotDelivered() throws {
        let answer = Data(#"{"text": " ", "edited_transcript": {"kind": "transcript", "text": "", "edited_text": "No speech."}}"#.utf8)
        XCTAssertEqual(try ElevenLabsProvider.transcript(in: answer), "")
    }

    func testAFailedOrEmptyEditKeepsTheSpokenWords() throws {
        for edit in [
            #"{"kind": "error", "error_type": "edit_failed", "message": "Edit failed."}"#,
            #"{"kind": "transcript", "text": "Raw words.", "edited_text": "  "}"#,
            "null",
        ] {
            let answer = Data(#"{"text": "Raw words.", "edited_transcript": \#(edit)}"#.utf8)
            XCTAssertEqual(try ElevenLabsProvider.transcript(in: answer), "Raw words.", edit)
        }
    }

    func testMissingApiKeyThrowsAppropriateError() async {
        let provider = ElevenLabsProvider(apiKey: nil)
        let dummyWav = Data([0x52, 0x49, 0x46, 0x46])
        do {
            _ = try await provider.transcribe(wav: dummyWav, model: "scribe_v2", language: "en")
            XCTFail("Expected missing key error")
        } catch let error as ProviderError {
            switch error {
            case .missingCredential(let msg):
                XCTAssertFalse(msg.isEmpty)
            default:
                XCTFail("Unexpected ProviderError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
