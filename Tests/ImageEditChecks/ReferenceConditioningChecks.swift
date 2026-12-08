import Foundation
import CoreGraphics
import ImageIO
import MLX
import MLXNN
import MLXRandom

enum Flux2Debug { static func log(_ message: String) {} }
struct ReferencePreprocessor {
    // PRODUCTION_PREPROCESSORS
}

@main struct ReferenceConditioningChecks {
    static func require(_ value: Bool, _ message: String) {
        if !value { print("FAIL: " + message); exit(1) }
    }
    static func main() throws {
        try Device.withDefaultDevice(.cpu) {
            // Independent scalar convolution oracle: NHWC, stride 2, zero only
            // beyond the right/bottom. Asymmetric weights catch axis flips.
            let layer = Downsample2D(channels: 1, padding: 0)
            let weights: [Float] = [1,2,3,4,5,6,7,8,9]
            try layer.update(parameters: ModuleParameters.unflattened([
                "conv.weight": MLXArray(weights).reshaped([1,3,3,1]),
                "conv.bias": MLXArray.zeros([1])]), verify: .all)
            for (w,h) in [(48,64),(64,96),(36,64),(64,48),(64,64),(67,99)] {
                let input = (0..<(w*h)).map { Float(($0 * 13 + 7) % 251) }
                let output = layer(MLXArray(input).reshaped([1,h,w,1]))
                eval(output)
                require(output.shape == [1,h/2,w/2,1], "VAE downsample shape mismatch")
                let actual = output.asArray(Float.self)
                for y in 0..<(h/2) { for x in 0..<(w/2) {
                    var expected: Float = 0
                    for ky in 0..<3 { for kx in 0..<3 {
                        let sy=y*2+ky, sx=x*2+kx
                        if sy<h && sx<w { expected += input[sy*w+sx] * weights[ky*3+kx] }
                    } }
                    require(abs(actual[y*(w/2)+x]-expected)<0.01, "VAE downsample differs from bottom/right scalar oracle at \(w)x\(h) \(x),\(y)")
                } }
            }
            // Three real stages must sample original centres 7,15,..., rather
            // than 0,8,..., which would shift conditioning seven pixels top/left.
            var centre = [Float](repeating: 0, count: 9); centre[4] = 1
            try layer.update(parameters: ModuleParameters.unflattened([
                "conv.weight": MLXArray(centre).reshaped([1,3,3,1])]), verify: .noUnusedKeys)
            let values = (0..<(64*64)).map(Float.init)
            let result = layer(layer(layer(MLXArray(values).reshaped([1,64,64,1]))))
            eval(result)
            for (i,v) in result.asArray(Float.self).enumerated() {
                require(v == Float((i/8*8+7)*64+i%8*8+7), "Three-stage VAE alignment regression")
            }
            print("PASS: real MLX CPU VAE kernels match independent scalar oracle; three-stage centres align")

            // Exercise the exact production ImageIO import and engine pixel
            // preparation, including the no-resize branch and odd dimensions.
            for (w,h) in [(768,1024),(800,1200),(720,1280),(1024,768),(1024,1024),(913,1379),(1537,2049)] {
                var bytes = [UInt8](repeating: 255, count: w*h*4)
                for y in 0..<h { for x in 0..<w {
                    let p=(y*w+x)*4
                    bytes[p]=UInt8(30+(x*3+y*5)%190)
                    bytes[p+1]=UInt8(30+(x*7+y*3)%190)
                    bytes[p+2]=UInt8(30+(x*5+y*11)%190)
                } }
                let provider=CGDataProvider(data: Data(bytes) as CFData)!
                let image=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.last.rawValue),
                    provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
                let png=NSMutableData()
                let destination=CGImageDestinationCreateWithData(png,"public.png" as CFString,1,nil)!
                CGImageDestinationAddImage(destination,image,nil)
                require(CGImageDestinationFinalize(destination),"PNG fixture failed")
                let imported=ReferenceImageLoader.load(png as Data)!
                let scale=min(1,sqrt(Double(1024*1024)/Double(imported.width*imported.height)))
                let tw=max(32,Int(Double(imported.width)*scale)/32*32)
                let th=max(32,Int(Double(imported.height)*scale)/32*32)
                let tensor=ReferencePreprocessor().preprocessImageForVAE(imported,targetHeight:th,targetWidth:tw)
                eval(tensor)
                let pixels=tensor.asArray(Float.self)
                require(tensor.shape == [1,3,th,tw],"Conditioning shape mismatch")
                // Every outer row/column has spatial variation, not a filled bar.
                for d in 0..<8 {
                    for y in [d,th-1-d] {
                        let row=(0..<tw).map { pixels[y*tw+$0] }
                        require(row.max()!-row.min()! > 0.05,"Constant conditioning border row \(w)x\(h)")
                    }
                    for x in [d,tw-1-d] {
                        let column=(0..<th).map { pixels[$0*tw+x] }
                        require(column.max()!-column.min()! > 0.05,"Constant conditioning border column \(w)x\(h)")
                    }
                }
                print("PASS: border-free reference \(w)x\(h) -> \(tw)x\(th)")
            }
        }
    }
}
