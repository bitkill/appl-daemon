// Regenerates Resources/AppIcon.icns by path tracing a 3D version of the mark
// (Metal, about 30 seconds on Apple silicon). From the package root:
//   swiftc -O Sources/appl-daemon/Mark.swift Resources/icon/main.swift -o .build/make-icon
//   .build/make-icon .build/AppIcon.iconset
//   iconutil -c icns .build/AppIcon.iconset -o Resources/AppIcon.icns

import AppKit
import Metal

let samplesPerPixel = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 4096
let canvas = 1024

// MARK: - Shape fields

// Everything is in artwork units (the apple is 100 wide), centered on the
// icon, y up. One unit is `scale` points on the 1024pt canvas.
let scale = 5.9
let gridSize = 1024
let gridSpan = 112.0
let cell = gridSpan / Double(gridSize)

/// Flattens a path to line segments, moved to centered, y-up coordinates.
func segments(_ path: CGPath, _ toArt: CGAffineTransform = .identity) -> [(SIMD2<Double>, SIMD2<Double>)] {
    var result: [(SIMD2<Double>, SIMD2<Double>)] = []
    var start = SIMD2<Double>(), last = SIMD2<Double>()
    func convert(_ point: CGPoint) -> SIMD2<Double> {
        let q = point.applying(toArt)
        return [q.x - 50, 49.5 - q.y]
    }
    path.applyWithBlock { element in
        let e = element.pointee
        switch e.type {
        case .moveToPoint:
            last = convert(e.points[0])
            start = last
        case .addLineToPoint:
            let next = convert(e.points[0])
            result.append((last, next))
            last = next
        case .addCurveToPoint:
            let a = last, b = convert(e.points[0]), c = convert(e.points[1]), d = convert(e.points[2])
            for i in 1...48 {
                let t = Double(i) / 48, s = 1 - t
                let next = a * (s * s * s) + b * (3 * s * s * t) + c * (3 * s * t * t) + d * (t * t * t)
                result.append((last, next))
                last = next
            }
        case .closeSubpath:
            if last != start { result.append((last, start)) }
            last = start
        default: break
        }
    }
    return result
}

func distance(_ p: SIMD2<Double>, _ lines: [(SIMD2<Double>, SIMD2<Double>)]) -> Double {
    var best = Double.infinity
    for (a, b) in lines {
        let ab = b - a, ap = p - a
        let length = (ab * ab).sum()
        let t = length > 0 ? min(max((ap * ab).sum() / length, 0), 1) : 0
        let d = ap - ab * t
        best = min(best, (d * d).sum())
    }
    return best.squareRoot()
}

/// Solves laplacian(u) = -4 inside the silhouette with u = 0 on its outline.
/// sqrt(u) is then a smoothly inflated shape (a circle gives a sphere).
func inflate(_ signed: [Float]) -> [Float] {
    var u: [Float] = []
    var size = 64
    while size <= gridSize {
        let step = gridSize / size
        let h = Float(cell) * Float(step)
        var next = [Float](repeating: 0, count: size * size)
        let previous = size / 2
        // Distance to the outline, sampled at this level's cell centers.
        func edge(_ x: Int, _ y: Int) -> Float { signed[(y * step + step / 2) * gridSize + x * step + step / 2] }
        for y in 0..<size {
            for x in 0..<size where edge(x, y) < 0 && !u.isEmpty { next[y * size + x] = u[(y / 2) * previous + x / 2] }
        }
        let omega = 2 / (1 + sin(Float.pi / (Float(size) * 0.8)))
        for _ in 0..<min(size * 3, 500) {
            for color in 0..<2 {
                for y in 1..<(size - 1) {
                    for x in 1..<(size - 1) where (x + y) & 1 == color {
                        let d = edge(x, y)
                        guard d < 0 else { continue }
                        let i = y * size + x
                        // Outside neighbors sit past the outline, so their
                        // value continues the slope down through zero. That
                        // part is proportional to this cell: solve for it.
                        var sum: Float = 0, weight: Float = 4
                        for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] {
                            let nd = edge(nx, ny)
                            if nd < 0 { sum += next[ny * size + nx] } else { weight += min(nd / max(-d, 0.1 * h), 8) }
                        }
                        next[i] += omega * ((sum + 4 * h * h) / weight - next[i])
                    }
                }
            }
        }
        u = next
        size *= 2
    }
    return u
}

