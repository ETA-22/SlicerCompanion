//
//  ThreeMFMesh.swift
//  SlicerCompanion
//
//  Pure-Swift 3MF mesh parser: turns the geometry of a 3MF package into
//  flat triangle soup (millimetres, 3MF axes, Z up) for 3D preview.
//

import Foundation
import os
import simd

// MARK: - Model

/// Triangles of one colour, as triangle soup (three vertices per triangle).
public struct MeshPart: Equatable, Sendable {
    public var color: SIMD4<Float>
    public var vertices: [SIMD3<Float>]

    public init(color: SIMD4<Float>, vertices: [SIMD3<Float>]) {
        self.color = color
        self.vertices = vertices
    }
}

public struct ThreeMFMesh: Sendable {
    public var parts: [MeshPart]
    public var boundsMin: SIMD3<Float>
    public var boundsMax: SIMD3<Float>
    public var triangleCount: Int

    public init(
        parts: [MeshPart], boundsMin: SIMD3<Float>, boundsMax: SIMD3<Float>, triangleCount: Int
    ) {
        self.parts = parts
        self.boundsMin = boundsMin
        self.boundsMax = boundsMax
        self.triangleCount = triangleCount
    }
}

public enum ThreeMFMeshError: Error, Equatable {
    case noRootModel
    case noGeometry
    case malformedXML
    /// The model expands to more geometry than the preview budget allows.
    case tooLarge
}

// MARK: - Parser

public enum ThreeMFMeshParser {
    public static let defaultColor = SIMD4<Float>(0xB4 / 255, 0xB4 / 255, 0xB4 / 255, 1)

    static let rootModelPath = "3D/3dmodel.model"
    static let maxComponentDepth = 16
    /// Maximum triangles emitted after expanding components; bigger models fall back
    /// to the embedded image.
    public static let maxTriangles = 2_000_000
    /// Maximum number of object visits while expanding components (guards fan-out
    /// through objects that carry no triangles).
    static let maxObjectVisits = 1_000_000
    /// Maximum uncompressed size of a model entry read from the archive.
    /// Also the budget for the total uncompressed size of all model entries in one parse.
    /// `var` only so tests can lower it.
    nonisolated(unsafe) static var maxModelBytes = 512 * 1024 * 1024
    /// Maximum distinct part files loaded in one parse.
    static let maxPartFiles = 10_000
    /// Maximum vertex transforms (vertices of an object x times it is emitted) per parse.
    public static let maxVertexTransforms = 6_000_000
    /// Maximum distinct colour parts; triangles in further colours join the first part.
    static let maxColorParts = 256
    /// Maximum extent of the finished model along any axis, in millimetres.
    static let maxExtent: Float = 1e7

    /// Running total of uncompressed model bytes read during one parse.
    final class ByteBudget {
        private var total = 0
        func add(_ n: Int) throws {
            total += n
            if total > ThreeMFMeshParser.maxModelBytes { throw ThreeMFMeshError.tooLarge }
        }
    }

    private static let log = Logger(subsystem: "org.slicercompanion", category: "ThreeMFMesh")

    public static func parse(zipData: Data) throws -> ThreeMFMesh {
        // Sizes are charged before decompressing, so an oversized entry is never inflated.
        let budget = ByteBudget()
        return try parse(loader: { path in
            do {
                let size = try ZIPReader.uncompressedSize(of: path, in: zipData)
                if size > maxModelBytes { throw ThreeMFMeshError.tooLarge }
                // Every entry the parser reads (models and Bambu configs) counts toward the budget.
                try budget.add(size)
                return try ZIPReader.entry(named: path, in: zipData)
            } catch ThumbnailExtractorError.thumbnailNotFound {
                return nil
            }
        }, budget: nil)
    }

    public static func parse(loader: (String) throws -> Data?) throws -> ThreeMFMesh {
        try parse(loader: loader, budget: ByteBudget())
    }

