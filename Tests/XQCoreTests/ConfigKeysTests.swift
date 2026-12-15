import Foundation
import Testing
@testable import XQCore

/// The keys the Settings window shows
@Suite struct ConfigKeysTests {
    /// The same keys as the tables of docs/configuration.md, and every key Config writes
    @Test func keysMatchTheDocsAndTheConfig() throws {
        let docs = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/configuration.md")
        let text = try String(contentsOf: docs, encoding: .utf8)
        let keys = text.components(separatedBy: "\n## Keys")[1].components(separatedBy: "\n## ")[0]
            .split(separator: "\n").filter { $0.hasPrefix("| `") }
            .map { String($0.dropFirst(3).prefix { $0 != "`" }) }
        #expect(ConfigKeys.all.map(\.name) == keys)
        #expect(Set(ConfigKeys.json(Config()).keys).isSubset(of: Set(keys)))
        #expect(Set(ConfigKeys.all.map(\.group)) == Set(ConfigKeys.groups))
    }

    @Test func rowsShowTheValueInUseAndWhatChanged() throws {
        let c = try JSONDecoder().decode(Config.self, from: Data(#"{"slots": 2, "watch": ["xcodebuild", "uitest.sh"], "maxSlots": 3}"#.utf8))
        let rows = Dictionary(uniqueKeysWithValues: ConfigKeys.rows(c).map { ($0.key.name, $0) })
        #expect(rows["slots"]?.value == "2" && rows["slots"]?.changed == true)
        #expect(rows["watch"]?.value == #"["xcodebuild", "uitest.sh"]"# && rows["watch"]?.changed == true)
        #expect(rows["maxSlots"]?.value == "3" && rows["maxSlots"]?.changed == true)
        #expect(rows["coreLimit"]?.value == "core count" && rows["coreLimit"]?.changed == false && rows["coreLimit"]?.automatic == true)
        #expect(rows["maxSlots"]?.automatic == false && rows["nice"]?.automatic == false)
        #expect(rows["policy"]?.value == #""cores""# && rows["policy"]?.changed == false)
        #expect(rows["squeeze"]?.value == "false" && rows["rampSeconds"]?.value == "90")
        #expect(ConfigKeys.rows(Config()).allSatisfy { !$0.changed })
        #expect(rows["policyOptions"]?.value == "none" && rows["policyOptions"]?.changed == false)
        // policyOptions (and the autoAdmit rules in it) is shown as written
        let raw: [String: Any] = ["policyOptions": ["autoAdmit": [["label": "MyApp", "maxRunning": 3]]]]
        let options = ConfigKeys.rows(c, raw: raw).first { $0.key.name == "policyOptions" }
        #expect(options?.value == #"{"autoAdmit": [{"label": "MyApp", "maxRunning": 3}]}"# && options?.changed == true)
    }

    @Test func unknownKeysAreListed() {
        let unknown = ConfigKeys.unknown(["slots": 1, "slot": 2, "colour": "red"])
        #expect(unknown.map(\.name) == ["colour", "slot"])
        #expect(unknown.map(\.value) == [#""red""#, "2"])
        #expect(ConfigKeys.text(["b": [1, true], "a": "x,y"]) == #"{"a": "x,y", "b": [1, true]}"#)
    }
}
