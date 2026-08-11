import BrewMDMProtocol
import BrewMDMReportingTransport
import Foundation
import XCTest

final class CustomAttributeDataOnlyValuesTests: XCTestCase {
  func testDefinitionsProduceOnlyInertNullValuesWithoutInterpretingNames() throws {
    let definitions = try CustomAttributesProtocolV1.decodeDefinitions(Data(#"{"hashRevision":"brewmdm.custom-attribute-definitions/v1","revision":1,"issuedAt":"2026-08-11T12:00:00Z","definitions":[{"definitionId":"018f3f66-2bd9-7b70-8000-000000000001","name":"/bin/sh policy-admin-id","valueType":"string"}]}"#.utf8))
    let values = try CustomAttributeDataOnlyValues.collect(definitions, collectedAt: "2026-08-11T12:01:00Z")
    XCTAssertEqual(values.values.count, 1)
    XCTAssertEqual(values.values[0].definitionId, "018f3f66-2bd9-7b70-8000-000000000001")
    XCTAssertEqual(values.values[0].value, .null)
  }
}
