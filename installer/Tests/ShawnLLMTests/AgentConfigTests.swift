import XCTest
@testable import ShawnLLM

final class JSONCTextTests: XCTestCase {
    func testSettingAnExistingValueReplacesOnlyItsText() throws {
        let file = try JSONCText("""
        {
          // keep me
          "theme": "dark",   // and me
          "model": "anthropic/claude", /* and me */
        }

        """)
        let result = try file.setting(["model"], to: "local/qwen")
        XCTAssertEqual(result.text, """
        {
          // keep me
          "theme": "dark",   // and me
          "model": "local/qwen", /* and me */
        }

        """)
    }

    func testSettingTheSameValueChangesNothing() throws {
        let text = "{\n    \"a\" : 1.0 ,\n    \"b\": {\"c\": [1, 2]}\n}\n"
        let file = try JSONCText(text)
        XCTAssertEqual(try file.setting(["a"], to: 1).text, text)
        XCTAssertEqual(try file.setting(["b"], to: ["c": [1, 2]]).text, text)
    }

    func testANewKeyFollowsTheFilesIndentAndCommaStyle() throws {
        let plain = try JSONCText("{\n    \"a\": 1\n}\n")
        XCTAssertEqual(try plain.setting(["b", "c"], to: true).text, "{\n    \"a\": 1,\n    \"b\": {\n        \"c\": true\n    }\n}\n")

        let trailing = try JSONCText("{\n\t\"a\": 1, // note\n}\n")
        XCTAssertEqual(try trailing.setting(["b"], to: "x").text, "{\n\t\"a\": 1, // note\n\t\"b\": \"x\",\n}\n")

        let commented = try JSONCText("{\n  \"a\": 1 // note\n}\n")
        XCTAssertEqual(try commented.setting(["b"], to: 2).text, "{\n  \"a\": 1, // note\n  \"b\": 2\n}\n")
    }

    func testANewKeyGoesIntoANestedObject() throws {
        let file = try JSONCText("{\n  \"providers\": {\n    \"anthropic\": {}\n  }\n}\n")
        let result = try file.setting(["providers", "local", "name"], to: "Local")
        XCTAssertEqual(result.text, """
        {
          "providers": {
            "anthropic": {},
            "local": {
              "name": "Local"
            }
          }
        }

        """)
    }

    func testEmptyAndInlineObjects() throws {
        XCTAssertEqual(try JSONCText("{}").setting(["a"], to: 1).text, "{\n  \"a\": 1\n}")
        XCTAssertEqual(try JSONCText("").setting(["a", "b"], to: 1).text, "{\n  \"a\": {\n    \"b\": 1\n  }\n}\n")
        XCTAssertEqual(try JSONCText("{\"a\": 1}").setting(["b"], to: 2).text, "{\n  \"a\": 1,\n  \"b\": 2\n}")
    }

    func testAValueThatIsNotAnObjectIsReplacedWhenAPathGoesThroughIt() throws {
        let file = try JSONCText("{\n  \"compaction\": true\n}\n")
        XCTAssertEqual(try file.setting(["compaction", "keep"], to: 1).text, "{\n  \"compaction\": {\n    \"keep\": 1\n  }\n}\n")
    }

    func testRemovingKeepsCommentsThatBelongToOtherKeys() throws {
        let file = try JSONCText("""
        {
          "a": 1, // about a
          // about b
          "b": 2,
          "c": 3
        }
        """)
        XCTAssertEqual(try file.removing(["a"]).text, "{\n  // about b\n  \"b\": 2,\n  \"c\": 3\n}")
        XCTAssertEqual(try file.removing(["c"]).text, "{\n  \"a\": 1, // about a\n  // about b\n  \"b\": 2\n}")
        XCTAssertEqual(try JSONCText("{\n  \"a\": 1,\n  \"b\": 2,\n}").removing(["b"]).text, "{\n  \"a\": 1,\n}")
        XCTAssertEqual(try JSONCText("{\"a\": {\"b\": 1}}").removing(["a", "b"]).text, "{\"a\": {}}")
        XCTAssertEqual(try JSONCText("{\"a\": 1}").removing(["x", "y"]).text, "{\"a\": 1}")
    }

    func testErrorsNameTheLine() {
        XCTAssertThrowsError(try JSONCText("{\n  \"a\": 1\n  \"b\": 2\n}")) { error in
            XCTAssertEqual((error as? JSONCError)?.description, "line 3: expected a comma or a closing brace")
        }
        XCTAssertThrowsError(try JSONCText("[1]").setting(["a"], to: 1)) { error in
            XCTAssertEqual((error as? JSONCError)?.description, "line 1: the file holds a list, not an object of settings")
        }
    }

