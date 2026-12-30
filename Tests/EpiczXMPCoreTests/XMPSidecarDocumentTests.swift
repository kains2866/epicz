import Foundation
import XCTest
@testable import EpiczXMPCore

final class XMPSidecarDocumentTests: XCTestCase {
    func testMinimalAndReadBackAllFields() throws {
        let crop = XMPCrop(top: 0.1, left: 0.15, bottom: 0.9, right: 0.85, angle: -1.25)
        let state = XMPSidecarState(rating: 4, label: "Green", picked: true, orientation: 6, crop: crop)
        let xml = XMPSidecarDocument.minimal(state: state)
        let doc = try XCTUnwrap(XMPSidecarDocument(data: Data(xml.utf8)))
        let read = doc.readState()

        XCTAssertEqual(read.rating, 4)
        XCTAssertEqual(read.label, "Green")
        XCTAssertEqual(read.picked, true)
        XCTAssertEqual(read.orientation, 6)
        let readCrop = try XCTUnwrap(read.crop)
        XCTAssertEqual(readCrop.top, 0.1, accuracy: 1e-5)
        XCTAssertEqual(readCrop.left, 0.15, accuracy: 1e-5)
        XCTAssertEqual(readCrop.bottom, 0.9, accuracy: 1e-5)
        XCTAssertEqual(readCrop.right, 0.85, accuracy: 1e-5)
        XCTAssertEqual(readCrop.angle, -1.25, accuracy: 1e-5)
    }

    func testPreservesLightroomUnrelatedFieldsWhenUpdatingPickAndCrop() throws {
        let lightroomXMP = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Adobe XMP Core 7.0-c000">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmp:Rating="3"
            crs:Exposure2012="+0.45"
            crs:Contrast2012="+12">
           <dc:subject>
            <rdf:Bag>
             <rdf:li>street</rdf:li>
            </rdf:Bag>
           </dc:subject>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let updatedData = try XCTUnwrap(XMPSidecarDocument.applying([
            (.xmpDM, "good", "true"),
            (.xmp, "Label", "Red"),
            (.crs, "HasCrop", "True"),
            (.crs, "CropTop", "0.050000"),
            (.crs, "CropLeft", "0.050000"),
            (.crs, "CropBottom", "0.950000"),
            (.crs, "CropRight", "0.950000"),
            (.crs, "CropAngle", "2.000000"),
        ], to: Data(lightroomXMP.utf8)))

        let updatedText = try XCTUnwrap(String(data: updatedData, encoding: .utf8))
        XCTAssertTrue(updatedText.contains("crs:Exposure2012=\"+0.45\""))
        XCTAssertTrue(updatedText.contains("<rdf:li>street</rdf:li>"))

        let doc = try XCTUnwrap(XMPSidecarDocument(data: updatedData))
        let state = doc.readState()
        XCTAssertEqual(state.rating, 3)
        XCTAssertEqual(state.label, "Red")
        XCTAssertEqual(state.picked, true)
        XCTAssertEqual(state.crop?.angle ?? 0, 2.0, accuracy: 1e-5)
    }

    func testRemovingPickAndLabelLeavesOtherFieldsIntact() throws {
        let initial = XMPSidecarDocument.minimal(state: XMPSidecarState(rating: 5, label: "Blue", picked: true))
        let updatedData = try XCTUnwrap(XMPSidecarDocument.applying([
            (.xmpDM, "good", nil),
            (.xmp, "Label", nil),
        ], to: Data(initial.utf8)))

        let doc = try XCTUnwrap(XMPSidecarDocument(data: updatedData))
        let state = doc.readState()
        XCTAssertEqual(state.rating, 5)
        XCTAssertNil(state.label)
        XCTAssertNil(state.picked)
    }
}