let outline = segments(Mark.apple) + segments(Mark.leaf)
// Larger than in the flat mark, where the links need more margin.
let links = segments(Mark.links, CGAffineTransform(a: 0.32, b: 0, c: 0, d: 0.32, tx: 21.2, ty: 33.5))
let silhouette = CGMutablePath()
silhouette.addPath(Mark.apple)
silhouette.addPath(Mark.leaf)

struct Shared<T>: @unchecked Sendable { let pointer: UnsafeMutablePointer<T> }
var signed = [Float](repeating: 0, count: gridSize * gridSize)
var linkDistance = signed
signed.withUnsafeMutableBufferPointer { a in
    linkDistance.withUnsafeMutableBufferPointer { b in
        let a = Shared(pointer: a.baseAddress!), b = Shared(pointer: b.baseAddress!)
        let outline = outline, links = links
        nonisolated(unsafe) let shape = silhouette.copy()!
        let (n, cell, span) = (gridSize, cell, gridSpan)
        DispatchQueue.concurrentPerform(iterations: n) { y in
            for x in 0..<n {
                let p = SIMD2((Double(x) + 0.5) * cell - span / 2, (Double(y) + 0.5) * cell - span / 2)
                let inside = shape.contains(CGPoint(x: p.x + 50, y: 49.5 - p.y))
                a.pointer[y * n + x] = Float(distance(p, outline) * (inside ? -1 : 1))
                b.pointer[y * n + x] = Float(distance(p, links))
            }
        }
    }
}
let inflated = inflate(signed)
var fields = [SIMD2<Float>](repeating: .zero, count: gridSize * gridSize)
for i in fields.indices {
    fields[i] = [signed[i] < 0 ? inflated[i] : -signed[i] * 40, linkDistance[i]]
}

// MARK: - Path tracer

