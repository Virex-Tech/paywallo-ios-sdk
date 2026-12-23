import XCTest
@testable import PaywalloSDK

/// Same cases the TypeScript engine runs (server docs/paywalls-v2/vectors).
final class PlacementVectorsTests: XCTestCase {
    private func load(_ name: String) throws -> JSONValue {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Vectors"))
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    }

    private func variants(_ value: JSONValue?) throws -> [ConfigVariant] {
        let data = try JSONEncoder().encode(XCTUnwrap(value))
        return try JSONDecoder().decode([ConfigVariant].self, from: data)
    }

    func testBucketVectors() throws {
        let vectors = try load("bucket")
        let cases = try XCTUnwrap(vectors["cases"]?.arrayValue)
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let distinctId = try XCTUnwrap(item["distinctId"]?.stringValue)
            let key = try XCTUnwrap(item["key"]?.stringValue)
            XCTAssertEqual(Double(Murmur3.hash("\(distinctId):\(key)")), item["hash"]?.numberValue, distinctId)
            XCTAssertEqual(Double(Murmur3.bucket(distinctId: distinctId, key: key)), item["bucket"]?.numberValue)
        }

        for item in try XCTUnwrap(vectors["pick"]?.arrayValue) {
            let bucket = try XCTUnwrap(item["bucket"]?.numberValue)
            let picked = Murmur3.pickVariant(try variants(item["variants"]), bucket: Int(bucket))
            XCTAssertEqual(picked?.id, item["expected"]?.stringValue, "bucket \(bucket)")
        }

        for item in try XCTUnwrap(vectors["assignment"]?.arrayValue) {
            let stored: (epoch: Int, variantId: String)? = item["stored"]?.objectValue.flatMap { object in
                guard let epoch = object["epoch"]?.numberValue, let id = object["variantId"]?.stringValue
                else { return nil }
                return (Int(epoch), id)
            }
            let assigned = Murmur3.assignVariant(
                try variants(item["variants"]),
                epoch: Int(try XCTUnwrap(item["epoch"]?.numberValue)),
                stored: stored,
                bucket: Int(try XCTUnwrap(item["bucket"]?.numberValue))
            )
            XCTAssertEqual(assigned?.id, item["expected"]?.stringValue, item["name"]?.stringValue ?? "")
        }
    }

    func testConditionVectors() throws {
        let vectors = try load("conditions")
        let now = try XCTUnwrap(Comparison.isoTime(XCTUnwrap(vectors["now"])))
        let cases = try XCTUnwrap(vectors["cases"]?.arrayValue)
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let name = item["name"]?.stringValue ?? "?"
            let scopes = item["context"]?.objectValue ?? [:]
            var context = EvaluationContext(
                user: scopes["user"]?.objectValue ?? [:],
                device: scopes["device"]?.objectValue ?? [:],
                params: scopes["params"]?.objectValue ?? [:],
                event: scopes["event"]?.objectValue ?? [:],
                now: now
            )
            for (event, dates) in item["occurrences"]?.objectValue ?? [:] {
                for date in dates.arrayValue ?? [] {
                    let at = try XCTUnwrap(Comparison.isoTime(date), name)
                    context.occurrences[event] = Occurrences.add(context.occurrences[event], at: at)
                }
            }
            XCTAssertEqual(
                ConditionEvaluator.evaluate(item["condition"], context),
                try XCTUnwrap(item["expected"]?.boolValue, name),
                name
            )
        }
    }
}