    /// `budget` nil means the loader already charges model bytes itself.
    private static func parse(
        loader: (String) throws -> Data?, budget: ByteBudget?
    ) throws -> ThreeMFMesh {
        guard let modelData = try loader(rootModelPath) else {
            throw ThreeMFMeshError.noRootModel
        }
        try budget?.add(modelData.count)
        let root = try collect(modelData)

        let bambu = BambuSettings(loader: loader)

        return try withoutActuallyEscaping(loader) { escapable in
            var resolver = Resolver(root: root, loader: escapable, bambu: bambu, budget: budget)
            try resolver.checkBudget(items: root.items)
            for item in root.items {
                try resolver.emitBuildItem(item)
            }
            return try resolver.finish()
        }
    }

    private static func collect(_ data: Data) throws -> ModelCollector {
        let collector = ModelCollector()
        let xml = XMLParser(data: data)
        xml.shouldProcessNamespaces = true
        xml.delegate = collector
        let parsed = xml.parse()
        if collector.tooLarge { throw ThreeMFMeshError.tooLarge }
        guard parsed, !collector.failed else {
            throw ThreeMFMeshError.malformedXML
        }
        return collector
    }

    // MARK: Assembly

    /// Where a triangle came from; used to look up per-part Bambu extruders.
    struct EmissionContext {
        /// The build item's `objectid`.
        var buildObjectID: Int
        /// `objectid` of the top-level component (within the build object) that produced
        /// the geometry; Bambu keys `<part id>` by it. nil when the build object itself
        /// carries the mesh.
        var componentObjectID: Int?
    }

    private struct Resolver {
        let root: ModelCollector
        let loader: (String) throws -> Data?
        let scale: Float
        /// Parsed part files by normalised path; nil caches a missing/unreadable file.
        var cache: [String: ModelCollector?] = [:]

        let bambu: BambuSettings
        let budget: ByteBudget?
        var vertexTransforms = 0
        /// Triangle soup grouped by colour, in order of first appearance.
        var partOrder: [SIMD4<Float>] = []
        var partSoup: [SIMD4<Float>: [SIMD3<Float>]] = [:]
        var triangleCount = 0
        var objectVisits = 0
        var lo = SIMD3<Float>(repeating: .infinity)
        var hi = SIMD3<Float>(repeating: -.infinity)

        init(
            root: ModelCollector, loader: @escaping (String) throws -> Data?, bambu: BambuSettings,
            budget: ByteBudget?
        ) {
            self.bambu = bambu
            self.budget = budget
            self.root = root
            self.loader = loader
            self.scale = root.unitScale
        }

        private struct CountKey: Hashable {
            var model: ObjectIdentifier
            var objectID: Int
            var depth: Int
        }
        private var countMemo: [CountKey: Cost] = [:]

        /// Expanded triangle and vertex-transform counts (both saturate past their limits).
        private struct Cost {
            var triangles = 0
            var vertices = 0
        }

        /// Rejects models whose component expansion exceeds the triangle budget before any
        /// geometry is built. Memoised, so fan-out costs one visit per (object, depth).
        mutating func checkBudget(items: [BuildItem]) throws {
            var total = Cost()
            for item in items {
                let c = try expandedCount(model: root, objectID: item.objectID, depth: 0)
                total.triangles += c.triangles
                total.vertices += c.vertices
                if total.triangles > ThreeMFMeshParser.maxTriangles
                    || total.vertices > ThreeMFMeshParser.maxVertexTransforms
                {
                    throw ThreeMFMeshError.tooLarge
                }
            }
        }

        private mutating func expandedCount(
            model: ModelCollector, objectID: Int, depth: Int
        ) throws -> Cost {
            let limit = ThreeMFMeshParser.maxTriangles
            let vlimit = ThreeMFMeshParser.maxVertexTransforms
            guard depth <= ThreeMFMeshParser.maxComponentDepth,
                let object = model.objects[objectID]
            else { return Cost() }
            let key = CountKey(model: ObjectIdentifier(model), objectID: objectID, depth: depth)
            if let known = countMemo[key] { return known }
            var total = Cost(
                triangles: object.indices.count / 3,
                vertices: object.indices.isEmpty ? 0 : object.vertices.count)
            for component in object.components {
                let target: ModelCollector
                if let path = component.path {
                    guard let loaded = try partFile(path) else { continue }
                    target = loaded
                } else {
                    target = model
                }
                let sub = try expandedCount(
                    model: target, objectID: component.objectID, depth: depth + 1)
                total.triangles += sub.triangles
                total.vertices += sub.vertices
                if total.triangles > limit || total.vertices > vlimit {
                    total.triangles = min(total.triangles, limit + 1)
                    total.vertices = min(total.vertices, vlimit + 1)
                    break
                }
            }
            countMemo[key] = total
            return total
        }

