// Converts an HD texture pack's BC7 files to ASTC 4x4 for the iPhone version: same size, same names.
// iOS offers the renderer no BC formats. A texture ASTC would visibly change (mostly small ones with soft
// edges) is stored uncompressed instead; other files are copied as they are.
// swift convert_pack_ios.swift <pack folder> <output folder>      (needs an Apple silicon Mac)
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 3, let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
    fatalError("usage: convert_pack_ios.swift <pack folder> <output folder>")
}
let library = try device.makeLibrary(source: """
    #include <metal_stdlib>
    using namespace metal;
    kernel void decode(texture2d<float> source [[texture(0)]], device uchar4* out [[buffer(0)]],
                       uint2 at [[thread_position_in_grid]]) {
        out[at.y * source.get_width() + at.x] = uchar4(round(source.read(at) * 255.0));
    }
    """, options: nil)
let pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "decode")!)

// The GPU decodes the blocks, so the pixels are exactly what the game would sample, alpha included.
func decode(_ blocks: Data, _ format: MTLPixelFormat, _ width: Int, _ height: Int) -> Data {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height,
                                                              mipmapped: false)
    let texture = device.makeTexture(descriptor: descriptor)!
    blocks.withUnsafeBytes {
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!,
                        bytesPerRow: (width + 3) / 4 * 16)
    }
    let buffer = device.makeBuffer(length: width * height * 4, options: .storageModeShared)!
    let commands = queue.makeCommandBuffer()!, encoder = commands.makeComputeCommandEncoder()!
    encoder.setComputePipelineState(pipeline)
    encoder.setTexture(texture, index: 0)
    encoder.setBuffer(buffer, offset: 0, index: 0)
    encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    encoder.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    return Data(bytes: buffer.contents(), count: buffer.length)
}

func encode(_ pixels: Data, _ width: Int, _ height: Int) -> Data? {
    // ImageIO stores ASTC bottom row first, the game reads top row first.
    var flipped = Data(capacity: pixels.count)
    for row in (0..<height).reversed() { flipped.append(pixels[(row * width * 4)..<((row + 1) * width * 4)]) }
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue) // straight alpha: colour under alpha 0 matters
    guard let provider = CGDataProvider(data: flipped as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info,
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { return nil }
    let file = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(file, "org.khronos.astc" as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, image,
                               [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    let astc = file as Data
    // 16-byte header: magic, then the block size.
    guard astc.count == 16 + (width + 3) / 4 * ((height + 3) / 4) * 16, astc[4] == 4, astc[5] == 4 else {
        print("unexpected ASTC block \(astc.count > 5 ? "\(astc[4])x\(astc[5])" : "?")")
        return nil
    }
    return astc.dropFirst(16)
}

func value(_ data: Data, _ at: Int) -> Int { data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: at, as: UInt32.self)) } }

let input = URL(fileURLWithPath: args[1], isDirectory: true), output = URL(fileURLWithPath: args[2], isDirectory: true)
let minimumQuality = 38.0 // dB
var converted = 0, plain = 0, copied = 0, failed = 0, worst = (Double.infinity, ""), sum = 0.0
for case let name as String in FileManager.default.enumerator(atPath: input.path)! {
    let from = input.appendingPathComponent(name), to = output.appendingPathComponent(name)
    guard ["dds", "png"].contains(from.pathExtension.lowercased()) else { continue }
    try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
    try autoreleasepool {
        let file = try Data(contentsOf: from)
        guard file.count > 148, file[84..<88].elementsEqual("DX10".utf8), value(file, 128) == 98 else {
            try file.write(to: to)
            copied += 1
            return
        }
        let height = value(file, 12), width = value(file, 16)
        let size = (width + 3) / 4 * ((height + 3) / 4) * 16
        let pixels = decode(file.subdata(in: 148..<(148 + size)), .bc7_rgbaUnorm, width, height)
        guard let blocks = encode(pixels, width, height) else { print("failed: \(name)"); failed += 1; return }
        var header = file.subdata(in: 0..<148)
        header.withUnsafeMutableBytes {
            $0.storeBytes(of: 134, toByteOffset: 128, as: UInt32.self) // DXGI_FORMAT_ASTC_4X4_UNORM
            $0.storeBytes(of: 1, toByteOffset: 28, as: UInt32.self)    // the game reads the first level only
        }
        // Compare what the GPU samples before and after.
        let after = decode(Data(blocks), .astc_4x4_ldr, width, height)
        var error = 0.0
        for i in 0..<pixels.count { let d = Double(pixels[i]) - Double(after[i]); error += d * d }
        let psnr = error == 0 ? 99 : 10 * log10(255 * 255 * Double(pixels.count) / error)
        if psnr < minimumQuality {
            header.withUnsafeMutableBytes { $0.storeBytes(of: 28, toByteOffset: 128, as: UInt32.self) } // R8G8B8A8_UNORM
            try (header + pixels).write(to: to)
            plain += 1
            return
        }
        try (header + blocks).write(to: to)
        sum += psnr
        if psnr < worst.0 { worst = (psnr, name) }
        converted += 1
    }
}
print(String(format: "%d to ASTC, %d uncompressed, %d copied, %d failed; ASTC mean %.1f dB, worst %.1f dB (%@)",
             converted, plain, copied, failed, sum / Double(max(converted, 1)), worst.0, worst.1))
exit(failed == 0 ? 0 : 1)