let shader = """
#include <metal_stdlib>
using namespace metal;

constant float SPAN = \(gridSpan), GRID = \(gridSize), PIXEL = \(1 / scale), CANVAS = \(canvas);
constant float TILE = \(412 / scale), CORNER = \(186 / scale), BEVEL = 3.2;
constant float PUFF = 0.5, TUBE = 2.55;

struct Rng {
    uint s;
    float next() {
        s = s * 747796405u + 2891336453u;
        uint w = ((s >> ((s >> 28) + 4)) ^ s) * 277803737u;
        return float((w >> 22) ^ w) * 2.3283064e-10f;
    }
};

// Cubic B-spline lookup: smooth normals for the reflections.
float2 field(texture2d<float> t, float2 p) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 c = (p / SPAN + 0.5) * GRID - 0.5, i = floor(c), f = c - i;
    float2 w0 = (1 - f) * (1 - f) * (1 - f) / 6, w1 = (4 - 6 * f * f + 3 * f * f * f) / 6;
    float2 w3 = f * f * f / 6, w2 = 1 - w0 - w1 - w3;
    float2 g0 = w0 + w1, g1 = w2 + w3;
    float2 a = (i - 0.5 + w1 / g0) / GRID, b = (i + 1.5 + w3 / g1) / GRID;
    return g0.y * (g0.x * t.sample(s, a, level(0)).xy + g1.x * t.sample(s, float2(b.x, a.y), level(0)).xy)
         + g1.y * (g0.x * t.sample(s, float2(a.x, b.y), level(0)).xy + g1.x * t.sample(s, b, level(0)).xy);
}

float tile2D(float2 p) {
    float2 q = abs(p) - TILE + CORNER;
    return length(max(q, 0)) + min(max(q.x, q.y), 0.0) - CORNER;
}

// Distance to the nearest surface, and its material: 0 tile, 1 apple, 2 links.
float2 scene(texture2d<float> t, float3 p) {
    float2 e = float2(tile2D(p.xy) + BEVEL, p.z + BEVEL);
    float2 best = float2(length(max(e, 0)) + min(max(e.x, e.y), 0.0) - BEVEL, 0);

    float2 q = abs(p.xy) - SPAN / 2 + 1;
    float outside = length(max(q, 0));
    if (outside > 0) return outside + 0.5 < best.x ? float2(outside + 0.5, 1) : best;

    float2 v = field(t, p.xy);
    float k = PUFF * PUFF, h = 0.12;
    float2 g = float2(field(t, p.xy + float2(h, 0)).x - v.x, field(t, p.xy + float2(0, h)).x - v.x) / h;
    float z = max(p.z, 0.0);
    float apple = (z * z - k * v.x) / max(length(float3(k * g, 2 * z)), 1.0);
    if (apple < best.x) best = float2(apple, 1);

    float link = v.y - TUBE;
    if (link < 2 && v.x > 0) link = length(float2(v.y, p.z - PUFF * sqrt(v.x) - 0.25)) - TUBE;
    if (link < best.x) best = float2(link, 2);
    return best;
}

float3 normalAt(texture2d<float> t, float3 p) {
    const float2 e = float2(1, -1);
    const float h = 0.06;
    return normalize(e.xyy * scene(t, p + e.xyy * h).x + e.yyx * scene(t, p + e.yyx * h).x
                   + e.yxy * scene(t, p + e.yxy * h).x + e.xxx * scene(t, p + e.xxx * h).x);
}

// A photo studio: a big softbox up and to the left, a strip on the right.
float3 studio(float3 d) {
    float3 c = mix(float3(0.10, 0.11, 0.14), float3(0.42, 0.45, 0.52), smoothstep(-0.6, 1.0, d.y));
    if (d.z > 0.02) {
        float2 q = d.xy / d.z;
        float2 key = abs(q - float2(-0.95, 1.55)) - float2(0.75, 0.6);
        c += float3(9.0, 8.7, 8.2) * (1 - smoothstep(-0.12, 0.05, max(key.x, key.y)));
        float2 rim = abs(q - float2(2.6, -0.5)) - float2(0.35, 1.6);
        c += float3(3.4, 4.0, 5.2) * (1 - smoothstep(-0.12, 0.05, max(rim.x, rim.y)));
    }
    return c;
}

float3 cosineAround(float3 n, thread Rng& r) {
    float a = 6.2831853 * r.next(), z = 1 - 2 * r.next(), s = sqrt(max(0.0, 1 - z * z));
    return normalize(n * 1.0001 + float3(s * cos(a), s * sin(a), z));
}

float3 trace(texture2d<float> t, float3 o, float3 d, thread Rng& r) {
    float3 light = 0, weight = 1;
    for (int bounce = 0; bounce < 6; bounce++) {
        float along = 0, material = -1;
        for (int i = 0; i < 220; i++) {
            float3 p = o + d * along;
            if ((p.z > 32 && d.z >= 0) || along > 260) break;
            float2 s = scene(t, p);
            if (s.x < 0.004) { material = s.y; break; }
            along += max(s.x * 0.65, 0.003);
        }
        if (material < 0) return light + weight * min(studio(d), bounce > 1 ? 4.0 : 20.0);

        float3 p = o + d * along, n = normalAt(t, p);
        if (dot(n, d) > 0) n = normalize(n - 1.01 * dot(n, d) * d);
        float3 albedo = float3(0.86, 0.86, 0.87);
        float rough = 0.05;
        if (material < 0.5) {
            float up = clamp(p.y / TILE * 0.5 + 0.5, 0.0, 1.0);
            albedo = mix(float3(0.012, 0.012, 0.018), float3(0.055, 0.058, 0.075), up);
            rough = 0.38;
        } else if (material > 1.5) {
            albedo = float3(0.008, 0.008, 0.011);
            rough = 0.07;
        }
        float fresnel = 0.04 + 0.96 * pow(1 - max(dot(n, -d), 0.0), 5.0);
        fresnel *= 1 - 0.6 * rough;
        o = p + n * 0.03;
        if (r.next() < fresnel) {
            float3 m = normalize(n + rough * (cosineAround(n, r) - n));
            d = reflect(d, m);
            if (dot(d, n) <= 0) return light;
        } else {
            weight *= albedo;
            d = cosineAround(n, r);
        }
        if (bounce > 2) {
            float keep = clamp(max3(weight.x, weight.y, weight.z), 0.05, 0.95);
            if (r.next() > keep) return light;
            weight /= keep;
        }
    }
    return light;
}

kernel void render(texture2d<float> t [[texture(0)]], device float4* sum [[buffer(0)]],
                   constant uint2& pass [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {
    uint index = id.y * uint(CANVAS) + id.x;
    Rng r { (index * 1973u + pass.x * 9277u) ^ 0x5bd1e995u };
    r.next();
    float4 total = 0;
    for (uint i = 0; i < pass.y; i++) {
        float2 p = float2(id.x + r.next() - CANVAS / 2, CANVAS / 2 - id.y - r.next()) * PIXEL;
        if (tile2D(p) < -0.01) total += float4(trace(t, float3(p, 40), float3(0, 0, -1), r), 1);
    }
    sum[index] += total;
}
"""