        mutating func emitBuildItem(_ item: BuildItem) throws {
            let ctx = EmissionContext(buildObjectID: item.objectID, componentObjectID: nil)
            try resolve(
                model: root, objectID: item.objectID, transform: item.transform,
                context: ctx, depth: 0)
        }

        mutating func finish() throws -> ThreeMFMesh {
            guard triangleCount > 0 else { throw ThreeMFMeshError.noGeometry }
            let extent = hi - lo
            let maxExtent = ThreeMFMeshParser.maxExtent
            guard lo.x.isFinite, lo.y.isFinite, lo.z.isFinite,
                hi.x.isFinite, hi.y.isFinite, hi.z.isFinite,
                extent.x.isFinite, extent.y.isFinite, extent.z.isFinite,
                extent.x <= maxExtent, extent.y <= maxExtent, extent.z <= maxExtent
            else { throw ThreeMFMeshError.tooLarge }
            let parts = partOrder.map { MeshPart(color: $0, vertices: partSoup[$0] ?? []) }
            return ThreeMFMesh(
                parts: parts, boundsMin: lo, boundsMax: hi, triangleCount: triangleCount)
        }

        /// `transform` maps this object's local space to build space (already composed
        /// innermost-first: p · Mcomponent · … · Mitem).
        private mutating func resolve(
            model: ModelCollector, objectID: Int, transform: ItemTransform,
            context: EmissionContext, depth: Int
        ) throws {
            objectVisits += 1
            guard objectVisits <= ThreeMFMeshParser.maxObjectVisits else {
                throw ThreeMFMeshError.tooLarge
            }
            guard depth <= ThreeMFMeshParser.maxComponentDepth else {
                log.warning("Component nesting deeper than limit at object \(objectID); skipped")
                return
            }
            guard let object = model.objects[objectID] else {
                log.warning("Object \(objectID) not found; skipped")
                return
            }
            if !object.indices.isEmpty {
                try emit(object, in: model, transform: transform, context: context)
            }
            for component in object.components {
                let target: ModelCollector
                if let path = component.path {
                    guard let loaded = try partFile(path) else {
                        log.warning("Part file \(path, privacy: .public) missing; component skipped")
                        continue
                    }
                    target = loaded
                } else {
                    target = model
                }
                var ctx = context
                if depth == 0 { ctx.componentObjectID = component.objectID }
                try resolve(
                    model: target, objectID: component.objectID,
                    transform: component.transform.then(transform), context: ctx,
                    depth: depth + 1)
            }
        }

        private mutating func partFile(_ path: String) throws -> ModelCollector? {
            let key = path.hasPrefix("/") ? String(path.dropFirst()) : path
            if let cached = cache[key] { return cached }
            guard cache.count < ThreeMFMeshParser.maxPartFiles else {
                throw ThreeMFMeshError.tooLarge
            }
            var result: ModelCollector?
            do {
                if let data = try loader(key) {
                    try budget?.add(data.count)
                    result = try ThreeMFMeshParser.collect(data)
                }
            } catch ThreeMFMeshError.tooLarge {
                throw ThreeMFMeshError.tooLarge
            } catch {
                log.warning("Part file \(key, privacy: .public) unreadable: \(String(describing: error), privacy: .public)")
            }
            cache[key] = .some(result)
            return result
        }

