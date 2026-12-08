import Foundation
import CoreGraphics

final class CredentialMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String? = "fixture-a"
    private var blocked = false
    func read() -> String? { lock.lock(); defer { lock.unlock() }; return value }
    func write(_ text: String?) -> Bool { lock.lock(); defer { lock.unlock() }; guard !blocked else { return false }; value = text; return true }
    func fail() { lock.lock(); defer { lock.unlock() }; blocked = true }
}

@main enum InputChecks {
    static func main() throws {
        precondition(CommandLine.arguments.count == 2, "Explicit writable fixture directory required")
        let fixtureRoot = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        for value in [Int.min, -1, 0, 1, 511, 512, 527, 528, 1536, Int.max] {
            let size = ReferenceSize.snap(value)
            precondition(ReferenceSize.isValidSide(size))
        }
        precondition(ReferenceSize.snap(Int.max) == 1536 && ReferenceSize.snap(Int.min) == 512)
        for (w,h) in [(Int.max,1), (1,Int.max), (Int.max,Int.max)] {
            let size = ReferenceSize.snapped(width:w,height:h)!
            precondition((512...1536).contains(size.width) && (512...1536).contains(size.height))
        }
        let invalidTrigger = "[trigger:" + String(repeating:"9",count:200) + "]"
        precondition(TriggerPlaceholder.resolve(in:invalidTrigger,triggers:["first"]) == invalidTrigger)
        precondition(TriggerPlaceholder.resolve(in:"[trigger] [trigger:2] [trigger:0]",triggers:["one","two"]) == "one two [trigger:0]")

        var order = OrderedImportQueue<String>()
        let tickets = (0..<4).map { _ in order.reserve(existingCount:0,limit:4)! }
        precondition(order.reserve(existingCount:0,limit:4) == nil)
        precondition(order.complete(tickets[3],value:"four").isEmpty)
        precondition(order.complete(tickets[1],value:"two").isEmpty)
        precondition(order.complete(tickets[0],value:"one") == ["one","two"])
        precondition(order.complete(tickets[2],value:nil) == ["four"])
        let old = order.reserve(existingCount:0,limit:4)!
        order.reset()
        let fresh = order.reserve(existingCount:0,limit:4)!
        precondition(order.complete(old,value:"stale").isEmpty)
        precondition(order.complete(fresh,value:"new") == ["new"])
        precondition(order.complete(fresh,value:"duplicate").isEmpty)

        let gate = AppOperationGate()
        let producer = try gate.beginOperation()
        precondition((try? gate.beginMaintenance()) == nil)
        producer.finish(); producer.finish()
        let maintenance = try gate.beginMaintenance()
        precondition(gate.isInMaintenance && (try? gate.beginOperation()) == nil && (try? gate.beginMaintenance()) == nil)
        maintenance.finish()
        try gate.beginOperation().finish()
        let memory = CredentialMemory()
        let resolver = HFCredentialResolver(environmentToken:nil, read:memory.read, write:{ memory.write($0) }, erase:{ memory.write(nil) })
        precondition(resolver.current == "fixture-a")
        precondition(resolver.save("  fixture-b\n") && resolver.current == "fixture-b")
        precondition(resolver.save("  \n") && resolver.current == nil)
        precondition(resolver.save("fixture-c"))
        memory.fail()
        precondition(!resolver.save("") && resolver.current == "fixture-c")
        let external = HFCredentialResolver(environmentToken:"fixture-env",read:memory.read,write:{ memory.write($0) },erase:{ memory.write(nil) })
        precondition(external.current == "fixture-env" && external.effectiveInput("edited") == "fixture-env" && external.effectiveInput("") == "fixture-env")

        // Synthetic one-pixel PNG, independent of app fixtures.
        let png = Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aXn0AAAAASUVORK5CYII=")!
        for prompt in ["  leading and trailing \n\n", "caf\u{00C3}\u{00A9}", "café naïve £ÿ", "Synthetic e\u{301} decomposed", "Русский 雨 🌀\nsecond line", "comma, Steps: words\nCFG scale: inside prompt"] {
            let parameters = PNGMetadata.parameters(prompt:prompt,steps:4,guidance:1,seed:UInt64.max,width:512,height:512,model:"fixture",loras:[("fixture",0.12345678)],appVersion:"fixture",replayJSON:"{\"fixture\":true}")
            let encoded = PNGMetadata.embed(parameters:parameters,into:png)
            let text = PNGMetadata.parameters(from:encoded)!
            precondition(Data(text.utf8) == Data(parameters.utf8))
            let recipe = PNGMetadata.recipe(from:text)
            precondition(Data(recipe.prompt.utf8) == Data(prompt.utf8) && recipe.replayJSON == "{\"fixture\":true}")
            precondition(recipe.loras.first!.scale == Float(0.12345678))
            let replaced = PNGMetadata.embed(parameters:parameters,into:encoded)
            precondition(PNGMetadata.parameters(from:replaced) == parameters)
        }
        let context = CGContext(data:nil,width:1536,height:1024,bitsPerComponent:8,bytesPerRow:1536*4,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red:0.7,green:0.1,blue:0.2,alpha:1)); context.fill(CGRect(x:0,y:0,width:1536,height:1024))
        context.setFillColor(CGColor(red:0.1,green:0.8,blue:0.4,alpha:1)); context.fill(CGRect(x:40,y:80,width:333,height:777))
        let full = context.makeImage()!
        let bytes = try ImageSaver.pngData(full)
        let path = fixtureRoot.appendingPathComponent("typhoon-reference-"+UUID().uuidString+".png")
        defer { try? FileManager.default.removeItem(at:path) }
        try bytes.write(to:path)
        let fromFile = ReferenceImageLoader.load(path)!, fromData = ReferenceImageLoader.load(bytes)!
        precondition(fromFile.width == 1448 && fromData.width == 1448)
        let fileHash = try FileDigest.pixels(fromFile), dataHash = try FileDigest.pixels(fromData)
        let fullHash = try FileDigest.pixels(full)
        precondition(fileHash == dataHash && fileHash != fullHash)
        print("PASS reference identity: 1536px canvas PNG/file/data use identical1448px normalized pixels; full-size hash differs as expected")
        print("PASS audit inputs: extreme sizes, overflow trigger, reference ordering/reset, maintenance leases, credential replacement/deletion/failure/env, Latin-1/Unicode/replay PNG roundtrip")
    }
}