let device = MTLCreateSystemDefaultDevice()!
let pipeline = try device.makeComputePipelineState(
    function: device.makeLibrary(source: shader, options: nil).makeFunction(name: "render")!)
let descriptor = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: .rg32Float, width: gridSize, height: gridSize, mipmapped: false)
let texture = device.makeTexture(descriptor: descriptor)!
texture.replace(
    region: MTLRegionMake2D(0, 0, gridSize, gridSize), mipmapLevel: 0, withBytes: fields,
    bytesPerRow: gridSize * MemoryLayout<SIMD2<Float>>.stride)
let sums = device.makeBuffer(length: canvas * canvas * 16, options: .storageModeShared)!
let queue = device.makeCommandQueue()!
let perPass = 8
let passes = max(1, samplesPerPixel / perPass)
for index in 0..<passes {
    let commands = queue.makeCommandBuffer()!
    let encoder = commands.makeComputeCommandEncoder()!
    var pass = SIMD2<UInt32>(UInt32(index), UInt32(perPass))
    encoder.setComputePipelineState(pipeline)
    encoder.setTexture(texture, index: 0)
    encoder.setBuffer(sums, offset: 0, index: 0)
    encoder.setBytes(&pass, length: 8, index: 1)
    encoder.dispatchThreads(
        MTLSize(width: canvas, height: canvas, depth: 1),
        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    encoder.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    if let error = commands.error { fatalError("\(error)") }
}

// MARK: - Output

/// ACES-like filmic curve, then sRGB encoding.
func tone(_ value: Float) -> Float {
    let x = max(value, 0) * 1.05
    let y = min(max(x * (2.51 * x + 0.03) / (x * (2.43 * x + 0.59) + 0.14), 0), 1)
    return y <= 0.0031308 ? 12.92 * y : 1.055 * pow(y, 1 / 2.4) - 0.055
}

let sum = sums.contents().bindMemory(to: SIMD4<Float>.self, capacity: canvas * canvas)
var pixels = [UInt8](repeating: 0, count: canvas * canvas * 4)
for i in 0..<(canvas * canvas) where sum[i].w > 0 {
    let alpha = sum[i].w / Float(passes * perPass)
    for c in 0..<3 { pixels[i * 4 + c] = UInt8(tone(sum[i][c] / sum[i].w) * alpha * 255 + 0.5) }
    pixels[i * 4 + 3] = UInt8(alpha * 255 + 0.5)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue
let tile = pixels.withUnsafeMutableBytes {
    CGContext(
        data: $0.baseAddress, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: canvas * 4,
        space: space, bitmapInfo: bitmap)!.makeImage()!
}

/// The render at one size, with the standard macOS icon shadow under it.
func image(_ size: Int) -> Data {
    let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: bitmap)!
    let unit = CGFloat(size) / 1024
    context.interpolationQuality = .high
    context.setShadow(
        offset: CGSize(width: 0, height: -10 * unit), blur: 24 * unit,
        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
    context.draw(tile, in: CGRect(x: 0, y: 0, width: size, height: size))
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try image(points).write(to: output.appending(path: "icon_\(points)x\(points).png"))
    try image(points * 2).write(to: output.appending(path: "icon_\(points)x\(points)@2x.png"))
}