        private mutating func emit(
            _ object: ObjectMesh, in model: ModelCollector, transform t: ItemTransform,
            context: EmissionContext
        ) throws {
            guard triangleCount + object.indices.count / 3 <= ThreeMFMeshParser.maxTriangles else {
                throw ThreeMFMeshError.tooLarge
            }
            vertexTransforms += object.vertices.count
            guard vertexTransforms <= ThreeMFMeshParser.maxVertexTransforms else {
                throw ThreeMFMeshError.tooLarge
            }
            let fallback = bambu.color(for: context) ?? ThreeMFMeshParser.defaultColor
            let objectColor = model.color(pid: object.pid, index: object.pindex) ?? fallback
            // Row-vector convention: p' = p * M, translation in the last row.
            let mirrored = simd_dot(t.row0, simd_cross(t.row1, t.row2)) < 0
            let placed: [SIMD3<Float>] = object.vertices.map { p in
                (p.x * t.row0 + p.y * t.row1 + p.z * t.row2 + t.translation) * scale
            }
            func isFinite(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }
            for v in placed where isFinite(v) {
                lo = simd_min(lo, v)
                hi = simd_max(hi, v)
            }

            var i = 0
            while i < object.indices.count {
                let a = placed[Int(object.indices[i])]
                let b = placed[Int(object.indices[i + 1])]
                let c = placed[Int(object.indices[i + 2])]
                let tri = i / 3
                defer { i += 3 }
                // Placed (transformed, scaled) vertices can overflow even when the raw ones are finite.
                guard isFinite(a), isFinite(b), isFinite(c) else { continue }
                var color = objectColor
                let p1 = object.triP1[tri]
                if p1 >= 0 {
                    let pid = object.triPID[tri] >= 0 ? Int(object.triPID[tri]) : object.pid
                    if let found = model.color(pid: pid, index: Int(p1)) { color = found }
                }
                if partSoup[color] == nil {
                    if partOrder.count >= ThreeMFMeshParser.maxColorParts {
                        // Too many distinct colours: fold the rest into the first part.
                        color = partOrder[0]
                    } else {
                        partOrder.append(color)
                        var fresh: [SIMD3<Float>] = []
                        // Reserve only for the first part; one object's triangles can't all
                        // land in every colour, so per-colour reserves would multiply memory.
                        if partOrder.count == 1 { fresh.reserveCapacity(object.indices.count) }
                        partSoup[color] = fresh
                    }
                }
                let (second, third) = mirrored ? (c, b) : (b, c)
                partSoup[color]!.append(a)
                partSoup[color]!.append(second)
                partSoup[color]!.append(third)
                triangleCount += 1
            }
        }
    }
}

// MARK: - XML collection

private struct ComponentRef {
    var objectID: Int
    var path: String?
    var transform: ItemTransform
}

private struct ObjectMesh {
    var vertices: [SIMD3<Float>] = []
    /// Three vertex indices per triangle, flattened.
    var indices: [UInt32] = []
    var components: [ComponentRef] = []
    /// Per-triangle `pid` / `p1` (-1 when absent), parallel to `indices / 3`.
    var triPID: [Int32] = []
    var triP1: [Int32] = []
    /// Object-level default material (`pid` / `pindex`).
    var pid: Int?
    var pindex: Int = 0
}

// MARK: - Colours

private func parseHexColor(_ string: String) -> SIMD4<Float>? {
    var hex = Substring(string.trimmingCharacters(in: .whitespaces))
    if hex.hasPrefix("#") { hex = hex.dropFirst() }
    guard hex.count == 6 || hex.count == 8, let v = UInt32(hex, radix: 16) else { return nil }
    let r, g, b, a: UInt32
    if hex.count == 6 {
        (r, g, b, a) = (v >> 16 & 0xFF, v >> 8 & 0xFF, v & 0xFF, 0xFF)
    } else {
        (r, g, b, a) = (v >> 24 & 0xFF, v >> 16 & 0xFF, v >> 8 & 0xFF, v & 0xFF)
    }
    return SIMD4(Float(r), Float(g), Float(b), Float(a)) / 255
}

/// Bambu Studio / Orca project metadata: which filament each object or part uses,
/// and the filament colours.
private struct BambuSettings {
    /// Build-level object id -> extruder (1-based).
    var objectExtruder: [Int: Int] = [:]
    /// "objectID/partID" -> extruder (1-based).
    var partExtruder: [String: Int] = [:]
    var filamentColours: [SIMD4<Float>?] = []

