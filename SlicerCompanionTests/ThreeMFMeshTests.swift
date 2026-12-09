import XCTest

@testable import SlicerCompanionLib

final class ThreeMFMeshTests: XCTestCase {

    // MARK: - Helpers

    private func fixture(
        unit: String = "millimeter",
        model: String,
        items: [String],
        extra: [String: String] = [:]
    ) -> (String) -> Data? {
        let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <model unit="\(unit)" xml:lang="en-US" \
            xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" \
            xmlns:p="http://schemas.microsoft.com/3dmanufacturing/production/2015/06">
            <resources>\(model)</resources>
            <build>\(items.joined())</build>
            </model>
            """
        let files = extra.merging(["3D/3dmodel.model": xml]) { a, _ in a }
        return { path in files[path]?.data(using: .utf8) }
    }

    private func tri() -> String {
        """
        <object id="1" type="model"><mesh>
        <vertices><vertex x="0" y="0" z="0"/><vertex x="10" y="0" z="0"/><vertex x="0" y="10" z="0"/></vertices>
        <triangles><triangle v1="0" v2="1" v3="2"/></triangles>
        </mesh></object>
        """
    }

    /// An `<object>` made of one `<component>` referencing `ref` (optionally in another part file).
    private func comp(id: Int, ref: Int, path: String?, t: String? = nil) -> String {
        let p = path.map { #" p:path="\#($0)""# } ?? ""
        let tr = t.map { #" transform="\#($0)""# } ?? ""
        return #"<object id="\#(id)" type="model"><components><component objectid="\#(ref)"\#(p)\#(tr)/></components></object>"#
    }

    /// Wraps resources in a complete `<model>` document (a Bambu part file).
    private func modelFile(_ resources: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <model unit="millimeter" xml:lang="en-US" \
        xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" \
        xmlns:p="http://schemas.microsoft.com/3dmanufacturing/production/2015/06">
        <resources>\(resources)</resources><build/>
        </model>
        """
    }

    private func grid(triangles: Int) -> String {
        // Strip mesh: vertex i at (i, i%2, 0); triangle i uses vertices i, i+1, i+2.
        var s = "<object id=\"1\" type=\"model\"><mesh><vertices>"
        s.reserveCapacity(triangles * 80)
        for i in 0..<(triangles + 2) {
            s += "<vertex x=\"\(i)\" y=\"\(i % 2)\" z=\"0\"/>"
        }
        s += "</vertices><triangles>"
        for i in 0..<triangles {
            s += "<triangle v1=\"\(i)\" v2=\"\(i + 1)\" v3=\"\(i + 2)\"/>"
        }
        s += "</triangles></mesh></object>"
        return s
    }

