@testable import Satin
import Metal
import simd
import XCTest

/// Review candidates for named attributes and GPU-counted points. Each test prints one
/// `REVIEW <id> <verdict> <detail>` line and asserts nothing about the candidate itself.
final class ReviewAttributesTests: XCTestCase {
    private var context: Context!
    private var arena: FrameArena!
    private let pool = PacketStoragePool()

    override func setUpWithError() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        context = Context(device: device, sampleCount: 1, colorPixelFormat: .bgra8Unorm, depthPixelFormat: .depth32Float)
        arena = FrameArena(device: device)
    }

    private func report(_ id: String, _ verdict: String, _ detail: String) {
        print("REVIEW \(id) \(verdict) \(detail)")
    }

    private func positions(_ values: ContiguousArray<simd_float3>) throws -> PublishedAttribute {
        try PublishedAttribute.publishing(values, scalar: .float32, components: 3, allocator: context.gpuAllocator)
    }

    private func floats(_ value: Float, count: Int = 3) throws -> PublishedAttribute {
        try PublishedAttribute.publishing(ContiguousArray(repeating: value, count: count), scalar: .float32, components: 1,
                                          allocator: context.gpuAllocator)
    }

    private let triangle: ContiguousArray<simd_float3> = [[0, 0, 0], [1, 0, 0], [0, 1, 0]]

    /// A shared draw record the test can read back.
    private func drawArguments(vertexCount: Int, instanceCount: Int = 1) throws -> PointsDrawArguments {
        let buffer = try XCTUnwrap(context.device.makeBuffer(length: PointsDrawArguments.recordLength, options: .storageModeShared))
        buffer.contents().storeBytes(of: MTLDrawPrimitivesIndirectArguments(vertexCount: UInt32(vertexCount), instanceCount: UInt32(instanceCount),
                                                                            vertexStart: 0, baseInstance: 0),
                                     as: MTLDrawPrimitivesIndirectArguments.self)
        return try PointsDrawArguments(buffer: buffer, offset: 0)
    }

    private func record(_ mesh: Mesh) throws -> PacketStorage {
        let storage = pool.lease()
        let recorder = PacketRecorder(storage: storage, lease: arena.lease(frame: .zero))
        mesh.update()
        mesh.beginOccurrence(frame: .zero)
        let camera = PerspectiveCamera(context: context, position: [0, 0, 5], near: 0.1, far: 100, fov: 30)
        _ = try recorder.record(mesh, renderContext: context, pass: .color, materialPass: .all,
                                views: [RenderView(camera: camera, viewport: simd_float4(0, 0, 64, 64))])
        return storage
    }

    private func describe(_ bounds: Bounds?) -> String {
        guard let known = bounds else { return "unknown" }
        return "known(min \(known.min), max \(known.max))"
    }

    private func describe(_ drawCall: PacketDrawCall, in storage: PacketStorage) -> String {
        switch drawCall {
            case let .primitives(_, _, vertexCount, instanceCount):
                return "primitives(vertexCount \(vertexCount), instanceCount \(instanceCount))"
            case let .indirectPrimitives(_, bufferIndex, offset):
                let buffer = storage.buffers[Int(bufferIndex)]
                guard buffer.storageMode == .shared else { return "indirectPrimitives(private buffer)" }
                let arguments = buffer.contents().load(fromByteOffset: offset, as: MTLDrawPrimitivesIndirectArguments.self)
                return "indirectPrimitives(vertexCount \(arguments.vertexCount), instanceCount \(arguments.instanceCount))"
            default: return "\(drawCall)"
        }
    }

    // MARK: - 1

    func testInstancedMeshWithGPUCountedPoints() throws {
        let id = "INSTANCED-GPU-COUNT"
        let arguments = try drawArguments(vertexCount: 3)
        let points = try Points(attributes: [(.position, try positions(triangle))], bounds: nil, drawArguments: arguments)
        let geometry = Geometry(context: context, points: points, primitiveType: .triangle)
        let mesh = InstancedMesh(context: context, geometry: geometry, material: BasicColorMaterial(context: context), count: 4)
        mesh.setInstanceMatrices((0 ..< 4).map { index in
            var matrix = matrix_identity_float4x4
            matrix.columns.3.x = Float(index)
            return matrix
        })
        do {
            let storage = try record(mesh)
            guard let packet = storage.packets.first else {
                report(id, "BLOCKED", "recorded \(storage.packets.count) packets for an InstancedMesh of 4")
                return
            }
            let description = describe(packet.drawCall, in: storage)
            var usesPointsRecord = false
            var instances = -1
            switch packet.drawCall {
                case let .indirectPrimitives(_, bufferIndex, offset):
                    let buffer = storage.buffers[Int(bufferIndex)]
                    usesPointsRecord = buffer === arguments.buffer && offset == arguments.offset
                    if buffer.storageMode == .shared {
                        instances = Int(buffer.contents().load(fromByteOffset: offset, as: MTLDrawPrimitivesIndirectArguments.self).instanceCount)
                    }
                case let .primitives(_, _, _, instanceCount): instances = instanceCount
                default: break
            }
            let detail = "mesh.instanceCount=4 packets=\(storage.packets.count) drawCall=\(description) usesPointsOwnRecord=\(usesPointsRecord)"
            // The instance count is written in InstancedMesh.encode(in:), which this recording skips;
            // InstancedMeshGPUCountTests renders the real path.
            report(id, instances == 4 ? "NOT_REPRODUCED" : "SUPERSEDED", "recorded without encode(in:): \(detail)")
        } catch {
            report(id, "BLOCKED", "record threw \(error)")
        }
    }

    // MARK: - 2

    func testRemovingACustomAttributeLeavesItsBufferInTheSlot() throws {
        let id = "STALE-SLOT"
        func firstFloat(_ geometry: Geometry, _ name: AttributeName) -> String {
            guard let location = geometry.location(of: name) else { return "no location" }
            guard let buffer = geometry.vertexBuffers[location.bufferIndex] else { return "no buffer" }
            return "\(buffer.contents().load(as: Float.self))"
        }

        // CPU attributes: a holds 1s, b holds 2s.
        let geometry = Geometry(context: context)
        try geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: Array(triangle)), named: .position)
        try geometry.addAttribute(FloatBufferAttribute(defaultValue: 0, data: [1, 1, 1]), named: .custom("a"))
        try geometry.addAttribute(FloatBufferAttribute(defaultValue: 0, data: [2, 2, 2]), named: .custom("b"))
        geometry.update()
        let before = firstFloat(geometry, .custom("b"))
        let slotBefore = geometry.location(of: .custom("b"))?.index
        let buffersBefore = geometry.vertexBuffers.count
        geometry.removeAttribute(named: .custom("a"))
        geometry.update()
        let after = firstFloat(geometry, .custom("b"))
        let slotAfter = geometry.location(of: .custom("b"))?.index
        let buffersAfter = geometry.vertexBuffers.count
        let cpu = "cpu: b slot \(String(describing: slotBefore))->\(String(describing: slotAfter)), b's buffer first float \(before)->\(after) (b data is 2, a data was 1), vertexBuffers \(buffersBefore)->\(buffersAfter) for 2 attributes"

        // Published attributes: compared by buffer identity.
        let a = try floats(1), b = try floats(2)
        let published = Geometry(context: context, points: try Points(attributes: [(.position, try positions(triangle)), (.custom("a"), a), (.custom("b"), b)],
                                                                    bounds: nil), primitiveType: .point)
        published.update()
        published.removeAttribute(named: .custom("a"))
        published.update()
        let bound = published.location(of: .custom("b")).flatMap { published.vertexBuffers[$0.bufferIndex] }
        let publishedIsB = bound === b.buffer
        let publishedIsA = bound === a.buffer
        let gpu = "published: b's slot holds b=\(publishedIsB) a=\(publishedIsA) nil=\(bound == nil), vertexBuffers \(published.vertexBuffers.count) for 2 attributes"

        let stale = after != "2.0" || !publishedIsB || buffersAfter > 2 || published.vertexBuffers.count > 2
        report(id, stale ? "REPRODUCED" : "NOT_REPRODUCED", "\(cpu); \(gpu)")
    }

    // MARK: - 3

    func testAReusedSnapshotKeepsOldBoundsAndPose() throws {
        let id = "SNAPSHOT-STALE"
        let points = try Points(attributes: [(.position, try positions(triangle))], bounds: nil)
        let geometry = Geometry(context: context, points: points, primitiveType: .point)
        let first = try geometry.snapshot(allocator: context.gpuAllocator)

        geometry.suppliedBounds = Bounds(min: [-10, -10, -10], max: [10, 10, 10])
        let reusedBounds = try geometry.snapshot(reusing: first, allocator: context.gpuAllocator)
        let freshBounds = try geometry.snapshot(allocator: context.gpuAllocator)
        let boundsDetail = "bounds: first=\(describe(first.points.bounds)) after suppliedBounds reused=\(describe(reusedBounds.points.bounds)) fresh=\(describe(freshBounds.points.bounds)) boundsAreKnown=\(geometry.bounds != nil)"

        geometry.jointPalette = JointPalette(jointCount: 1)
        let reusedPose = try geometry.snapshot(reusing: freshBounds, allocator: context.gpuAllocator)
        let freshPose = try geometry.snapshot(allocator: context.gpuAllocator)
        let poseDetail = "pose: after jointPalette reused leftOutPose=\(reusedPose.leftOutPose) bounds=\(describe(reusedPose.points.bounds)); fresh leftOutPose=\(freshPose.leftOutPose) bounds=\(describe(freshPose.points.bounds))"

        let stale = describe(reusedBounds.points.bounds) != describe(freshBounds.points.bounds)
            || reusedPose.leftOutPose != freshPose.leftOutPose
            || describe(reusedPose.points.bounds) != describe(freshPose.points.bounds)
        report(id, stale ? "REPRODUCED" : "NOT_REPRODUCED", "\(boundsDetail); \(poseDetail)")
    }

    // MARK: - 4

    func testACustomNameThatIsAShaderKeyword() throws {
        let id = "KEYWORD-NAME"
        func pipelineCompiles(_ geometry: Geometry) -> Bool {
            let material = BasicColorMaterial(context: context)
            let mesh = Mesh(context: context, geometry: geometry, material: material)
            mesh.update()
            return material.shader?.getPipeline(renderContext: context, shadow: false, layout: mesh.drawLayout) != nil
        }
        func pointsGeometry(_ name: String) throws -> Geometry {
            Geometry(context: context, points: try Points(attributes: [(.position, try positions(triangle)), (.custom(name), try floats(1))],
                                                          bounds: nil), primitiveType: .point)
        }

        let control = pipelineCompiles(try pointsGeometry("heat"))
        var keywords: [String] = []
        var anyKeywordFails = false
        for name in ["float", "half", "kernel"] {
            let geometry: Geometry
            do { geometry = try pointsGeometry(name) } catch {
                keywords.append("\(name): Points.init threw \(error)")
                continue
            }
            var source = "// inject vertex\n"
            injectVertex(source: &source, vertexDescriptor: geometry.vertexDescriptor, attributeBindings: geometry.attributeBindings)
            let field = source.contains("float \(name) [[attribute(")
            let compiles = pipelineCompiles(geometry)
            if !compiles { anyKeywordFails = true }
            keywords.append("\(name): shaderName=\(AttributeName.custom(name).shaderName ?? "nil") structField=\(field) pipeline=\(compiles)")
        }

        // Names that differ only by case, added one at a time.
        let geometry = Geometry(context: context)
        try geometry.addAttribute(Float3BufferAttribute(defaultValue: .zero, data: Array(triangle)), named: .position)
        try geometry.addAttribute(FloatBufferAttribute(defaultValue: 0, data: [1, 1, 1]), named: .custom("age"))
        var addError = "none"
        do { try geometry.addAttribute(FloatBufferAttribute(defaultValue: 0, data: [2, 2, 2]), named: .custom("Age")) } catch { addError = "\(error)" }
        let both = geometry.hasAttribute(named: .custom("age")) && geometry.hasAttribute(named: .custom("Age"))
        var configuration = RenderingConfiguration()
        configuration.vertexDescriptor = geometry.vertexDescriptor
        configuration.attributeBindings = geometry.attributeBindings
        let defines = configuration.getDefines()
        let hasAge = defines.filter { $0.key == "HAS_AGE" }.count
        let bufferAge = defines.filter { $0.key == "SATIN_BUFFER_AGE" }.map { "\($0.value)" }
        let caseCompiles = pipelineCompiles(geometry)
        var pointsThrow = false
        do {
            _ = try Points(attributes: [(.position, try positions(triangle)), (.custom("age"), try floats(1)), (.custom("Age"), try floats(2))], bounds: nil)
        } catch { pointsThrow = true }
        let caseDetail = "addAttribute age+Age: second add threw \(addError) bothBound=\(both) HAS_AGE defines=\(hasAge) SATIN_BUFFER_AGE values=\(bufferAge) pipeline=\(caseCompiles) (Points.init throws=\(pointsThrow))"

        let reproduced = control && (anyKeywordFails || both)
        report(id, control ? (reproduced ? "REPRODUCED" : "NOT_REPRODUCED") : "BLOCKED",
               "control heat pipeline=\(control); \(keywords.joined(separator: ", ")); \(caseDetail)")
    }

    // MARK: - 5

    func testSquareCapsOnADiagonalLineAgainstTheStrokeBounds() throws {
        let id = "SQUARE-CAP-BOUNDS"
        let device = context.device
        let library = try device.makeLibrary(source: GPUStrokeTessellation.source, options: nil)
        let compiled = try GPUStrokeTessellation.functionNames.map { name in
            try device.makeComputePipelineState(function: try XCTUnwrap(library.makeFunction(name: name)))
        }
        let pipelines = try XCTUnwrap(GPUStrokeTessellation.Pipelines(compiled))

        func measure(_ line: ContiguousArray<simd_float3>, miterLimit: Float) throws -> (claimed: Bounds?, min: simd_float3, max: simd_float3, vertices: Int) {
            let points = try Points(positions: line, allocator: context.gpuAllocator)
            let style = Stroke.Style(width: 0.2, join: .miter, cap: .square, miterLimit: miterLimit)
            let commandBuffer = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
            let result = try XCTUnwrap(try GPUStrokeTessellation.encode(points: points, style: style, options: .plain, pipelines: pipelines,
                                                                        commandBuffer: commandBuffer, allocator: context.gpuAllocator))
            let length = result.count * result.position.layout.byteStride
            let shared = try XCTUnwrap(device.makeBuffer(length: length, options: .storageModeShared))
            let sharedArguments = try XCTUnwrap(device.makeBuffer(length: PointsDrawArguments.recordLength, options: .storageModeShared))
            let arguments = try XCTUnwrap(result.drawArguments)
            let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
            blit.copy(from: result.position.buffer, sourceOffset: 0, to: shared, destinationOffset: 0, size: length)
            blit.copy(from: arguments.buffer, sourceOffset: arguments.offset, to: sharedArguments, destinationOffset: 0, size: PointsDrawArguments.recordLength)
            blit.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            let drawn = min(Int(sharedArguments.contents().load(as: MTLDrawPrimitivesIndirectArguments.self).vertexCount), result.count)
            let vertices = UnsafeBufferPointer(start: shared.contents().bindMemory(to: simd_float4.self, capacity: result.count), count: drawn)
            var low = simd_float3(repeating: .infinity), high = simd_float3(repeating: -.infinity)
            for vertex in vertices {
                low = simd_min(low, simd_make_float3(vertex))
                high = simd_max(high, simd_make_float3(vertex))
            }
            return (result.bounds, low, high, drawn)
        }
        func escapes(_ measured: (claimed: Bounds?, min: simd_float3, max: simd_float3, vertices: Int)) -> Bool? {
            guard let claimed = measured.claimed, measured.vertices > 0 else { return nil }
            let tolerance = simd_float3(repeating: 1e-4)
            return any(measured.min .< claimed.min - tolerance) || any(measured.max .> claimed.max + tolerance)
        }

        let diagonal = try measure([[0, 0, 0], [1, 1, 0]], miterLimit: 1)
        let diagonalDefault = try measure([[0, 0, 0], [1, 1, 0]], miterLimit: 4)
        let axis = try measure([[0, 0, 0], [1, 0, 0]], miterLimit: 1)
        func text(_ label: String, _ measured: (claimed: Bounds?, min: simd_float3, max: simd_float3, vertices: Int)) -> String {
            "\(label): claimed \(describe(measured.claimed)) actual min \(measured.min) max \(measured.max) vertices \(measured.vertices) escapes=\(String(describing: escapes(measured)))"
        }
        let detail = "width 0.2 square cap; \(text("diagonal miterLimit 1", diagonal)); \(text("diagonal miterLimit 4", diagonalDefault)); \(text("axis-aligned miterLimit 1", axis))"
        guard let diagonalEscapes = escapes(diagonal) else {
            report(id, "BLOCKED", detail)
            return
        }
        report(id, diagonalEscapes ? "REPRODUCED" : "NOT_REPRODUCED", detail)
    }

    // MARK: - 6

    func testADrawCountAboveTheAttributeCountIsRecordedAsGiven() throws {
        let id = "COUNT-UNCLAMPED"
        do {
            let arguments = try drawArguments(vertexCount: 1000)
            let points = try Points(attributes: [(.position, try positions(triangle))], bounds: nil, drawArguments: arguments)
            let geometry = Geometry(context: context, points: points, primitiveType: .triangle)
            let mesh = Mesh(context: context, geometry: geometry, material: BasicColorMaterial(context: context))
            let storage = try record(mesh)
            guard let packet = storage.packets.first else {
                report(id, "BLOCKED", "recorded no packet")
                return
            }
            var sameRecord = false
            if case let .indirectPrimitives(_, bufferIndex, offset) = packet.drawCall {
                sameRecord = storage.buffers[Int(bufferIndex)] === arguments.buffer && offset == arguments.offset
            }
            let detail = "3 positions, record vertexCount 1000: Points.init accepted, geometry.vertexCount=\(geometry.vertexCount) drawCall=\(describe(packet.drawCall, in: storage)) sameRecordAsGiven=\(sameRecord); draw not executed"
            report(id, sameRecord ? "REPRODUCED" : "NOT_REPRODUCED", detail)
        } catch {
            report(id, "NOT_REPRODUCED", "rejected with \(error)")
        }
    }

    // MARK: - 7

    func testASweepOfPointsWithKnownBoundsHasNone() throws {
        let id = "SWEEP-NO-BOUNDS"
        let device = context.device
        let library = try device.makeLibrary(source: GPUPathSweep.source, options: nil)
        let compiled = try GPUPathSweep.functionNames.map { name in
            try device.makeComputePipelineState(function: try XCTUnwrap(library.makeFunction(name: name)))
        }
        let pipelines = try XCTUnwrap(GPUPathSweep.Pipelines(compiled))
        let points = try Points(positions: [[0, 0, 0], [1, 0, 0], [2, 0, 0]], allocator: context.gpuAllocator)
        let profile = try PublishedAttribute.publishing(ContiguousArray<simd_float2>([[1, 0], [0, 1], [-1, 0], [0, -1]]), scalar: .float32, components: 2,
                                                        allocator: context.gpuAllocator)
        let commandBuffer = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        let result = try XCTUnwrap(try GPUPathSweep.encode(points: points, profile: GPUPathSweep.Profile(attribute: profile, capacity: 4, count: nil),
                                                           options: GPUPathSweep.Options(radius: 0.1, caps: true, closesAll: false),
                                                           pipelines: pipelines, commandBuffer: commandBuffer, allocator: context.gpuAllocator))
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let geometry = Geometry(context: context, points: result, primitiveType: .triangle)
        let mesh = Mesh(context: context, geometry: geometry, material: BasicColorMaterial(context: context))
        let detail = "input bounds \(describe(points.bounds)), radius 0.1: swept bounds \(describe(result.bounds)) geometry.boundsAreKnown=\(geometry.bounds != nil) mesh.frustumCulled=\(mesh.frustumCulled) mesh.cullingBounds known=\(mesh.cullingBounds != nil)"
        if result.bounds == nil {
            report(id, "REPRODUCED", detail)
        } else {
            report(id, "NOT_REPRODUCED", detail)
        }
    }
}