    init(loader: (String) throws -> Data?) {
        if let data = try? loader("Metadata/project_settings.config"),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let list = json["filament_colour"] as? [String]
        {
            filamentColours = list.map(parseHexColor)
        }
        if let data = try? loader("Metadata/model_settings.config") {
            let delegate = BambuModelSettingsParser()
            let xml = XMLParser(data: data)
            xml.delegate = delegate
            _ = xml.parse()
            objectExtruder = delegate.objectExtruder
            partExtruder = delegate.partExtruder
        }
    }

    func color(for context: ThreeMFMeshParser.EmissionContext) -> SIMD4<Float>? {
        var extruder = objectExtruder[context.buildObjectID]
        if let n = context.componentObjectID,
            let partValue = partExtruder["\(context.buildObjectID)/\(n)"]
        {
            extruder = partValue
        }
        guard let e = extruder, e >= 1, e <= filamentColours.count else { return nil }
        return filamentColours[e - 1]
    }
}

private final class BambuModelSettingsParser: NSObject, XMLParserDelegate {
    var objectExtruder: [Int: Int] = [:]
    var partExtruder: [String: Int] = [:]
    private var objectID: Int?
    private var partID: Int?

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes a: [String: String]
    ) {
        switch elementName {
        case "object": objectID = a["id"].flatMap { Int($0) }
        case "part": partID = a["id"].flatMap { Int($0) }
        case "metadata":
            guard a["key"] == "extruder", let oid = objectID,
                let value = a["value"].flatMap({ Int($0) })
            else { return }
            if let pid = partID {
                partExtruder["\(oid)/\(pid)"] = value
            } else {
                objectExtruder[oid] = value
            }
        default: break
        }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "part" { partID = nil }
        if elementName == "object" { objectID = nil }
    }
}

private struct BuildItem {
    var objectID: Int
    var transform: ItemTransform
}

private struct ItemTransform {
    var row0 = SIMD3<Float>(1, 0, 0)
    var row1 = SIMD3<Float>(0, 1, 0)
    var row2 = SIMD3<Float>(0, 0, 1)
    var translation = SIMD3<Float>(0, 0, 0)

    /// Parses 12 whitespace-separated floats (`m00 m01 m02 m10 ... m32`).
    init?(_ string: String) {
        let v = string.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .compactMap { Float($0) }
        guard v.count == 12, v.allSatisfy({ $0.isFinite }) else { return nil }
        row0 = SIMD3(v[0], v[1], v[2])
        row1 = SIMD3(v[3], v[4], v[5])
        row2 = SIMD3(v[6], v[7], v[8])
        translation = SIMD3(v[9], v[10], v[11])
    }

    init() {}

    /// Applies `self`, then `outer` (row vectors: p · self · outer).
    func then(_ o: ItemTransform) -> ItemTransform {
        func rot(_ r: SIMD3<Float>) -> SIMD3<Float> { r.x * o.row0 + r.y * o.row1 + r.z * o.row2 }
        var m = ItemTransform()
        m.row0 = rot(row0)
        m.row1 = rot(row1)
        m.row2 = rot(row2)
        m.translation = rot(translation) + o.translation
        return m
    }
}

private final class ModelCollector: NSObject, XMLParserDelegate {
    var unitScale: Float = 1
    var objects: [Int: ObjectMesh] = [:]
    var items: [BuildItem] = []
    var failed = false
    /// Set when an object exceeds the vertex cap; the parse is aborted.
    var tooLarge = false
    /// `basematerials` / `colorgroup` resources by id.
    /// Unparsable entries stay as nil placeholders so later indices do not shift.
    var colorGroups: [Int: [SIMD4<Float>?]] = [:]

    private var groupID: Int?

    static let coreNS = "http://schemas.microsoft.com/3dmanufacturing/core/2015/02"
    static let materialNS = "http://schemas.microsoft.com/3dmanufacturing/material/2015/02"
    private static func isKnown(_ ns: String?) -> Bool { ns == coreNS || ns == materialNS }

