import XCTest

@testable import DotCore

/// The rewrite prompts ask for nothing the speaker did not say.
///
/// The phrases checked here are the ones the retired Agent prompt used to ask
/// for: a line per detail the task was missing, a section of open questions and
/// a list of working rules the model assembled for itself. None of them may
/// reach a model through a shipped template, through the sentences Dot wraps
/// around every template, or through the sentence a custom style carries.
final class RewriteNoAdditionsTests: XCTestCase {
    /// Every phrase that asked the model to name, or to supply, what was not said.
    private static let retiredPhrases = [
        "[missing",
        "Include the relevant",
        "drawing from",
        "If none were said",
        "Open questions",
        "Working rules",
    ]

    func testNoTemplateAsksForWhatTheSpeakerDidNotSay() {
        for id in RewriteStyleID.allCases {
            let template = id.template
            for phrase in Self.retiredPhrases {
                XCTAssertFalse(
                    template.contains(phrase),
                    "\(id.rawValue) still asks for: \(phrase)"
                )
            }
        }
    }

    func testTheSharedSentencesAskForNothing() {
        let shared = [
            RewritePrompt.cleanupInstruction,
            RewritePrompt.dataBoundary,
            CustomRewriteStyle.suffix,
        ]
        for sentence in shared {
            for phrase in Self.retiredPhrases {
                XCTAssertFalse(
                    sentence.contains(phrase),
                    "a shared sentence still asks for: \(phrase)"
                )
            }
        }
    }

    /// Every shipped template forbids adding to what the speaker said.
    ///
    /// `shippedCases` rather than `allCases`: Plain English is retired and
    /// reaches a model only through a file written before the consolidation,
    /// and its own sentence forbids examples rather than content in the two
    /// words this checks. Its wording is left as it shipped.
    func testEveryShippedTemplateForbidsAdditions() {
        for id in RewriteStyleID.shippedCases {
            let template = id.template
            XCTAssertTrue(
                template.contains("Do not add") || template.contains("Add nothing"),
                "\(id.rawValue) does not forbid adding content"
            )
        }
    }

    /// The Agent prompt is the one template that builds sections, and it says
    /// which of them may be drawn and what may fill them.
    func testTheAgentPromptDrawsOnlySectionsTheSpeakerFilled() {
        let template = RewriteStyleID.prompt.template
        for phrase in [
            "Add nothing the speaker did not say",
            "Goal is always present",
            "Every other section appears only when the speaker said something for it",
            "never write a section to say it is empty",
            "only as stated",
            "The checks the speaker named for knowing the task is complete",
        ] {
            XCTAssertTrue(template.contains(phrase), "the Agent prompt lost: \(phrase)")
        }
        XCTAssertEqual(
            template.components(separatedBy: "## ").count - 1,
            5,
            "the Agent prompt asks for a number of sections it does not describe"
        )
    }
}
