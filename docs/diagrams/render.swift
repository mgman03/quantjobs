// Renders page 1 of a PDF to a transparent PNG: render.swift in.pdf out.png [scale]
// macOS ships PDFKit and no PDF-to-image tool, and this TeX install has no
// dvisvgm, so this is the converter.
import AppKit
import PDFKit

let args = CommandLine.arguments
guard args.count >= 3, let doc = PDFDocument(url: URL(fileURLWithPath: args[1])),
      let page = doc.page(at: 0) else { fatalError("usage: render.swift in.pdf out.png [scale]") }
let scale = args.count > 3 ? Double(args[3]) ?? 3 : 3
let box = page.bounds(for: .mediaBox)
let w = Int(box.width * scale), h = Int(box.height * scale)
let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
ctx.scaleBy(x: scale, y: scale)
page.draw(with: .mediaBox, to: ctx)
let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
print("\(args[2]) \(w)x\(h)")