    private func resource(_ name: String) -> URL {
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        return Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "Resources")!
    }

    // MARK: - Tests

    func testSingleTriangle_identity() throws {
        let mesh = try ThreeMFMeshParser.parse(loader: fixture(model: tri(), items: [#"<item objectid="1"/>"#]))
        XCTAssertEqual(mesh.triangleCount, 1)
        XCTAssertEqual(mesh.parts.count, 1)
        XCTAssertEqual(mesh.parts[0].vertices, [[0, 0, 0], [10, 0, 0], [0, 10, 0]])
        XCTAssertEqual(mesh.parts[0].color, ThreeMFMeshParser.defaultColor)
    }

    func testItemTransform_rowVectorConvention() throws {  // p' = p·M ; translation is the last row
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: tri(),
                items: [#"<item objectid="1" transform="0 1 0 -1 0 0 0 0 1 5 6 7"/>"#]))
        XCTAssertEqual(mesh.parts[0].vertices, [[5, 6, 7], [5, 16, 7], [-5, 6, 7]])
    }

    func testMirroredTransform_flipsWinding() throws {
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: tri(),
                items: [#"<item objectid="1" transform="-1 0 0 0 1 0 0 0 1 0 0 0"/>"#]))
        XCTAssertEqual(mesh.parts[0].vertices, [[0, 0, 0], [0, 10, 0], [-10, 0, 0]])  // v1,v3,v2
    }

    func testUnitInch_scaledToMillimetres() throws {
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(unit: "inch", model: tri(), items: [#"<item objectid="1"/>"#]))
        XCTAssertEqual(mesh.boundsMax.x, 254, accuracy: 1e-3)
    }

    func testBoundsAndMultipleItems() throws {  // same object built twice, second offset by 300 mm
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: tri(),
                items: [#"<item objectid="1"/>"#, #"<item objectid="1" transform="1 0 0 0 1 0 0 0 1 300 0 0"/>"#]))
        XCTAssertEqual(mesh.triangleCount, 2)
        XCTAssertEqual(mesh.boundsMin, [0, 0, 0])
        XCTAssertEqual(mesh.boundsMax, [310, 10, 0])
    }

    func testNoBuildItems_throwsNoGeometry() {
        XCTAssertThrowsError(try ThreeMFMeshParser.parse(loader: fixture(model: tri(), items: []))) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .noGeometry)
        }
    }

    func testMissingRootModel_throws() {
        XCTAssertThrowsError(try ThreeMFMeshParser.parse(loader: { _ in nil })) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .noRootModel)
        }
    }

    func testRepoSample_realZip() throws {
        let mesh = try ThreeMFMeshParser.parse(zipData: Data(contentsOf: resource("First Layer - square.3mf")))
        XCTAssertGreaterThan(mesh.triangleCount, 0)
    }

    func testLargeMesh_parsesUnder3Seconds() throws {  // 200_000 triangles, generated XML
        let model = grid(triangles: 200_000)
        let start = Date()
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(mesh.triangleCount, 200_000)
        XCTAssertLessThan(elapsed, 3)
    }

    // MARK: - Components and p:path

    func testComponentInSamePart() throws {
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: tri() + comp(id: 2, ref: 1, path: nil, t: "1 0 0 0 1 0 0 0 1 1 2 3"),
                items: [#"<item objectid="2"/>"#]))
        XCTAssertEqual(mesh.parts[0].vertices.first, [1, 2, 3])
    }

    func testComponentPath_otherModelFile_bambuLayout() throws {
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: comp(id: 2, ref: 1, path: "/3D/Objects/object_1.model", t: "1 0 0 0 1 0 0 0 1 128 128 34.69"),
                items: [#"<item objectid="2" transform="1 0 0 0 1 0 0 0 1 0 0 0"/>"#],
                extra: ["3D/Objects/object_1.model": modelFile(tri())]))
        XCTAssertEqual(mesh.parts[0].vertices.first!.x, 128, accuracy: 1e-4)
    }

    func testComponentAndItemTransformsCompose() throws {  // p·Mcomp·Mitem
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: tri() + comp(id: 2, ref: 1, path: nil, t: "1 0 0 0 1 0 0 0 1 10 0 0"),
                items: [#"<item objectid="2" transform="0 1 0 -1 0 0 0 0 1 0 0 0"/>"#]))
        XCTAssertEqual(mesh.parts[0].vertices.first, [0, 10, 0])
    }

    func testMissingPathTarget_skipsComponentKeepsOthers() throws {
        let model =
            tri() + #"<object id="3" type="model"><components>"#
            + #"<component objectid="1"/><component objectid="9" p:path="/3D/Objects/missing.model"/></components></object>"#
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(model: model, items: [#"<item objectid="3"/>"#]))
        XCTAssertEqual(mesh.triangleCount, 1)
    }

    func testOnlyMissingPath_throwsNoGeometry() {
        XCTAssertThrowsError(
            try ThreeMFMeshParser.parse(
                loader: fixture(
                    model: comp(id: 2, ref: 1, path: "/3D/Objects/missing.model"),
                    items: [#"<item objectid="2"/>"#]))
        ) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .noGeometry)
        }
    }

    func testComponentCycle_terminates() {
        let model = comp(id: 1, ref: 2, path: nil) + comp(id: 2, ref: 1, path: nil)
        XCTAssertThrowsError(
            try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        ) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .noGeometry)
        }
    }

    func testRealPrusaProject() throws {
        let mesh = try ThreeMFMeshParser.parse(
            zipData: Data(contentsOf: resource("SO101 follower - grip.3mf")))
        XCTAssertGreaterThan(mesh.triangleCount, 0)
    }

    func testRealBambuProject() throws {  // real p:path layout
        let mesh = try ThreeMFMeshParser.parse(
            zipData: Data(contentsOf: resource("Bambu synthetic single.3mf")))
        XCTAssertEqual(mesh.triangleCount, 60)
        XCTAssertEqual(mesh.parts.count, 1)
        XCTAssertEqual(mesh.parts[0].color, SIMD4<Float>(0, 0xAE / 255, 0x42 / 255, 1))
        for i in 0..<3 {
            XCTAssertTrue(mesh.boundsMin[i].isFinite && mesh.boundsMax[i].isFinite)
            XCTAssertLessThan(mesh.boundsMin[i], mesh.boundsMax[i])
        }
        // 40x40x20 box translated by (128, 128, 0).
        XCTAssertEqual(mesh.boundsMin, SIMD3<Float>(108, 108, 0))
        XCTAssertEqual(mesh.boundsMax, SIMD3<Float>(148, 148, 20))
    }

    func testGarbagePartFile_skipsComponentKeepsOthers() throws {
        let model =
            tri() + #"<object id="3" type="model"><components>"#
            + #"<component objectid="1"/><component objectid="1" p:path="/3D/Objects/bad.model"/></components></object>"#
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: model, items: [#"<item objectid="3"/>"#],
                extra: ["3D/Objects/bad.model": "<model><oops"]))
        XCTAssertEqual(mesh.triangleCount, 1)
    }

    func testMalformedRootModel_throws() {
        XCTAssertThrowsError(
            try ThreeMFMeshParser.parse(loader: { _ in Data("<model><oops".utf8) })
        ) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .malformedXML)
        }
    }

    // MARK: - Hardening

    func testTransform_crlfSeparated() throws {
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: tri(),
                items: ["<item objectid=\"1\" transform=\"1 0 0\r\n0 1 0\r\n0 0 1\r\n5 0 0\"/>"]))
        XCTAssertEqual(mesh.parts[0].vertices.first, [5, 0, 0])
    }

    func testNonFiniteVertex_throwsMalformedXML() {
        for bad in ["nan", "inf", "-inf"] {
            let model = tri().replacingOccurrences(of: #"<vertex x="10""#, with: #"<vertex x="\#(bad)""#)
            XCTAssertThrowsError(
                try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#])),
                bad
            ) {
                XCTAssertEqual($0 as? ThreeMFMeshError, .malformedXML)
            }
        }
    }

    func testTriangleIndexOutOfRange_throwsMalformedXML() {
        let model = tri().replacingOccurrences(of: #"v3="2""#, with: #"v3="3""#)
        XCTAssertThrowsError(
            try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        ) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .malformedXML)
        }
    }

    func testZIPReaderEntry_absentEntry_throwsNotFound() throws {
        let zip = try Data(contentsOf: resource("First Layer - square.3mf"))
        XCTAssertThrowsError(try ZIPReader.entry(named: "3D/does-not-exist.model", in: zip)) {
            XCTAssertEqual($0 as? ThumbnailExtractorError, .thumbnailNotFound)
        }
    }

    // MARK: - Colours

    private func twoTriObject(objectAttrs: String = "", triAttrs: [String] = ["", ""]) -> String {
        """
        <object id="1" type="model"\(objectAttrs)><mesh>
        <vertices><vertex x="0" y="0" z="0"/><vertex x="10" y="0" z="0"/><vertex x="0" y="10" z="0"/><vertex x="10" y="10" z="0"/></vertices>
        <triangles><triangle v1="0" v2="1" v3="2"\(triAttrs[0])/><triangle v1="1" v2="3" v3="2"\(triAttrs[1])/></triangles>
        </mesh></object>
        """
    }

    func testBaseMaterials_triangleP1() throws {
        let model = """
            <basematerials id="5"><base name="A" displaycolor="#FF0000"/><base name="B" displaycolor="#0000FF80"/></basematerials>
            <object id="1" type="model" pid="5" pindex="0"><mesh>
            <vertices><vertex x="0" y="0" z="0"/><vertex x="10" y="0" z="0"/><vertex x="0" y="10" z="0"/></vertices>
            <triangles><triangle v1="0" v2="1" v3="2" pid="5" p1="1"/></triangles>
            </mesh></object>
            """
        let mesh = try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        XCTAssertEqual(mesh.parts.map(\.color), [SIMD4<Float>(0, 0, 1, 128 / 255)])
    }

    func testManyColours_cappedAtMaxColorParts() throws {
        let n = 300
        let colours = (0..<n).map { i in
            String(format: ##"<color color="#%02X%02X00"/>"##, i % 256, i / 256)
        }.joined()
        let triangles = (0..<n).map { #"<triangle v1="0" v2="1" v3="2" pid="6" p1="\#($0)"/>"# }.joined()
        let model = #"<colorgroup id="6">\#(colours)</colorgroup>"#
            + #"<object id="1" type="model"><mesh><vertices>"#
            + #"<vertex x="0" y="0" z="0"/><vertex x="10" y="0" z="0"/><vertex x="0" y="10" z="0"/>"#
            + #"</vertices><triangles>\#(triangles)</triangles></mesh></object>"#
        let mesh = try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        XCTAssertEqual(mesh.parts.count, ThreeMFMeshParser.maxColorParts)
        XCTAssertEqual(mesh.triangleCount, n)
        XCTAssertEqual(mesh.parts.reduce(0) { $0 + $1.vertices.count }, n * 3)
    }

    func testColorGroup_objectDefault() throws {
        let model = ##"<colorgroup id="6"><color color="#00FF00"/></colorgroup>"##
            + twoTriObject(objectAttrs: #" pid="6" pindex="0""#)
        let mesh = try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        XCTAssertEqual(mesh.parts.map(\.color), [SIMD4<Float>(0, 1, 0, 1)])
        XCTAssertEqual(mesh.triangleCount, 2)
    }

    func testBambuExtruderColour() throws {
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: tri().replacingOccurrences(of: #"id="1""#, with: #"id="2""#),
                items: [#"<item objectid="2"/>"#],
                extra: [
                    "Metadata/model_settings.config":
                        #"<config><object id="2"><metadata key="extruder" value="2"/></object></config>"#,
                    "Metadata/project_settings.config": ##"{"filament_colour": ["#000000", "#00AE42"]}"##,
                ]))
        XCTAssertEqual(mesh.parts[0].color, SIMD4<Float>(0, 0xAE / 255, 0x42 / 255, 1))
    }

    /// Multi-component build object: part 1 overrides the object's extruder, part 2 inherits it.
    /// Proves buildObjectID and componentIndex reach the colour lookup.
    func testBambuPartExtruderOverridesObject() throws {
        let partFile = modelFile(
            tri() + tri().replacingOccurrences(of: #"id="1""#, with: #"id="2""#))
        let top = """
            <object id="9" type="model"><components>\
            <component objectid="1" p:path="/3D/Objects/o.model"/>\
            <component objectid="2" p:path="/3D/Objects/o.model"/>\
            </components></object>
            """
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: top, items: [#"<item objectid="9"/>"#],
                extra: [
                    "3D/Objects/o.model": partFile,
                    "Metadata/model_settings.config":
                        #"<config><object id="9"><metadata key="extruder" value="2"/><part id="1"><metadata key="extruder" value="1"/></part><part id="2"/></object></config>"#,
                    "Metadata/project_settings.config": ##"{"filament_colour": ["#FF0000", "#0000FF"]}"##,
                ]))
        XCTAssertEqual(mesh.parts.map(\.color), [SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 0, 1, 1)])
        XCTAssertEqual(mesh.triangleCount, 2)
    }

    /// Bambu keys `<part id>` by the top-level component's `objectid`, not its position:
    /// object 4 -> component objectid 3 (position 1) -> `<part id="3">`.
    func testBambuPartExtruder_keyedByComponentObjectID() throws {
        let partFile = modelFile(
            tri().replacingOccurrences(of: #"id="1""#, with: #"id="3""#)
                + tri().replacingOccurrences(of: #"id="1""#, with: #"id="5""#))
        let top = """
            <object id="4" type="model"><components>\
            <component objectid="3" p:path="/3D/Objects/o.model"/>\
            <component objectid="5" p:path="/3D/Objects/o.model"/>\
            </components></object>
            """
        let mesh = try ThreeMFMeshParser.parse(
            loader: fixture(
                model: top, items: [#"<item objectid="4"/>"#],
                extra: [
                    "3D/Objects/o.model": partFile,
                    "Metadata/model_settings.config":
                        #"<config><object id="4"><metadata key="extruder" value="2"/><part id="3"><metadata key="extruder" value="1"/></part></object></config>"#,
                    "Metadata/project_settings.config": ##"{"filament_colour": ["#FF0000", "#0000FF"]}"##,
                ]))
        XCTAssertEqual(mesh.parts.map(\.color), [SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 0, 1, 1)])
    }

    func testRealBambuProject_partIDsAreGlobal() throws {
        let mesh = try ThreeMFMeshParser.parse(
            zipData: Data(contentsOf: resource("Bambu synthetic global ids.3mf")))
        XCTAssertEqual(mesh.triangleCount, 60 + 12)
        // Part key is the component objectid (1 and 3): extruders 1 and 2 pick distinct colours.
        XCTAssertEqual(mesh.parts.count, 2)
        XCTAssertEqual(
            mesh.parts.map(\.color),
            [SIMD4<Float>(0, 0xAE / 255, 0x42 / 255, 1), SIMD4<Float>(0xE4 / 255, 0, 0x2B / 255, 1)])
        for i in 0..<3 {
            XCTAssertTrue(mesh.boundsMin[i].isFinite && mesh.boundsMax[i].isFinite)
            XCTAssertLessThan(mesh.boundsMin[i], mesh.boundsMax[i])
        }
    }

    // MARK: - Budgets and robustness

    func testFanOut_throwsTooLargeQuickly() {
        func comps(_ ref: Int) -> String {
            "<components>" + String(repeating: #"<component objectid="\#(ref)"/>"#, count: 200)
                + "</components>"
        }
        let model = tri()  // object 1: one triangle
            + #"<object id="2" type="model">\#(comps(1))</object>"#
            + #"<object id="3" type="model">\#(comps(2))</object>"#
            + #"<object id="4" type="model">\#(comps(3))</object>"#
        let start = Date()
        XCTAssertThrowsError(
            try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="4"/>"#]))
        ) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .tooLarge)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testEmptyFanOut_throwsTooLargeQuickly() {
        // Components fan out through objects that carry no triangles.
        func comps(_ ref: Int) -> String {
            "<components>" + String(repeating: #"<component objectid="\#(ref)"/>"#, count: 100)
                + "</components>"
        }
        var model = ""
        for id in 2...6 { model += #"<object id="\#(id)" type="model">\#(comps(id - 1))</object>"# }
        model += #"<object id="1" type="model"><components/></object>"#
        let start = Date()
        XCTAssertThrowsError(
            try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="6"/>"#]))
        ) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .tooLarge)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testSelfCycleWithTwoReferences_terminatesQuickly() {
        let model = """
            <object id="1" type="model"><mesh>
            <vertices><vertex x="0" y="0" z="0"/><vertex x="10" y="0" z="0"/><vertex x="0" y="10" z="0"/></vertices>
            <triangles><triangle v1="0" v2="1" v3="2"/></triangles></mesh>
            <components><component objectid="1"/><component objectid="1"/></components></object>
            """
        let start = Date()
        do {
            let mesh = try ThreeMFMeshParser.parse(
                loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
            XCTAssertLessThanOrEqual(mesh.triangleCount, ThreeMFMeshParser.maxTriangles)
        } catch {
            XCTAssertEqual(error as? ThreeMFMeshError, .tooLarge)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testPlacedVertexOverflow_dropsTriangleWithoutCrash() {
        let model = tri().replacingOccurrences(of: #"<vertex x="10""#, with: #"<vertex x="1e30""#)
        let item = #"<item objectid="1" transform="1e30 0 0 0 1 0 0 0 1 0 0 0"/>"#
        XCTAssertThrowsError(
            try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [item]))
        ) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .noGeometry)
        }
    }

    func testSliceExtensionVertices_areIgnored() throws {
        let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" \
            xmlns:s="http://schemas.microsoft.com/3dmanufacturing/slice/2015/07">
            <resources>
            <s:slicestack id="9"><s:slice ztop="1"><s:vertices><s:vertex x="1.5" y="2.5"/></s:vertices>\
            <s:polygon startv="0"><s:segment v2="0"/></s:polygon></s:slice></s:slicestack>
            \(tri())
            </resources><build><item objectid="1"/></build></model>
            """
        let mesh = try ThreeMFMeshParser.parse(
            loader: { $0 == "3D/3dmodel.model" ? xml.data(using: .utf8) : nil })
        XCTAssertEqual(mesh.triangleCount, 1)
    }

    func testPaintColorAttribute_ignored() throws {
        let model = twoTriObject(triAttrs: [#" paint_color="4""#, ""])
        let mesh = try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        XCTAssertEqual(mesh.parts.map(\.color), [ThreeMFMeshParser.defaultColor])
        XCTAssertEqual(mesh.triangleCount, 2)
    }

    func testTwoColours_twoParts() throws {
        let model = """
            <colorgroup id="3"><color color="#FF0000"/><color color="#0000FF"/></colorgroup>
            """ + twoTriObject(triAttrs: [#" pid="3" p1="0""#, #" pid="3" p1="1""#])
        let mesh = try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        XCTAssertEqual(mesh.parts.count, 2)
        XCTAssertEqual(mesh.triangleCount, 2)
        XCTAssertEqual(mesh.parts.map(\.color), [SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 0, 1, 1)])
    }

    func testUnparsableColourEntry_doesNotShiftIndices() throws {
        let model = """
            <basematerials id="4"><base name="bad" displaycolor="nonsense"/><base name="B" displaycolor="#0000FF"/></basematerials>
            """ + twoTriObject(triAttrs: [#" pid="4" p1="1""#, #" pid="4" p1="0""#])
        let mesh = try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        // p1=1 is blue (not shifted); p1=0 is unparsable and falls through to the default.
        XCTAssertEqual(mesh.parts.map(\.color), [SIMD4<Float>(0, 0, 1, 1), ThreeMFMeshParser.defaultColor])
    }

    // MARK: - Resource budgets

    func testTotalModelBytes_overBudget_throwsTooLarge() {
        let saved = ThreeMFMeshParser.maxModelBytes
        defer { ThreeMFMeshParser.maxModelBytes = saved }
        let part = modelFile(tri())
        // Each entry fits on its own; together they exceed the budget.
        ThreeMFMeshParser.maxModelBytes = part.utf8.count * 3
        let comps = (0..<6).map {
            #"<component objectid="1" p:path="/3D/Objects/\#($0).model"/>"#
        }.joined()
        let root = #"<object id="2" type="model"><components>\#(comps)</components></object>"#
        var extra: [String: String] = [:]
        for i in 0..<6 { extra["3D/Objects/\(i).model"] = part }
        let loader = fixture(model: root, items: [#"<item objectid="2"/>"#], extra: extra)
        XCTAssertThrowsError(try ThreeMFMeshParser.parse(loader: loader)) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .tooLarge)
        }
    }

    func testManyUnusedVerticesInstanced_throwsTooLargeQuickly() {
        var verts = ""
        for i in 0..<2000 { verts += "<vertex x=\"\(i)\" y=\"0\" z=\"0\"/>" }
        let base = """
            <object id="1" type="model"><mesh><vertices>\(verts)</vertices>
            <triangles><triangle v1="0" v2="1" v3="2"/></triangles></mesh></object>
            """
        let comps = String(repeating: #"<component objectid="1"/>"#, count: 3500)
        let root = base + #"<object id="2" type="model"><components>\#(comps)</components></object>"#
        let loader = fixture(model: root, items: [#"<item objectid="2"/>"#])
        let start = Date()
        XCTAssertThrowsError(try ThreeMFMeshParser.parse(loader: loader)) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .tooLarge)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testExtremeFiniteCoordinates_throwsTooLarge() {
        let model = """
            <object id="1" type="model"><mesh>
            <vertices><vertex x="1e38" y="0" z="0"/><vertex x="-1e38" y="0" z="0"/><vertex x="0" y="10" z="0"/></vertices>
            <triangles><triangle v1="0" v2="1" v3="2"/></triangles>
            </mesh></object>
            """
        XCTAssertThrowsError(
            try ThreeMFMeshParser.parse(loader: fixture(model: model, items: [#"<item objectid="1"/>"#]))
        ) {
            XCTAssertEqual($0 as? ThreeMFMeshError, .tooLarge)
        }
    }
}