    func color(pid: Int?, index: Int) -> SIMD4<Float>? {
        guard let pid, let group = colorGroups[pid], index >= 0, index < group.count else {
            return nil
        }
        return group[index]
    }

    private var currentID: Int?
    private var current = ObjectMesh()

    private static let unitScales: [String: Float] = [
        "micron": 0.001, "millimeter": 1, "centimeter": 10,
        "inch": 25.4, "foot": 304.8, "meter": 1000,
    ]

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes a: [String: String]
    ) {
        // Only core / materials elements; e.g. the Slice extension also has `vertex`.
        guard elementName == "model" || Self.isKnown(namespaceURI) else { return }
        switch elementName {
        case "model":
            if let unit = a["unit"] { unitScale = Self.unitScales[unit] ?? 1 }
        case "object":
            guard let id = a["id"].flatMap({ Int($0) }) else { return fail(parser) }
            currentID = id
            current = ObjectMesh()
            current.pid = a["pid"].flatMap { Int($0) }
            current.pindex = a["pindex"].flatMap { Int($0) } ?? 0
        case "basematerials", "colorgroup":
            groupID = a["id"].flatMap { Int($0) }
            if let id = groupID { colorGroups[id] = [] }
        case "base":
            if let id = groupID {
                colorGroups[id, default: []].append(a["displaycolor"].flatMap(parseHexColor))
            }
        case "color":
            if let id = groupID {
                colorGroups[id, default: []].append(a["color"].flatMap(parseHexColor))
            }
        case "vertex":
            guard currentID != nil,
                let x = a["x"].flatMap({ Float($0) }), x.isFinite,
                let y = a["y"].flatMap({ Float($0) }), y.isFinite,
                let z = a["z"].flatMap({ Float($0) }), z.isFinite
            else { return fail(parser) }
            guard current.vertices.count < ThreeMFMeshParser.maxVertexTransforms else {
                tooLarge = true
                return parser.abortParsing()
            }
            current.vertices.append(SIMD3(x, y, z))
        case "triangle":
            guard currentID != nil,
                let v1 = a["v1"].flatMap({ UInt32($0) }),
                let v2 = a["v2"].flatMap({ UInt32($0) }),
                let v3 = a["v3"].flatMap({ UInt32($0) })
            else { return fail(parser) }
            current.indices.append(v1)
            current.indices.append(v2)
            current.indices.append(v3)
            current.triPID.append(a["pid"].flatMap { Int32($0) } ?? -1)
            current.triP1.append(a["p1"].flatMap { Int32($0) } ?? -1)
        case "component":
            guard currentID != nil, let id = a["objectid"].flatMap({ Int($0) }) else {
                return fail(parser)
            }
            var transform = ItemTransform()
            if let raw = a["transform"] {
                guard let parsed = ItemTransform(raw) else { return fail(parser) }
                transform = parsed
            }
            current.components.append(
                ComponentRef(objectID: id, path: Self.pathAttribute(a), transform: transform))
        case "item":
            guard let id = a["objectid"].flatMap({ Int($0) }) else { return fail(parser) }
            var transform = ItemTransform()
            if let raw = a["transform"] {
                guard let parsed = ItemTransform(raw) else { return fail(parser) }
                transform = parsed
            }
            items.append(BuildItem(objectID: id, transform: transform))
        default:
            break
        }
    }

    /// With namespace processing on, attribute keys keep their prefix (`p:path`).
    private static func pathAttribute(_ a: [String: String]) -> String? {
        if let v = a["p:path"] ?? a["path"] { return v }
        return a.first(where: { $0.key.hasSuffix(":path") })?.value
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard Self.isKnown(namespaceURI) else { return }
        if elementName == "basematerials" || elementName == "colorgroup" { groupID = nil }
        guard elementName == "object", let id = currentID else { return }
        // Reject triangles that point outside the vertex array.
        let count = UInt32(current.vertices.count)
        if current.indices.contains(where: { $0 >= count }) { return fail(parser) }
        objects[id] = current
        currentID = nil
        current = ObjectMesh()
    }

    private func fail(_ parser: XMLParser) {
        failed = true
        parser.abortParsing()
    }
}