    func testStringsAndNumbersRoundTrip() throws {
        let file = try JSONCText(#"{"s": "a\"b\\c\u00e9\ud83d\ude00", "n": -1.5e3}"#)
        XCTAssertEqual(file.value(at: ["s"]), .string("a\"b\\cé😀"))
        XCTAssertEqual(file.value(at: ["n"]), .number(-1500))
        XCTAssertEqual(JSONCText.quoted("a\"b\n"), #""a\"b\n""#)
    }
}

final class AgentConfigTests: XCTestCase {
    private let studio = AgentModel(alias: "qwen-27b", baseURL: "http://127.0.0.1:8080/v1", apiModel: "default_model", context: 131_072, maxOutput: 16_384)
    private let small = AgentModel(alias: "tiny", baseURL: "http://127.0.0.1:1234/v1", apiModel: "tiny", context: 32_768, maxOutput: 16_384)

    func testCompactionStaysAtTheDefaultsForTheRegistrysContext() {
        XCTAssertEqual(studio.output, 16_384)
        XCTAssertEqual(OpenCodeConfig.compactionStart(studio), 97_485)
        XCTAssertNil(OpenCodeConfig.keepTokens(studio))
        XCTAssertNil(PiConfig.compaction(studio))
    }

    func testASmallWindowLowersWhatCompactionKeeps() {
        XCTAssertEqual(small.output, 8_192)
        XCTAssertEqual(OpenCodeConfig.compactionStart(small), 20_890)
        XCTAssertEqual(OpenCodeConfig.keepTokens(small), 5_000)
        XCTAssertEqual(PiConfig.compaction(small), ["reserveTokens": 8_192, "keepRecentTokens": 6_000])
        let medium = AgentModel(alias: "m", baseURL: "", apiModel: "m", context: 65_536, maxOutput: 16_384)
        XCTAssertEqual(OpenCodeConfig.keepTokens(medium), 8_000)
        XCTAssertEqual(PiConfig.compaction(medium), ["keepRecentTokens": 12_000])
    }

    func testOpenCodeGetsTheLocalProviderAndKeepsEverythingElse() throws {
        let file = try JSONCText("""
        {
          "$schema": "https://opencode.ai/config.json",
          // my providers
          "providers": {
            "anthropic": { "settings": { "timeout": 600000 } },
          },
          "model": "anthropic/claude-opus",
          "theme": "tokyonight",
        }

        """)
        let result = try OpenCodeConfig.apply(studio, to: file, record: nil)
        XCTAssertEqual(result.text.text, """
        {
          "$schema": "https://opencode.ai/config.json",
          // my providers
          "providers": {
            "anthropic": { "settings": { "timeout": 600000 } },
            "local": {
              "name": "Local",
              "package": "@opencode/ai/providers/openai-compatible",
              "settings": {
                "baseURL": "http://127.0.0.1:8080/v1"
              },
              "models": {
                "qwen-27b": {
                  "modelID": "default_model",
                  "name": "qwen-27b",
                  "capabilities": {
                    "tools": true,
                    "input": ["text"],
                    "output": ["text"]
                  },
                  "limit": {
                    "context": 131072,
                    "input": 114688,
                    "output": 16384
                  }
                }
              }
            },
          },
          "model": "local/qwen-27b",
          "theme": "tokyonight",
        }

        """)
        XCTAssertEqual(result.previousModel, "anthropic/claude-opus")
        XCTAssertNil(result.record)

        let again = try OpenCodeConfig.apply(studio, to: result.text, record: nil)
        XCTAssertEqual(again.text, result.text, "a second run changes nothing")
        XCTAssertNil(again.previousModel)
    }

    func testANewOpenCodeFileGetsTheSchema() throws {
        let result = try OpenCodeConfig.apply(studio, to: try JSONCText(""), record: nil)
        XCTAssertTrue(result.text.text.hasPrefix("{\n  \"$schema\": \"https://opencode.ai/config.json\",\n  \"providers\": {\n    \"local\": {\n"))
        XCTAssertEqual(result.text.value(at: ["model"]), "local/qwen-27b")
        XCTAssertNil(result.previousModel)
    }

    func testOpenCodesKeepTokensGoesBackWhenALargerWindowNoLongerNeedsIt() throws {
        let start = try JSONCText("{\n  \"model\": \"x/y\"\n}\n")
        let lowered = try OpenCodeConfig.apply(small, to: start, record: nil)
        XCTAssertEqual(lowered.text.value(at: ["compaction", "keep", "tokens"]), 5_000)
        XCTAssertEqual(lowered.record, OpenCodeConfig.KeepRecord(wrote: 5_000, before: nil))

        let restored = try OpenCodeConfig.apply(studio, to: lowered.text, record: lowered.record)
        XCTAssertNil(restored.text.value(at: ["compaction"]))
        XCTAssertNil(restored.record)

        // A value the user set themselves comes back, and a lower one of theirs is left alone.
        let theirs = try JSONCText("{\n  \"compaction\": { \"keep\": { \"tokens\": 12000 } }\n}\n")
        let lowered2 = try OpenCodeConfig.apply(small, to: theirs, record: nil)
        XCTAssertEqual(lowered2.record, OpenCodeConfig.KeepRecord(wrote: 5_000, before: 12_000))
        let back = try OpenCodeConfig.apply(studio, to: lowered2.text, record: lowered2.record)
        XCTAssertEqual(back.text.value(at: ["compaction", "keep", "tokens"]), 12_000)
        let lower = try JSONCText("{\n  \"compaction\": { \"keep\": { \"tokens\": 3000 } }\n}\n")
        let kept = try OpenCodeConfig.apply(small, to: lower, record: nil)
        XCTAssertEqual(kept.text.value(at: ["compaction", "keep", "tokens"]), 3_000)
        XCTAssertNil(kept.record)

        // A value the user changed after `use` wrote it is theirs now.
        let changed = try lowered.text.setting(["compaction", "keep", "tokens"], to: 7_000)
        let after = try OpenCodeConfig.apply(studio, to: changed, record: lowered.record)
        XCTAssertEqual(after.text.value(at: ["compaction", "keep", "tokens"]), 7_000)
        XCTAssertNil(after.record)
    }

    func testPiGetsOneLocalModelAndTheDefault() throws {
        let models = try JSONCText("""
        {
          "providers": {
            "ollama": { "baseUrl": "http://localhost:11434/v1", "api": "openai-completions", "models": [{ "id": "llama" }] },
            "local": { "headers": { "X-Mine": "1" }, "models": [{ "id": "old" }] }
          }
        }

        """)
        let result = try PiConfig.applyModels(studio, to: models)
        XCTAssertEqual(result.text, """
        {
          "providers": {
            "ollama": { "baseUrl": "http://localhost:11434/v1", "api": "openai-completions", "models": [{ "id": "llama" }] },
            "local": {
              "headers": {
                "X-Mine": "1"
              },
              "models": [
                {
                  "id": "default_model",
                  "name": "qwen-27b",
                  "input": ["text"],
                  "contextWindow": 131072,
                  "maxTokens": 16384
                }
              ],
              "name": "Local",
              "baseUrl": "http://127.0.0.1:8080/v1",
              "api": "openai-completions",
              "apiKey": "local",
              "compat": {
                "maxTokensField": "max_tokens"
              }
            }
          }
        }

        """)
        XCTAssertEqual(try PiConfig.applyModels(studio, to: result), result)

        let settings = try JSONCText("{\n  \"defaultProvider\": \"anthropic\",\n  \"defaultModel\": \"claude-opus\",\n  \"theme\": \"dark\"\n}\n")
        let applied = try PiConfig.applySettings(studio, to: settings)
        XCTAssertEqual(applied.text.text, "{\n  \"defaultProvider\": \"local\",\n  \"defaultModel\": \"default_model\",\n  \"theme\": \"dark\"\n}\n")
        XCTAssertEqual(applied.previousModel, "anthropic/claude-opus")
        XCTAssertEqual(try PiConfig.applySettings(studio, to: applied.text).text, applied.text)
    }

    func testPisCompactionOverrideFollowsTheModelInUse() throws {
        let settings = try JSONCText("{\n  \"compaction\": {\n    \"modelOverrides\": {\n      \"anthropic/claude\": { \"keepRecentTokens\": 30000 }\n    }\n  }\n}\n")
        let first = try PiConfig.applySettings(small, to: settings).text
        XCTAssertEqual(first.value(at: ["compaction", "modelOverrides", "local/tiny"]), ["reserveTokens": 8_192, "keepRecentTokens": 6_000])
        let second = try PiConfig.applySettings(studio, to: first).text
        XCTAssertNil(second.value(at: ["compaction", "modelOverrides", "local/tiny"]))
        XCTAssertEqual(second.value(at: ["compaction", "modelOverrides", "anthropic/claude"]), ["keepRecentTokens": 30_000])

        let bare = try PiConfig.applySettings(small, to: try JSONCText("{}")).text
        let cleared = try PiConfig.applySettings(studio, to: bare).text
        XCTAssertNil(cleared.value(at: ["compaction"]), "an object only use filled goes away with its last key")
    }
}

final class LineDiffTests: XCTestCase {
    func testAUnifiedDiffWithContext() {
        let old = (1...10).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let new = old.replacingOccurrences(of: "line 5\n", with: "line five\nline 5.5\n")
        XCTAssertEqual(LineDiff.unified(from: old, to: new, context: 2), [
            .hunk("@@ -3,5 +3,6 @@"), .same("line 3"), .same("line 4"), .removed("line 5"), .added("line five"), .added("line 5.5"),
            .same("line 6"), .same("line 7"),
        ])
        XCTAssertEqual(LineDiff.unified(from: old, to: old), [])
        XCTAssertEqual(LineDiff.unified(from: "", to: "a\nb\n"), [.hunk("@@ -0,0 +1,2 @@"), .added("a"), .added("b")])
    }
}
