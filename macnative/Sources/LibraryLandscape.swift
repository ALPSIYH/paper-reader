import SwiftUI

/// An ink landscape for the reading desk. The drawing stays on the trailing
/// edge. Its paper and all of the type respond to the active appearance.
struct LibraryLandscape: View {
    @Environment(\.colorScheme) private var scheme
    private func paint(_ day: Int, _ night: Int) -> Color {
        let rgb = scheme == .dark ? night : day
        return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    var body: some View {
        Canvas(opaque: true, rendersAsynchronously: false) { context, size in
            let w = size.width, h = size.height
            guard w > 0, h > 0 else { return }
            let paper = paint(0xF3F0E6, 0x293433)
            let sky = paint(0xD8E4DD, 0x354D4D)
            let sun = paint(0xDB9066, 0xDBAC7D)
            let ink = paint(0x20554D, 0x102623)
            let far = paint(0xA5C0B5, 0x557372)
            let mid = paint(0x739D91, 0x3C5B57)
            let lake = paint(0xC2D6CC, 0x3C5957)
            let near = paint(0x457D70, 0x213C39)
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(rect), with: .linearGradient(Gradient(colors: [sky, paper, lake]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
            let unit = min(w * 0.65, h * 1.65)
            let left = w - unit
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: left + x * unit, y: y * h) }
            var seed: UInt64 = 1087
            func noise() -> CGFloat {
                seed = seed &* 6364136223846793005 &+ 1
                return CGFloat(seed >> 40) / 16_777_216
            }
            let center = point(0.696, 0.264)
            let radius = min(h * 0.099, unit * 0.066)
            context.fill(Path(ellipseIn: CGRect(x: center.x-radius, y: center.y-radius, width: radius*2, height: radius*2)), with: .color(sun))
            // Wisps of mist, with a narrow highlight along the water.
            for i in 0..<18 {
                let p = point(0.4 + noise()*0.7, 0.23 + noise()*0.24)
                let line = CGRect(x: p.x - unit*0.095, y: p.y, width: unit * (noise()*0.19 + 0.05), height: i % 3 == 0 ? 1.4 : 0.55)
                context.fill(Path(ellipseIn: line), with: .color(paper.opacity(0.55)))
            }
            // Break up the silhouettes at a few spatial frequencies. Do not
            // regenerate randomly on redraw, or the ridges flicker on resize.
            func ridge(_ knots: [(CGFloat, CGFloat)], color: Color, roughness: CGFloat, forest: Bool = false) {
                var path = Path()
                path.move(to: point(knots[0].0, 1.01))
                var trees = Path()
                var k = 1
                for i in 0...340 {
                    let x = CGFloat(i)/340
                    while k < knots.count-1 && knots[k].0 < x { k += 1 }
                    let a = knots[k-1], b = knots[k]
                    let t = (x-a.0) / (b.0-a.0)
                    let y = a.1 + (b.1 - a.1)*t + (sin(x*64)*0.5 + sin(x*144)*0.3 + noise()-0.5) * roughness
                    let p = point(x,y)
                    path.addLine(to:p)
                    if forest && i%2 == 0 && x > 0.48 {
                        let tree = h * (0.014 + 0.070 * noise()) * min(1, (x - 0.48)*3)
                        trees.move(to: CGPoint(x:p.x-tree*0.23,y:p.y+2))
                        trees.addLine(to: CGPoint(x:p.x,y:p.y-tree))
                        trees.addLine(to: CGPoint(x:p.x+tree*0.22,y:p.y+2))
                        trees.closeSubpath()
                    }
                }
                path.addLine(to:point(1,1.01))
                path.closeSubpath()
                context.fill(path, with:.color(color))
                context.fill(trees, with:.color(color))
            }
            ridge([(0,0.68),(0.25,0.52),(0.37,0.57),(0.51,0.42),(0.56,0.45),(0.63,0.39),(0.72,0.48),(0.85,0.30),(0.90,0.32),(1,0.19)],color: far,roughness:0.025)
            ridge([(0,0.71),(0.32,0.55),(0.46,0.49),(0.56,0.57),(0.61,0.55),(0.7,0.60),(0.86,0.44),(0.95,0.40),(1,0.35)],color:mid,roughness:0.022)
            ridge([(0,0.61),(0.38,0.65),(0.5,0.61),(0.65,0.68),(0.76,0.6),(0.84,0.59),(1,0.45)],color:near,roughness:0.012)
            let water = CGRect(x: left, y: h*0.685, width:unit,height: h*0.32)
            context.fill(Path(water), with:.linearGradient(Gradient(colors: [paper, lake]),startPoint:point(0,0.68), endPoint:point(0,1)))
            for _ in 0..<96 {
                let p = point(noise(), 0.686+noise()*0.31)
                context.fill(Path(CGRect(x:p.x,y:p.y,width:unit*(0.02+noise()*0.10),height:0.5)),with:.color(near.opacity(0.28)))
            }
            ridge([(0,0.98),(0.38,0.99),(0.55,0.92),(0.72,0.81),(0.79,0.77),(0.88,0.68),(1,0.59)],color:ink,roughness:0.015,forest:true)
            // Light catching the far side of the cove.
            var waterLines = Path()
            for i in 0..<9 {
                waterLines.move(to:point(0.55 + noise()*0.06,0.70+CGFloat(i)*0.009))
                waterLines.addLine(to:point(0.62 + noise()*0.08,0.70+CGFloat(i)*0.009))
            }
            context.stroke(waterLines,with:.color(sun.opacity(0.72)),lineWidth:0.7)
            var birds = Path()
            for (x,y,r) in [(0.465,0.32,5.0),(0.521,0.264,6.3),(0.565,0.31,3.7)] {
                let p=point(x,y)
                birds.move(to:CGPoint(x:p.x-r,y:p.y-0.42*r))
                birds.addQuadCurve(to:p,control:CGPoint(x:p.x-r*0.4,y:p.y-r*0.5))
                birds.addQuadCurve(to:CGPoint(x:p.x+r,y:p.y-r*0.64),control:CGPoint(x:p.x+r*0.3,y:p.y-r*0.62))
            }
            context.stroke(birds,with:.color(paint(0x355D54,0xCFD9CA)),lineWidth:1.05)
            // At wide aspect ratios the painting is narrower than the cover.
            // Start fading at its actual edge, so no rectangular seam is visible.
            let fadeStart = min(0.73, max(0.52, left / w + 0.008))
            context.fill(Path(rect),with:.linearGradient(Gradient(stops: [
                .init(color:paper,location:0),.init(color:paper,location:0.28),
                .init(color:paper,location:fadeStart),
                .init(color:paper.opacity(0.84),location:max(0.61, fadeStart + 0.022)),
                .init(color:paper.opacity(0),location:max(0.78, fadeStart + 0.13))
            ]), startPoint: .zero, endPoint: CGPoint(x:w,y:0)))
        }
        .accessibilityHidden(true).allowsHitTesting(false)
    }
}
