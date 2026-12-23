// ABOUTME: Unit tests for the HTTP transport's conversion of JSON tool arguments to MCP Values (#58).
// ABOUTME: Parses real JSON text, because the bug came from how JSONSerialization represents booleans.

import Foundation
import MCP
import Testing

@Suite struct ArgumentConversionTests {
    private func convert(_ json: String) throws -> [String: Value] {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return convertToValueDict(try #require(object as? [String: Any]))
    }

    @Test func testBooleansStayBooleans() throws {
        let values = try convert(#"{"on": true, "off": false}"#)
        #expect(values == ["on": .bool(true), "off": .bool(false)])
    }

    @Test func testZeroAndOneStayIntegers() throws {
        let values = try convert(#"{"one": 1, "zero": 0, "many": 15}"#)
        #expect(values == ["one": .int(1), "zero": .int(0), "many": .int(15)])
    }

    @Test func testNestedBooleansStayBooleans() throws {
        let values = try convert(#"{"list": [true, 1], "object": {"off": false}}"#)
        #expect(values == ["list": .array([.bool(true), .int(1)]), "object": .object(["off": .bool(false)])])
    }

    @Test func testOtherTypesConvert() throws {
        let values = try convert(#"{"text": "true", "fraction": 1.5, "nothing": null}"#)
        #expect(values == ["text": .string("true"), "fraction": .double(1.5), "nothing": .null])
    }
}
