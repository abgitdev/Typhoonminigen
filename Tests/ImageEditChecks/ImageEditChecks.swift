import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
enum L10n { static func tr(_ s:String)->String{s} }
@main struct Checks {
    static func check(_ b:Bool,_ message:String) throws {if !b {throw NSError(domain:message,code:1)}}
    static func image(_ bytes:[UInt8],_ w:Int,_ h:Int,_ bpp:Int=32,_ row:Int?=nil,_ info:CGBitmapInfo=CGBitmapInfo(rawValue:CGImageAlphaInfo.last.rawValue),_ space:CGColorSpace=CGColorSpace(name:CGColorSpace.sRGB)!) -> CGImage {
        CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:bpp,bytesPerRow:row ?? w*(bpp/8),space:space,bitmapInfo:info,provider:CGDataProvider(data:Data(bytes) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
    }
    static func png(_ image:CGImage)throws->CGImage {
        let d=NSMutableData();let dst=CGImageDestinationCreateWithData(d,UTType.png.identifier as CFString,1,nil)!
        CGImageDestinationAddImage(dst,image,nil);try check(CGImageDestinationFinalize(dst),"PNG encode")
        return CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(d,nil)!,0,nil)!
    }
    static func main() {
        do {try run();print("PASS: raster formats, channel order, orientation, alpha, ICC, zero-mask exactness after PNG, instruction policies, brushes, chaining and rejection")}
        catch {print("FAIL \(error)");exit(1)}
    }
    static func run()throws {
        try photoImportChecks()
        try edgeChecks()
        try preparationChecks()
        try instructionCompositeChecks()
        try instructionVerificationChecks()
        try realRemovalVerificationChecks()
        try variantPolicyChecks()
        try edgeAwareMaskChecks()
        try objectSelectionChecks()
        try objectNamingChecks()
        let w=37,h=29
        var a=[UInt8](),b=[UInt8]()
        for y in 0..<h {for x in 0..<w {
            a += [UInt8(x*5),UInt8(y*7),UInt8((x+y)*3),255]
            b += [UInt8(255-x*5),UInt8(255-y*7),UInt8(255-(x+y)*3),255]
        }}
        let source=try ImageEditRaster(image(a,w,h)), replacement=image(b,w,h)
        var all=ImageEditMask(width:w,height:h);all.values=Array(repeating:255,count:w*h)
        try check(try source.composite(replacement,mask:all).pixels==b,"no orientation/channel inversion")
        var mask=ImageEditMask(width:w,height:h)
        for y in 4..<20 {for x in 5..<24 {mask.values[y*w+x]=x==5 ? 64:255}}
        let overlay = try ImageEditRaster(mask.displayImage())
        for i in mask.values.indices {
            try check(overlay.pixels[i * 4 + 3] == mask.values[i], "display mask alpha/coordinates differ from edit mask")
        }
        for space in [CGColorSpace(name:CGColorSpace.sRGB)!,CGColorSpace(name:CGColorSpace.displayP3)!] {
            var alpha=a
            for i in 0..<(w*h) {alpha[i*4+3]=UInt8((i*37)%256)}
            let original=try ImageEditRaster(try png(image(alpha,w,h,32,nil,CGBitmapInfo(rawValue:CGImageAlphaInfo.last.rawValue),space)))
            let result=try original.composite(replacement,mask:mask)
            let decoded=try ImageEditRaster(try png(try result.image()))
            try check(decoded.colorSpace.name==original.colorSpace.name,"ICC colour space")
            for i in 0..<(w*h) {
                if mask.values[i]==0 {try check(Array(decoded.pixels[i*4..<i*4+4])==Array(original.pixels[i*4..<i*4+4]),"outside exact RGBA after PNG")}
                try check(decoded.pixels[i*4+3]==original.pixels[i*4+3],"alpha unchanged")
            }
            let first=try original.composite(replacement,mask:mask)
            let next=try first.composite(replacement,mask:mask)
            for i in 0..<(w*h) where mask.values[i]==0 {try check(Array(next.pixels[i*4..<i*4+4])==Array(original.pixels[i*4..<i*4+4]),"two-step preservation")}
        }
        var rgb=[UInt8](repeating:77,count:(w*3+7)*h)
        for y in 0..<h {for x in 0..<w {for c in 0..<3 {rgb[y*(w*3+7)+x*3+c]=a[(y*w+x)*4+c]}}}
        try check(try ImageEditRaster(image(rgb,w,h,24,w*3+7,[])).pixels==a,"padded 24-bit RGB")
        var bgra=a
        for i in 0..<(w*h) {bgra[i*4]=a[i*4+2];bgra[i*4+2]=a[i*4]}
        try check(try ImageEditRaster(image(bgra,w,h,32,nil,[.byteOrder32Little,CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedFirst.rawValue)])).pixels==a,"little-endian BGRA")
        var brush=ImageEditMask(width:100,height:70)
        brush.paint(points:[CGPoint(x:0.1,y:0.15),CGPoint(x:0.3,y:0.2)],radius:0.05)
        try check(brush.values[10*100+10]>0 && brush.values[60*100+90]==0,"brush top-left coordinates")
        do {_=try source.composite(replacement,mask:ImageEditMask(width:w,height:h));throw NSError(domain:"empty accepted",code:1)} catch ImageEditError.emptyMask {}
        // Off-centre / edge crops must keep orientation and exact source pixels.
        let cw = 320, ch = 180
        var pattern = [UInt8](repeating: 255, count: cw * ch * 4)
        for y in 0..<ch { for x in 0..<cw {
            let i = (y * cw + x) * 4
            pattern[i] = UInt8(x % 256); pattern[i + 1] = UInt8(y); pattern[i + 2] = 73
            pattern[i + 3] = UInt8((x + y) % 256)
        } }
        let large = try ImageEditRaster(image(pattern, cw, ch))
        for center in [CGPoint(x:0.92,y:0.08), CGPoint(x:0.04,y:0.95), CGPoint(x:0.7,y:0.6)] {
            var selection = ImageEditMask(width:cw,height:ch)
            selection.paint(points:[center],radius:0.03)
            let crop = try ImageEditCrop(mask:selection)
            try check(crop.width < cw && crop.height < ch,"small edit still renders whole image")
            let local = try large.cropped(to:crop)
            for y in 0..<crop.height { for x in 0..<crop.width {
                let a = ((crop.y+y)*cw+crop.x+x)*4, b = (y*crop.width+x)*4
                try check(Array(local.pixels[b..<b+4]) == Array(pattern[a..<a+4]),"crop coordinates/alpha changed")
            } }
            let generated = image(Array(repeating:[UInt8(240),30,50,255],count:64*64).flatMap{$0},64,64)
            let result = try large.composite(generated,mask:selection,crop:crop)
            var changed = 0
            for i in selection.values.indices {
                if selection.values[i] == 0 {
                    try check(Array(result.pixels[i*4..<i*4+4]) == Array(pattern[i*4..<i*4+4]),"crop leaked outside mask")
                } else if result.pixels[i*4] != pattern[i*4] { changed += 1 }
                try check(result.pixels[i*4+3] == pattern[i*4+3],"crop changed alpha")
            }
            try check(changed > 10,"crop failed to change selected object")
        }
        var corners = ImageEditMask(width:cw,height:ch)
        corners.paint(points:[CGPoint(x:0,y:0)],radius:0.02)
        corners.paint(points:[CGPoint(x:1,y:1)],radius:0.02)
        let together = try ImageEditCrop(mask:corners)
        try check(together.width == cw && together.height == ch,"multiple areas lost from context")
    }
}
