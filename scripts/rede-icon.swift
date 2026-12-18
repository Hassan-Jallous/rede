import AppKit
import Foundation

func render(_ px: Int, _ file: String, kind: String) throws {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8,
                        bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: CGFloat(px)/1024, y: CGFloat(px)/1024)
    func rgb(_ n: Int, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(n>>16 & 255)/255, green: CGFloat(n>>8 & 255)/255, blue: CGFloat(n & 255)/255, alpha:a)
    }
    if kind != "mark" {
        let bounds = kind == "app" ? CGRect(x: 100, y: 102, width:824, height:824) : CGRect(x:0,y:0,width:1024,height:1024)
        let shape = CGPath(roundedRect:bounds,cornerWidth:bounds.width*0.24,cornerHeight:bounds.width*0.24,transform:nil)
        ctx.saveGState()
        if kind == "app" { ctx.setShadow(offset: CGSize(width:0,height:-12),blur:24,color:rgb(0x042f28,0.29)) }
        ctx.addPath(shape);ctx.setFillColor(rgb(0x044938));ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(shape);ctx.clip()
        ctx.drawLinearGradient(CGGradient(colorsSpace:space,colors:[rgb(0x24ae8c),rgb(0x05725f),rgb(0x003b36)] as CFArray,locations:[0,0.52,1])!,start:CGPoint(x:245,y:935),end:CGPoint(x:805,y:50),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
        ctx.setLineWidth(6)
        ctx.addPath(shape);ctx.setStrokeColor(rgb(0xffffff,0.28));ctx.strokePath()
    }
    ctx.translateBy(x:512,y:512)
    let scale:CGFloat = kind == "mark" ? 1.65 : kind == "logo" ? 1.22:1
    ctx.scaleBy(x:scale,y:scale)
    ctx.setStrokeColor(rgb(kind == "mark" ? 0 : 0xfff9e8))
    ctx.setLineWidth(71);ctx.setLineCap(.round);ctx.setLineJoin(.round)
    func bar(_ x:CGFloat, _ a:CGFloat, _ b:CGFloat) {
        ctx.move(to:CGPoint(x:x,y:a));ctx.addLine(to:CGPoint(x:x,y:b));ctx.strokePath()
    }
    bar(-252,-34,34);bar(-144,-128,131)
    ctx.move(to:CGPoint(x:-35,y:-206))
    ctx.addLine(to:CGPoint(x:-35,y:216));ctx.addLine(to:CGPoint(x:100,y:216))
    ctx.addCurve(to:CGPoint(x:98,y:-23),control1:CGPoint(x:284,y:216),control2:CGPoint(x:284,y:-23))
    ctx.addLine(to:CGPoint(x:75,y:-23));ctx.addLine(to:CGPoint(x:243,y:-206));ctx.strokePath()
    if kind != "mark" {
        ctx.setFillColor(rgb(0xffbc7b));ctx.fillEllipse(in:CGRect(x:41,y:-235,width:66,height:66))
    }
    try NSBitmapImageRep(cgImage:ctx.makeImage()!).representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:file))
}
for n in [16,32,128,256,512] {
    try render(n,"AppIcon.iconset/icon_\(n)x\(n).png",kind:"app")
    try render(n*2,"AppIcon.iconset/icon_\(n)x\(n)@2x.png",kind:"app")
}
try render(512,"voca-logo-512.png",kind:"logo")
try render(128,"voca-mark.png",kind:"mark")
