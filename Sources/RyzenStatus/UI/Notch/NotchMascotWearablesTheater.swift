// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics

/// The sixteen of the theater, traced with a few bold paths like the rest
/// of the wardrobe and placed by the figure's anatomy: almost everything is
/// held in the right hand, the magic hat sits on the head, the drama masks,
/// the opera glasses and the phantom's mask on the face, and the unicycle
/// under the feet. y grows downward, as everywhere in the wearables.
extension NotchMascotWearableShapes {
    private typealias Part = NotchMascotWearablePart

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    static func theaterParts(for accessory: NotchMascotAccessory, in f: NotchMascotWearableFrame) -> [NotchMascotWearablePart] {
        let w: CGFloat = f.width, cx: CGFloat = f.center, top: CGFloat = f.top
        let line: CGFloat = max(0.8, f.size * 0.045)
        let right = f.rightHand
        let s: CGFloat = f.prop
        let ink = rgb(0x16161C)

        func p(_ origin: CGPoint, _ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + dx * s, y: origin.y + dy * s)
        }
        func poly(_ points: [CGPoint]) -> CGPath {
            let path = CGMutablePath()
            guard let first = points.first else { return path }
            path.move(to: first)
            points.dropFirst().forEach { path.addLine(to: $0) }
            path.closeSubpath()
            return path
        }
        func stroke(_ a: CGPoint, _ b: CGPoint) -> CGPath {
            let path = CGMutablePath()
            path.move(to: a)
            path.addLine(to: b)
            return path
        }
        func ellipse(_ center: CGPoint, _ rx: CGFloat, _ ry: CGFloat) -> CGPath {
            CGPath(ellipseIn: CGRect(x: center.x - rx, y: center.y - ry, width: rx * 2, height: ry * 2), transform: nil)
        }
        func circle(_ center: CGPoint, _ r: CGFloat) -> CGPath { ellipse(center, r, r) }
        /// An ellipse traced the other way round, so that added to a mask
        /// outline it cuts a hole through its fill.
        func hole(_ center: CGPoint, _ rx: CGFloat, _ ry: CGFloat) -> CGPath {
            var mirror = CGAffineTransform(translationX: center.x, y: 0).scaledBy(x: -1, y: 1).translatedBy(x: -center.x, y: 0)
            return ellipse(center, rx, ry).copy(using: &mirror) ?? ellipse(center, rx, ry)
        }
        /// A thin bar from `a` to `b`, `thickness` wide.
        func bar(_ a: CGPoint, _ b: CGPoint, _ thickness: CGFloat) -> CGPath {
            let dx = b.x - a.x, dy = b.y - a.y
            let length = max(0.001, hypot(dx, dy))
            let nx = -dy / length * thickness / 2, ny = dx / length * thickness / 2
            return poly([CGPoint(x: a.x + nx, y: a.y + ny), CGPoint(x: b.x + nx, y: b.y + ny),
                         CGPoint(x: b.x - nx, y: b.y - ny), CGPoint(x: a.x - nx, y: a.y - ny)])
        }
        func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
            CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        /// `path` turned by `angle` round `pivot`.
        func turned(_ path: CGPath, _ pivot: CGPoint, _ angle: CGFloat) -> CGPath {
            var turn = CGAffineTransform(translationX: pivot.x, y: pivot.y).rotated(by: angle).translatedBy(x: -pivot.x, y: -pivot.y)
            return path.copy(using: &turn) ?? path
        }
        /// A star of `points` points and radius `r` at `c`, its inner
        /// corners at `inner` of the radius.
        func star(_ c: CGPoint, _ r: CGFloat, _ points: Int, inner: CGFloat = 0.45) -> CGPath {
            var corners: [CGPoint] = []
            for index in 0..<(points * 2) {
                let angle = CGFloat(index) / CGFloat(points * 2) * 2 * .pi - .pi / 2
                let radius: CGFloat = index.isMultiple(of: 2) ? r : r * inner
                corners.append(CGPoint(x: c.x + cos(angle) * radius, y: c.y + sin(angle) * radius))
            }
            return poly(corners)
        }
        /// A pointed leaf reaching `r` either side of `c`, lying at `angle`.
        func leaf(_ c: CGPoint, _ r: CGFloat, _ angle: CGFloat) -> CGPath {
            let dx = cos(angle) * r, dy = sin(angle) * r
            let a = CGPoint(x: c.x - dx, y: c.y - dy), b = CGPoint(x: c.x + dx, y: c.y + dy)
            let path = CGMutablePath()
            path.move(to: a)
            path.addQuadCurve(to: b, control: CGPoint(x: c.x - dy * 0.8, y: c.y + dx * 0.8))
            path.addQuadCurve(to: a, control: CGPoint(x: c.x + dy * 0.8, y: c.y - dx * 0.8))
            path.closeSubpath()
            return path
        }
        /// A quaver whose head sits at `c`: the head, its stem and the flag.
        func note(_ c: CGPoint) -> CGPath {
            let path = CGMutablePath()
            path.addPath(ellipse(c, 0.055 * s, 0.04 * s))
            path.addPath(poly([p(c, 0.035, -0.01), p(c, 0.06, -0.01), p(c, 0.06, -0.2), p(c, 0.035, -0.2)]))
            path.addPath(poly([p(c, 0.06, -0.2), p(c, 0.14, -0.12), p(c, 0.13, -0.09), p(c, 0.06, -0.14)]))
            return path
        }
        /// Slanted black stripes across a white strip, as on a clapperboard.
        func stripes(_ r: CGRect, count: Int) -> CGPath {
            let path = CGMutablePath()
            let step = r.width / CGFloat(count)
            let slant = min(r.height * 0.5, step * 0.6)
            for k in stride(from: 0, to: count, by: 2) {
                let x0 = r.minX + CGFloat(k) * step
                path.addPath(poly([CGPoint(x: x0 + slant, y: r.minY), CGPoint(x: min(r.maxX, x0 + step + slant), y: r.minY),
                                   CGPoint(x: x0 + step, y: r.maxY), CGPoint(x: x0, y: r.maxY)]))
            }
            return path
        }
        /// A theater mask's outline round `c`, the middle of its eye line,
        /// `half` wide either side, its brow and chin set by `r`.
        func maskOutline(_ c: CGPoint, _ half: CGFloat, _ r: CGFloat) -> CGMutablePath {
            let path = CGMutablePath()
            let crown = CGPoint(x: c.x, y: c.y - r * 1.15)
            path.move(to: crown)
            path.addQuadCurve(to: CGPoint(x: c.x + half, y: c.y + r * 0.1), control: CGPoint(x: c.x + half + r * 0.05, y: c.y - r * 1.15))
            path.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r * 2), control: CGPoint(x: c.x + half - r * 0.15, y: c.y + r * 1.9))
            path.addQuadCurve(to: CGPoint(x: c.x - half, y: c.y + r * 0.1), control: CGPoint(x: c.x - half + r * 0.15, y: c.y + r * 1.9))
            path.addQuadCurve(to: crown, control: CGPoint(x: c.x - half - r * 0.05, y: c.y - r * 1.15))
            path.closeSubpath()
            return path
        }

        switch accessory {
        case .spotlight:
            // A black stage lamp on its yoke and handle, barn doors either
            // side of a warm lens, and a wide cone of light out in front.
            let body = CGRect(x: right.x - 0.2 * s, y: right.y - 0.42 * s, width: 0.38 * s, height: 0.22 * s)
            let lens = CGPoint(x: body.maxX, y: body.midY)
            let reach: CGFloat = 0.72
            let beam = poly([p(lens, 0, -0.09), p(lens, reach, -0.34), p(lens, reach, 0.34), p(lens, 0, 0.09)])
            let yoke = CGMutablePath()
            yoke.move(to: CGPoint(x: body.minX - 0.04 * s, y: body.midY))
            yoke.addLine(to: CGPoint(x: body.minX - 0.04 * s, y: body.maxY + 0.1 * s))
            yoke.addLine(to: CGPoint(x: body.maxX + 0.04 * s, y: body.maxY + 0.1 * s))
            yoke.addLine(to: CGPoint(x: body.maxX + 0.04 * s, y: body.midY))
            let topDoor = CGPoint(x: body.maxX, y: body.minY), bottomDoor = CGPoint(x: body.maxX, y: body.maxY)
            let doors = CGMutablePath()
            doors.addPath(poly([p(topDoor, -0.02, 0), p(topDoor, 0.13, -0.08), p(topDoor, 0.15, -0.03), p(topDoor, 0.02, 0.03)]))
            doors.addPath(poly([p(bottomDoor, -0.02, 0), p(bottomDoor, 0.13, 0.08), p(bottomDoor, 0.15, 0.03), p(bottomDoor, 0.02, -0.03)]))
            let vents = CGMutablePath()
            for dx in [0.08, 0.13] as [CGFloat] {
                vents.addPath(stroke(CGPoint(x: body.minX + dx * s, y: body.minY + 0.05 * s), CGPoint(x: body.minX + dx * s, y: body.maxY - 0.05 * s)))
            }
            return [Part(path: beam, fill: rgba(0xFFE680, 0.6)),
                    Part(path: ellipse(p(lens, reach, 0), 0.07 * s, 0.34 * s), fill: rgba(0xFFF3B0, 0.7)),
                    Part(path: star(p(lens, 0.42, -0.06), 0.06 * s, 4, inner: 0.3), fill: rgb(0xFFF3B0)),
                    Part(path: bar(p(right, 0, 0.14), CGPoint(x: right.x, y: body.maxY + 0.1 * s), 0.08 * s), fill: rgb(0x4A4A55), stroke: ink,
                         lineWidth: line * 0.3),
                    Part(path: yoke, fill: nil, stroke: ink, lineWidth: max(1, s * 0.07)),
                    Part(path: yoke, fill: nil, stroke: rgb(0x6E7585), lineWidth: max(0.6, s * 0.04)),
                    Part(path: ellipse(CGPoint(x: body.minX, y: body.midY), 0.04 * s, 0.11 * s), fill: rgb(0x2B2B33), stroke: ink,
                         lineWidth: line * 0.3),
                    Part(path: rounded(body, 0.04 * s), fill: rgb(0x2B2B33), stroke: ink, lineWidth: line * 0.45),
                    Part(path: vents, fill: nil, stroke: rgb(0x6E7585), lineWidth: max(0.4, line * 0.3)),
                    Part(path: doors, fill: rgb(0x3A3A46), stroke: ink, lineWidth: line * 0.25),
                    Part(path: ellipse(lens, 0.045 * s, 0.11 * s), fill: rgb(0xFFF3B0), stroke: ink, lineWidth: line * 0.3),
                    Part(path: circle(p(lens, -0.01, -0.04), 0.018 * s), fill: rgb(0xFFFFFF))]

        case .clapperboard:
            // A black slate with chalk lines, a striped bar along its top
            // and the striped clapper stick flung open on its hinge.
            let board = CGRect(x: right.x - 0.22 * s, y: right.y - 0.42 * s, width: 0.46 * s, height: 0.34 * s)
            let band = CGRect(x: board.minX, y: board.minY - 0.08 * s, width: board.width, height: 0.08 * s)
            let hinge = CGPoint(x: band.minX, y: band.minY)
            let stick = CGRect(x: hinge.x, y: hinge.y - 0.08 * s, width: board.width, height: 0.08 * s)
            let lift: CGFloat = -0.42
            let chalk = CGMutablePath()
            for dy in [0.1, 0.18, 0.26] as [CGFloat] {
                chalk.addPath(stroke(CGPoint(x: board.minX + 0.04 * s, y: board.minY + dy * s), CGPoint(x: board.maxX - 0.04 * s, y: board.minY + dy * s)))
            }
            chalk.addPath(stroke(CGPoint(x: board.midX, y: board.minY + 0.18 * s), CGPoint(x: board.midX, y: board.maxY - 0.04 * s)))
            return [Part(path: turned(CGPath(rect: stick, transform: nil), hinge, lift), fill: rgb(0xF5F5F5), stroke: ink, lineWidth: line * 0.35),
                    Part(path: turned(stripes(stick, count: 6), hinge, lift), fill: rgb(0x26262E)),
                    Part(path: rounded(board, 0.02 * s), fill: rgb(0x26262E), stroke: ink, lineWidth: line * 0.45),
                    Part(path: chalk, fill: nil, stroke: rgba(0xFFFFFF, 0.8), lineWidth: max(0.4, line * 0.3)),
                    Part(path: CGPath(rect: band, transform: nil), fill: rgb(0xF5F5F5), stroke: ink, lineWidth: line * 0.35),
                    Part(path: stripes(band, count: 6), fill: rgb(0x26262E)),
                    Part(path: circle(hinge, 0.03 * s), fill: rgb(0xC0C4CC), stroke: ink, lineWidth: line * 0.25)]

        case .dramaMasks:
            // The two masks of the stage: the golden comedy mask over the
            // face, its eye holes on the eyes and a wide grin, tied on with a
            // purple ribbon, and the blue tragedy mask peeking out behind it
            // with its frown and a tear.
            let gap = abs(f.rightEye.x - f.leftEye.x)
            let r: CGFloat = max(gap * 0.42, f.size * 0.065)
            let eyeY = (f.leftEye.y + f.rightEye.y) / 2
            let midX = (f.leftEye.x + f.rightEye.x) / 2
            let lo = min(f.leftEye.x, f.rightEye.x), hi = max(f.leftEye.x, f.rightEye.x)
            let comedy = maskOutline(CGPoint(x: midX, y: eyeY), (hi - lo) / 2 + r, r)
            for eye in [f.leftEye, f.rightEye] { comedy.addPath(hole(eye, r * 0.5, r * 0.42)) }
            let grin = CGMutablePath()
            grin.move(to: CGPoint(x: midX - r * 0.7, y: eyeY + r * 0.95))
            grin.addQuadCurve(to: CGPoint(x: midX + r * 0.7, y: eyeY + r * 0.95), control: CGPoint(x: midX, y: eyeY + r * 1.95))
            grin.addQuadCurve(to: CGPoint(x: midX - r * 0.7, y: eyeY + r * 0.95), control: CGPoint(x: midX, y: eyeY + r * 1.35))
            grin.closeSubpath()
            let brows = CGMutablePath()
            for eye in [f.leftEye, f.rightEye] {
                brows.move(to: CGPoint(x: eye.x - r * 0.45, y: eye.y - r * 0.6))
                brows.addQuadCurve(to: CGPoint(x: eye.x + r * 0.45, y: eye.y - r * 0.6), control: CGPoint(x: eye.x, y: eye.y - r * 0.95))
            }
            let cheeks = CGMutablePath()
            cheeks.addPath(circle(CGPoint(x: lo - r * 0.3, y: eyeY + r * 0.85), r * 0.2))
            cheeks.addPath(circle(CGPoint(x: hi + r * 0.3, y: eyeY + r * 0.85), r * 0.2))
            let straps = CGMutablePath()
            straps.addPath(stroke(CGPoint(x: f.outline.minX + w * 0.02, y: eyeY - r * 0.1), CGPoint(x: lo - r * 0.9, y: eyeY - r * 0.1)))
            straps.addPath(stroke(CGPoint(x: hi + r * 0.9, y: eyeY - r * 0.1), CGPoint(x: f.outline.maxX - w * 0.02, y: eyeY - r * 0.1)))
            // The tragedy mask, drawn round the origin and then set at a tilt
            // up behind the comedy mask's right side.
            let t: CGFloat = r * 0.62
            let tilt = CGAffineTransform(translationX: hi + r * 1.2, y: eyeY - r * 0.95).rotated(by: 0.35)
            func tilted(_ path: CGPath) -> CGPath {
                var turn = tilt
                return path.copy(using: &turn) ?? path
            }
            let tragedy = maskOutline(.zero, t * 1.9, t)
            let sadEyes = CGMutablePath()
            for side in [-1, 1] as [CGFloat] {
                sadEyes.addPath(poly([CGPoint(x: side * t * 0.35, y: -t * 0.2), CGPoint(x: side * t * 1.25, y: t * 0.15),
                                      CGPoint(x: side * t * 0.45, y: t * 0.3)]))
            }
            let frown = CGMutablePath()
            frown.move(to: CGPoint(x: -t * 0.6, y: t * 1.35))
            frown.addQuadCurve(to: CGPoint(x: t * 0.6, y: t * 1.35), control: CGPoint(x: 0, y: t * 0.55))
            frown.addQuadCurve(to: CGPoint(x: -t * 0.6, y: t * 1.35), control: CGPoint(x: 0, y: t * 0.95))
            frown.closeSubpath()
            let tear = ellipse(CGPoint(x: -t * 0.8, y: t * 0.75), t * 0.14, t * 0.22)
            return [Part(path: straps, fill: nil, stroke: rgb(0x7B2CBF), lineWidth: line * 0.7),
                    Part(path: tilted(tragedy), fill: rgb(0x8EA4C8), stroke: ink, lineWidth: line * 0.4),
                    Part(path: tilted(sadEyes), fill: ink),
                    Part(path: tilted(frown), fill: rgb(0x2B2B44)),
                    Part(path: tilted(tear), fill: rgb(0x4CC9F0), stroke: ink, lineWidth: line * 0.15),
                    Part(path: comedy, fill: rgb(0xF2C14E), stroke: ink, lineWidth: line * 0.45),
                    Part(path: cheeks, fill: rgba(0xFF8FB1, 0.6)),
                    Part(path: brows, fill: nil, stroke: rgb(0xB8862A), lineWidth: max(0.5, line * 0.35)),
                    Part(path: grin, fill: rgb(0x5A1E1E), stroke: ink, lineWidth: line * 0.25)]

        case .tomato:
            // A ripe red tomato with a green star of a calyx and its stem,
            // two soft creases and a shine.
            let c = p(right, 0.06, -0.24)
            let creases = CGMutablePath()
            for side in [-1, 1] as [CGFloat] {
                creases.move(to: p(c, side * 0.06, -0.15))
                creases.addQuadCurve(to: p(c, side * 0.13, 0.09), control: p(c, side * 0.16, -0.05))
            }
            return [Part(path: ellipse(c, 0.21 * s, 0.18 * s), fill: rgb(0xE63946), stroke: ink, lineWidth: line * 0.45),
                    Part(path: creases, fill: nil, stroke: rgb(0xB5172B), lineWidth: max(0.5, line * 0.35)),
                    Part(path: ellipse(p(c, -0.1, -0.06), 0.045 * s, 0.03 * s), fill: rgba(0xFFFFFF, 0.7)),
                    Part(path: bar(p(c, 0, -0.17), p(c, 0.03, -0.28), 0.035 * s), fill: rgb(0x2E7D32), stroke: ink, lineWidth: line * 0.2),
                    Part(path: star(p(c, 0, -0.17), 0.1 * s, 5, inner: 0.4), fill: rgb(0x43A047), stroke: ink, lineWidth: line * 0.25)]

        case .roseBouquet:
            // Three red roses in a cone of pink paper, two leaves showing
            // and a gold ribbon tied round the middle.
            let b = p(right, 0.04, 0.06)
            let wrap = poly([b, p(b, -0.24, -0.44), p(b, 0.28, -0.44)])
            let roses = CGMutablePath()
            let swirls = CGMutablePath()
            for (dx, dy) in [(-0.12, -0.52), (0.15, -0.53), (0.01, -0.63)] as [(CGFloat, CGFloat)] {
                let c = p(b, dx, dy)
                roses.addPath(circle(c, 0.1 * s))
                swirls.move(to: CGPoint(x: c.x + 0.05 * s, y: c.y))
                swirls.addArc(center: c, radius: 0.05 * s, startAngle: 0, endAngle: .pi * 1.5, clockwise: false)
            }
            let knot = p(b, 0.01, -0.16)
            let bow = CGMutablePath()
            for side in [-1, 1] as [CGFloat] {
                bow.addPath(poly([knot, p(knot, side * 0.1, -0.05), p(knot, side * 0.1, 0.05)]))
            }
            return [Part(path: leaf(p(b, -0.2, -0.47), 0.08 * s, -0.8), fill: rgb(0x43A047), stroke: ink, lineWidth: line * 0.2),
                    Part(path: leaf(p(b, 0.25, -0.48), 0.08 * s, 0.8), fill: rgb(0x43A047), stroke: ink, lineWidth: line * 0.2),
                    Part(path: roses, fill: rgb(0xD62839), stroke: ink, lineWidth: line * 0.35),
                    Part(path: swirls, fill: nil, stroke: rgb(0x8E1B2A), lineWidth: max(0.4, line * 0.3)),
                    Part(path: wrap, fill: rgb(0xF8C8DC), stroke: ink, lineWidth: line * 0.4),
                    Part(path: stroke(b, p(b, 0.06, -0.43)), fill: nil, stroke: rgb(0xE89AB8), lineWidth: max(0.4, line * 0.3)),
                    Part(path: bow, fill: rgb(0xFFD23F), stroke: ink, lineWidth: line * 0.2),
                    Part(path: circle(knot, 0.03 * s), fill: rgb(0xE0A800), stroke: ink, lineWidth: line * 0.2)]

        case .conductorBaton:
            // A slim white baton with a cork grip, raised mid-beat, its tip
            // swishing and two notes in the air.
            let tip = p(right, 0.5, -0.62)
            let swish = CGMutablePath()
            for k in [0.08, 0.15] as [CGFloat] {
                swish.move(to: p(tip, -k, -k * 0.6))
                swish.addQuadCurve(to: p(tip, k * 0.6, k), control: p(tip, k * 0.7, -k * 0.9))
            }
            return [Part(path: bar(p(right, -0.04, 0.05), tip, 0.04 * s), fill: rgb(0xFAFAFA), stroke: ink, lineWidth: line * 0.25),
                    Part(path: bar(p(right, -0.06, 0.08), p(right, 0.06, -0.08), 0.1 * s), fill: rgb(0xB07A45), stroke: ink, lineWidth: line * 0.3),
                    Part(path: circle(p(right, -0.06, 0.08), 0.055 * s), fill: rgb(0x8D5A2B), stroke: ink, lineWidth: line * 0.25),
                    Part(path: swish, fill: nil, stroke: rgba(0xFFF3B0, 0.9), lineWidth: max(0.5, line * 0.35)),
                    Part(path: note(p(right, 0.62, -0.26)), fill: rgb(0xFFD23F), stroke: ink, lineWidth: line * 0.2),
                    Part(path: note(p(right, 0.26, -0.72)), fill: rgb(0xFFD23F), stroke: ink, lineWidth: line * 0.2)]

        case .metronome:
            // A wooden pyramid metronome on the palm: a cream face with its
            // scale, the silver rod swung over with its gold weight.
            let base = p(right, 0.04, 0.04)
            let body = poly([p(base, -0.2, 0), p(base, 0.2, 0), p(base, 0.09, -0.58), p(base, -0.09, -0.58)])
            let face = poly([p(base, -0.12, -0.1), p(base, 0.12, -0.1), p(base, 0.055, -0.5), p(base, -0.055, -0.5)])
            let scale = CGMutablePath()
            for dy in [-0.22, -0.3, -0.38, -0.46] as [CGFloat] {
                scale.addPath(stroke(p(base, -0.03, dy), p(base, 0.03, dy)))
            }
            let pivot = p(base, 0, -0.14), end = p(base, 0.17, -0.62)
            let ticks = CGMutablePath()
            ticks.addPath(stroke(p(end, 0.06, -0.02), p(end, 0.12, -0.06)))
            ticks.addPath(stroke(p(end, 0.07, 0.06), p(end, 0.14, 0.05)))
            return [Part(path: body, fill: rgb(0x8D5A2B), stroke: ink, lineWidth: line * 0.45),
                    Part(path: face, fill: rgb(0xF3E3C3), stroke: ink, lineWidth: line * 0.25),
                    Part(path: scale, fill: nil, stroke: ink, lineWidth: max(0.4, line * 0.25)),
                    Part(path: rounded(CGRect(x: base.x - 0.23 * s, y: base.y - 0.04 * s, width: 0.46 * s, height: 0.07 * s), 0.02 * s),
                         fill: rgb(0x5C3B1E), stroke: ink, lineWidth: line * 0.3),
                    Part(path: rounded(CGRect(x: base.x - 0.1 * s, y: base.y - 0.62 * s, width: 0.2 * s, height: 0.05 * s), 0.02 * s),
                         fill: rgb(0x5C3B1E), stroke: ink, lineWidth: line * 0.25),
                    Part(path: bar(pivot, end, 0.03 * s), fill: rgb(0xC0C4CC), stroke: ink, lineWidth: line * 0.25),
                    Part(path: ellipse(p(base, 0.1, -0.42), 0.05 * s, 0.035 * s), fill: rgb(0xFFD23F), stroke: ink, lineWidth: line * 0.25),
                    Part(path: circle(pivot, 0.025 * s), fill: rgb(0x6E7585)),
                    Part(path: ticks, fill: nil, stroke: rgba(0xFFFFFF, 0.8), lineWidth: max(0.4, line * 0.3))]

        case .marionette:
            // A wooden cross of a control held up by its grip, four strings
            // running down to a little puppet in a red tunic and a yellow
            // cap, one arm up as it dances.
            let bar0 = p(right, 0, -0.44)
            let puppet = p(right, 0.42, 0.02)
            /// A point on the puppet, which is drawn a third larger than
            /// its control so it reads at the figure's size.
            func q(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint { p(puppet, dx * 1.35, dy * 1.35) }
            let head = q(0, -0.1)
            let strings = CGMutablePath()
            strings.addPath(stroke(p(bar0, 0.42, 0), q(0, -0.165)))
            strings.addPath(stroke(p(bar0, 0.2, 0), q(-0.13, 0.12)))
            strings.addPath(stroke(p(bar0, 0.62, 0), q(0.13, -0.02)))
            strings.addPath(stroke(p(bar0, 0.42, -0.09), q(0.08, 0.29)))
            let arms = CGMutablePath()
            arms.addPath(bar(q(-0.05, 0.03), q(-0.13, 0.12), 0.045 * s))
            arms.addPath(bar(q(0.05, 0.03), q(0.13, -0.02), 0.045 * s))
            let legs = CGMutablePath()
            legs.addPath(bar(q(-0.03, 0.15), q(-0.07, 0.3), 0.05 * s))
            legs.addPath(bar(q(0.03, 0.15), q(0.08, 0.29), 0.05 * s))
            let eyes = CGMutablePath()
            eyes.addPath(circle(q(-0.025, -0.1), 0.016 * s))
            eyes.addPath(circle(q(0.025, -0.1), 0.016 * s))
            let cap = poly([q(-0.07, -0.13), q(0.07, -0.13), q(0.02, -0.25)])
            let tunic = poly([q(-0.05, -0.01), q(0.05, -0.01), q(0.075, 0.16), q(-0.075, 0.16)])
            return [Part(path: bar(p(right, 0, 0.08), p(right, 0, -0.52), 0.06 * s), fill: rgb(0xB07A45), stroke: ink, lineWidth: line * 0.3),
                    Part(path: bar(p(bar0, -0.06, 0), p(bar0, 0.66, 0), 0.065 * s), fill: rgb(0xB07A45), stroke: ink, lineWidth: line * 0.3),
                    Part(path: bar(p(bar0, 0.42, -0.1), p(bar0, 0.42, 0.08), 0.06 * s), fill: rgb(0x9C6B3C), stroke: ink, lineWidth: line * 0.25),
                    Part(path: strings, fill: nil, stroke: rgba(0xFFFFFF, 0.75), lineWidth: max(0.3, line * 0.2)),
                    Part(path: legs, fill: rgb(0x3A86FF), stroke: ink, lineWidth: line * 0.25),
                    Part(path: arms, fill: rgb(0xFFE0BD), stroke: ink, lineWidth: line * 0.25),
                    Part(path: tunic, fill: rgb(0xE63946), stroke: ink, lineWidth: line * 0.3),
                    Part(path: circle(head, 0.085 * s), fill: rgb(0xFFE0BD), stroke: ink, lineWidth: line * 0.3),
                    Part(path: cap, fill: rgb(0xFFD23F), stroke: ink, lineWidth: line * 0.25),
                    Part(path: eyes, fill: ink)]

        case .magicHat:
            // A tall black top hat with a purple band, a white-tipped wand
            // tucked through it and two stars twinkling off the brim.
            let brim = CGRect(x: cx - w * 0.4, y: top - w * 0.02, width: w * 0.8, height: w * 0.1)
            let crownTop = top - w * 0.52
            let crown = poly([CGPoint(x: cx - w * 0.24, y: brim.minY + w * 0.02), CGPoint(x: cx + w * 0.24, y: brim.minY + w * 0.02),
                              CGPoint(x: cx + w * 0.27, y: crownTop), CGPoint(x: cx - w * 0.27, y: crownTop)])
            let band = CGRect(x: cx - w * 0.245, y: top - w * 0.15, width: w * 0.49, height: w * 0.08)
            let wandEnd = CGPoint(x: cx - w * 0.46, y: top - w * 0.38), wandFoot = CGPoint(x: cx + w * 0.02, y: top - w * 0.06)
            let wandTip = CGPoint(x: wandEnd.x + (wandFoot.x - wandEnd.x) * 0.2, y: wandEnd.y + (wandFoot.y - wandEnd.y) * 0.2)
            return [Part(path: crown, fill: rgb(0x26262E), stroke: ink, lineWidth: line * 0.5),
                    Part(path: stroke(CGPoint(x: cx - w * 0.18, y: crownTop + w * 0.08), CGPoint(x: cx - w * 0.17, y: band.minY - w * 0.04)),
                         fill: nil, stroke: rgba(0xFFFFFF, 0.3), lineWidth: max(0.5, line * 0.4)),
                    Part(path: ellipse(CGPoint(x: cx, y: crownTop), w * 0.27, w * 0.05), fill: rgb(0x3A3A46), stroke: ink, lineWidth: line * 0.35),
                    Part(path: bar(wandEnd, wandFoot, w * 0.055), fill: rgb(0x16161C), stroke: rgb(0xD8DCE4), lineWidth: line * 0.3),
                    Part(path: bar(wandEnd, wandTip, w * 0.055), fill: rgb(0xF7F4EE), stroke: ink, lineWidth: line * 0.2),
                    Part(path: CGPath(rect: band, transform: nil), fill: rgb(0x7B2CBF), stroke: ink, lineWidth: line * 0.25),
                    Part(path: rounded(brim, w * 0.05), fill: rgb(0x1E1E26), stroke: ink, lineWidth: line * 0.45),
                    Part(path: star(CGPoint(x: cx + w * 0.4, y: top - w * 0.4), w * 0.075, 5), fill: rgb(0xFFD23F), stroke: ink,
                         lineWidth: line * 0.2),
                    Part(path: star(CGPoint(x: wandEnd.x - w * 0.06, y: wandEnd.y - w * 0.08), w * 0.06, 4, inner: 0.3), fill: rgb(0xFFF3B0))]

        case .fogMachine:
            // A black fog machine carried by its handle, a red light on, and
            // a bank of grey fog rolling out of its nozzle.
            let box = CGRect(x: right.x - 0.2 * s, y: right.y - 0.3 * s, width: 0.38 * s, height: 0.24 * s)
            let handle = CGMutablePath()
            handle.move(to: CGPoint(x: box.minX + 0.07 * s, y: box.minY + 0.02 * s))
            handle.addQuadCurve(to: CGPoint(x: box.maxX - 0.07 * s, y: box.minY + 0.02 * s), control: CGPoint(x: box.midX, y: box.minY - 0.2 * s))
            let nozzle = CGRect(x: box.maxX - 0.02 * s, y: box.midY - 0.04 * s, width: 0.1 * s, height: 0.08 * s)
            let mouth = CGPoint(x: nozzle.maxX, y: nozzle.midY)
            let fog = CGMutablePath()
            for (dx, dy, r) in [(0.1, 0, 0.07), (0.22, -0.06, 0.1), (0.26, 0.07, 0.085), (0.4, -0.02, 0.12), (0.52, -0.12, 0.09)]
                as [(CGFloat, CGFloat, CGFloat)] {
                fog.addPath(circle(p(mouth, dx, dy), r * s))
            }
            let grille = CGMutablePath()
            for dx in [0.18, 0.24, 0.3] as [CGFloat] {
                grille.addPath(stroke(CGPoint(x: box.minX + dx * s, y: box.minY + 0.06 * s), CGPoint(x: box.minX + dx * s, y: box.maxY - 0.05 * s)))
            }
            return [Part(path: handle, fill: nil, stroke: ink, lineWidth: max(1, s * 0.07)),
                    Part(path: handle, fill: nil, stroke: rgb(0x4A4A55), lineWidth: max(0.6, s * 0.04)),
                    Part(path: fog, fill: rgba(0xDDE3EA, 0.9), stroke: ink, lineWidth: line * 0.25),
                    Part(path: fog, fill: rgba(0xDDE3EA, 0.9)),
                    Part(path: CGPath(rect: nozzle, transform: nil), fill: rgb(0x8E949E), stroke: ink, lineWidth: line * 0.25),
                    Part(path: rounded(box, 0.04 * s), fill: rgb(0x2B2B33), stroke: ink, lineWidth: line * 0.45),
                    Part(path: grille, fill: nil, stroke: rgb(0x6E7585), lineWidth: max(0.4, line * 0.3)),
                    Part(path: CGPath(rect: CGRect(x: box.minX + 0.04 * s, y: box.maxY - 0.07 * s, width: 0.09 * s, height: 0.03 * s), transform: nil),
                         fill: rgb(0xFFD23F)),
                    Part(path: circle(CGPoint(x: box.minX + 0.08 * s, y: box.minY + 0.07 * s), 0.028 * s), fill: rgb(0xFF3B30), stroke: ink,
                         lineWidth: line * 0.2)]

        case .thunderSheet:
            // A big sheet of tin hung on two cords from a hook, rippling as
            // it is shaken by the wooden handle at its bottom corner, with a
            // bolt of lightning beside it.
            let sheet = CGRect(x: right.x + 0.02 * s, y: right.y - 0.78 * s, width: 0.42 * s, height: 0.62 * s)
            let tin = CGMutablePath()
            tin.move(to: CGPoint(x: sheet.minX, y: sheet.minY))
            tin.addLine(to: CGPoint(x: sheet.maxX, y: sheet.minY))
            tin.addQuadCurve(to: CGPoint(x: sheet.maxX, y: sheet.midY), control: CGPoint(x: sheet.maxX + 0.05 * s, y: sheet.minY + sheet.height * 0.25))
            tin.addQuadCurve(to: CGPoint(x: sheet.maxX, y: sheet.maxY), control: CGPoint(x: sheet.maxX - 0.05 * s, y: sheet.minY + sheet.height * 0.75))
            tin.addLine(to: CGPoint(x: sheet.minX, y: sheet.maxY))
            tin.addQuadCurve(to: CGPoint(x: sheet.minX, y: sheet.midY), control: CGPoint(x: sheet.minX - 0.05 * s, y: sheet.minY + sheet.height * 0.75))
            tin.addQuadCurve(to: CGPoint(x: sheet.minX, y: sheet.minY), control: CGPoint(x: sheet.minX + 0.05 * s, y: sheet.minY + sheet.height * 0.25))
            tin.closeSubpath()
            let ripples = CGMutablePath()
            for dx in [0.12, 0.22, 0.32] as [CGFloat] {
                let x = sheet.minX + dx * s
                ripples.move(to: CGPoint(x: x, y: sheet.minY + 0.06 * s))
                ripples.addQuadCurve(to: CGPoint(x: x, y: sheet.midY), control: CGPoint(x: x + 0.04 * s, y: sheet.minY + sheet.height * 0.27))
                ripples.addQuadCurve(to: CGPoint(x: x, y: sheet.maxY - 0.06 * s), control: CGPoint(x: x - 0.04 * s, y: sheet.minY + sheet.height * 0.73))
            }
            let hook = CGPoint(x: sheet.midX, y: sheet.minY - 0.2 * s)
            let cords = CGMutablePath()
            cords.addPath(stroke(hook, CGPoint(x: sheet.minX + 0.03 * s, y: sheet.minY)))
            cords.addPath(stroke(hook, CGPoint(x: sheet.maxX - 0.03 * s, y: sheet.minY)))
            let b0 = p(right, 0.56, -0.74)
            let bolt = poly([b0, p(b0, 0.1, 0), p(b0, 0.04, 0.12), p(b0, 0.11, 0.12), p(b0, -0.02, 0.32), p(b0, 0.02, 0.17), p(b0, -0.04, 0.17)])
            return [Part(path: cords, fill: nil, stroke: rgba(0xFFFFFF, 0.75), lineWidth: max(0.4, line * 0.25)),
                    Part(path: circle(hook, 0.03 * s), fill: rgb(0x9AA0A6), stroke: ink, lineWidth: line * 0.2),
                    Part(path: tin, fill: rgb(0xC0C4CC), stroke: ink, lineWidth: line * 0.45),
                    Part(path: ripples, fill: nil, stroke: rgb(0x8E949E), lineWidth: max(0.5, line * 0.35)),
                    Part(path: stroke(CGPoint(x: sheet.minX + 0.05 * s, y: sheet.minY + 0.08 * s), CGPoint(x: sheet.minX + 0.08 * s, y: sheet.minY + 0.22 * s)),
                         fill: nil, stroke: rgba(0xFFFFFF, 0.8), lineWidth: max(0.5, line * 0.4)),
                    Part(path: bar(p(right, 0, 0.1), CGPoint(x: sheet.minX + 0.04 * s, y: sheet.maxY - 0.02 * s), 0.07 * s), fill: rgb(0x9C6B3C),
                         stroke: ink, lineWidth: line * 0.3),
                    Part(path: bolt, fill: rgb(0xFFD23F), stroke: ink, lineWidth: line * 0.25)]

        case .castanets:
            // A pair of dark wooden castanets held open like a shell, a red
            // cord looped round their hinge and a click in the air.
            let hinge = p(right, -0.02, -0.18)
            let shell = ellipse(CGPoint(x: hinge.x + 0.19 * s, y: hinge.y), 0.19 * s, 0.135 * s)
            let hollow = ellipse(CGPoint(x: hinge.x + 0.2 * s, y: hinge.y - 0.01 * s), 0.125 * s, 0.075 * s)
            let clicks = CGMutablePath()
            let mouth = p(hinge, 0.42, -0.18)
            for (dx, dy) in [(0.04, -0.08), (0.08, 0.0), (0.04, 0.08)] as [(CGFloat, CGFloat)] {
                clicks.addPath(stroke(p(mouth, dx * 0.5, dy * 0.5), p(mouth, dx * 1.6, dy * 1.6)))
            }
            return [Part(path: turned(shell, hinge, 0.2), fill: rgb(0x7B3F1E), stroke: ink, lineWidth: line * 0.4),
                    Part(path: turned(hollow, hinge, 0.2), fill: rgb(0x4A2412)),
                    Part(path: turned(shell, hinge, -0.6), fill: rgb(0x9A5530), stroke: ink, lineWidth: line * 0.4),
                    Part(path: turned(ellipse(CGPoint(x: hinge.x + 0.13 * s, y: hinge.y - 0.05 * s), 0.06 * s, 0.025 * s), hinge, -0.6),
                         fill: rgba(0xFFFFFF, 0.45)),
                    Part(path: circle(p(hinge, -0.01, 0), 0.04 * s), fill: nil, stroke: ink, lineWidth: max(0.8, s * 0.04)),
                    Part(path: circle(p(hinge, -0.01, 0), 0.04 * s), fill: nil, stroke: rgb(0xE63946), lineWidth: max(0.5, s * 0.022)),
                    Part(path: clicks, fill: nil, stroke: rgb(0xFFD23F), lineWidth: max(0.5, line * 0.35))]

        case .operaGlasses:
            // Gold opera glasses up to the eyes: two short barrels with
            // blue glass, a focus wheel on the bridge and a pearly handle
            // held down at the side.
            let gap = abs(f.rightEye.x - f.leftEye.x)
            let r: CGFloat = max(f.size * 0.06, gap * 0.4)
            let eyeY = (f.leftEye.y + f.rightEye.y) / 2
            let midX = (f.leftEye.x + f.rightEye.x) / 2
            let hi = max(f.leftEye.x, f.rightEye.x)
            let bridgeWidth = max(r * 0.4, gap - r * 1.6)
            let bridge = rounded(CGRect(x: midX - bridgeWidth / 2, y: eyeY - r * 0.28, width: bridgeWidth, height: r * 0.56), r * 0.12)
            let grip = CGPoint(x: hi + r * 0.75, y: eyeY + r * 0.7), handleEnd = CGPoint(x: hi + r * 1.6, y: eyeY + r * 2.7)
            var parts = [Part(path: bar(grip, handleEnd, r * 0.34), fill: rgb(0xF3E9DC), stroke: ink, lineWidth: line * 0.3),
                         Part(path: circle(handleEnd, r * 0.2), fill: rgb(0xD4A944), stroke: ink, lineWidth: line * 0.25),
                         Part(path: bar(grip, CGPoint(x: grip.x + (handleEnd.x - grip.x) * 0.18, y: grip.y + (handleEnd.y - grip.y) * 0.18), r * 0.4),
                              fill: rgb(0xD4A944), stroke: ink, lineWidth: line * 0.25),
                         Part(path: bridge, fill: rgb(0xB8862A), stroke: ink, lineWidth: line * 0.3)]
            for eye in [f.leftEye, f.rightEye] {
                parts.append(Part(path: circle(eye, r * 1.05), fill: rgb(0xD4A944), stroke: ink, lineWidth: line * 0.4))
                parts.append(Part(path: circle(eye, r * 0.78), fill: rgba(0xA8DADC, 0.6), stroke: rgb(0x8C6A1E), lineWidth: line * 0.25))
                parts.append(Part(path: ellipse(CGPoint(x: eye.x - r * 0.28, y: eye.y - r * 0.3), r * 0.22, r * 0.14), fill: rgba(0xFFFFFF, 0.8)))
            }
            parts.append(Part(path: circle(CGPoint(x: midX, y: eyeY - r * 0.5), r * 0.22), fill: rgb(0xE0A84F), stroke: ink, lineWidth: line * 0.25))
            return parts

        case .gramophone:
            // A wooden gramophone on the palm: a black record on top, the
            // silver tonearm, a crank on the side and a big brass horn
            // flaring up out of the back.
            let box = CGRect(x: right.x - 0.2 * s, y: right.y - 0.26 * s, width: 0.4 * s, height: 0.24 * s)
            let b = CGPoint(x: box.minX + 0.1 * s, y: box.minY - 0.02 * s)
            let lip = p(b, 0.02, -0.6), rim = p(b, 0.52, -0.7)
            let horn = CGMutablePath()
            horn.move(to: p(b, -0.03, 0))
            horn.addQuadCurve(to: lip, control: p(b, -0.06, -0.36))
            horn.addLine(to: rim)
            horn.addQuadCurve(to: p(b, 0.04, 0), control: p(b, 0.1, -0.24))
            horn.closeSubpath()
            let mouth = CGPoint(x: (lip.x + rim.x) / 2, y: (lip.y + rim.y) / 2)
            let angle = atan2(rim.y - lip.y, rim.x - lip.x)
            let half = hypot(rim.x - lip.x, rim.y - lip.y) / 2
            let ribs = CGMutablePath()
            ribs.addPath(stroke(p(b, 0.005, -0.02), p(b, 0.19, -0.63)))
            ribs.addPath(stroke(p(b, 0.005, -0.02), p(b, 0.36, -0.67)))
            let panel = CGRect(x: box.minX + 0.04 * s, y: box.minY + 0.06 * s, width: box.width - 0.08 * s, height: box.height - 0.1 * s)
            let disc = CGPoint(x: box.midX + 0.03 * s, y: box.minY)
            let crank = CGPoint(x: box.maxX + 0.08 * s, y: box.midY)
            return [Part(path: horn, fill: rgb(0xE0A84F), stroke: ink, lineWidth: line * 0.45),
                    Part(path: ribs, fill: nil, stroke: rgb(0xB8862A), lineWidth: max(0.4, line * 0.3)),
                    Part(path: turned(ellipse(mouth, half, 0.09 * s), mouth, angle), fill: rgb(0xF2C14E), stroke: ink, lineWidth: line * 0.4),
                    Part(path: turned(ellipse(mouth, half * 0.78, 0.055 * s), mouth, angle), fill: rgb(0x8C5A12)),
                    Part(path: rounded(box, 0.03 * s), fill: rgb(0x8D5A2B), stroke: ink, lineWidth: line * 0.45),
                    Part(path: rounded(panel, 0.02 * s), fill: rgb(0x6D4C2E)),
                    Part(path: ellipse(disc, 0.15 * s, 0.04 * s), fill: rgb(0x1E1E26), stroke: ink, lineWidth: line * 0.3),
                    Part(path: ellipse(disc, 0.04 * s, 0.012 * s), fill: rgb(0xE63946)),
                    Part(path: bar(CGPoint(x: box.maxX - 0.04 * s, y: box.minY - 0.03 * s), p(disc, 0.04, -0.005), 0.025 * s), fill: rgb(0xC0C4CC),
                         stroke: ink, lineWidth: line * 0.2),
                    Part(path: bar(CGPoint(x: box.maxX, y: box.midY), crank, 0.035 * s), fill: rgb(0xC0C4CC), stroke: ink, lineWidth: line * 0.2),
                    Part(path: bar(crank, p(crank, 0, 0.1), 0.035 * s), fill: rgb(0xC0C4CC), stroke: ink, lineWidth: line * 0.2),
                    Part(path: circle(p(crank, 0, 0.1), 0.035 * s), fill: rgb(0x2B2B33), stroke: ink, lineWidth: line * 0.2)]

        case .unicycle:
            // A unicycle under its feet: a black tyre round a spoked silver
            // wheel, the fork up to a red saddle and a pedal under each foot.
            let fu = f.feetUnit, fc = f.feetCenter, floor = f.floor
            let at = f.feet(spread: 0.21)
            // A figure drawn without anatomy (the island's small sprites) has
            // little room under it, so its wheel is a small one there.
            let r: CGFloat = f.anatomy == nil ? min(fu * 0.16, f.size * 0.09) : fu * 0.18
            let hub = CGPoint(x: fc, y: floor + r * 1.05)
            let spokes = CGMutablePath()
            for index in 0..<6 {
                let angle = CGFloat(index) / 6 * 2 * .pi
                spokes.addPath(stroke(hub, CGPoint(x: hub.x + cos(angle) * r * 0.72, y: hub.y + sin(angle) * r * 0.72)))
            }
            let cranks = CGMutablePath()
            let pedals = CGMutablePath()
            for x in [at.left, at.right] {
                cranks.addPath(stroke(hub, CGPoint(x: x, y: floor + fu * 0.02)))
                pedals.addPath(rounded(CGRect(x: x - fu * 0.06, y: floor, width: fu * 0.12, height: fu * 0.04), fu * 0.015))
            }
            let fork = CGMutablePath()
            for side in [-1, 1] as [CGFloat] {
                fork.addPath(bar(CGPoint(x: fc + side * r * 0.22, y: hub.y), CGPoint(x: fc + side * fu * 0.03, y: floor - fu * 0.06), fu * 0.035))
            }
            let saddle = rounded(CGRect(x: fc - fu * 0.1, y: floor - fu * 0.1, width: fu * 0.2, height: fu * 0.06), fu * 0.03)
            return [Part(path: circle(hub, r), fill: nil, stroke: ink, lineWidth: max(1.2, fu * 0.08)),
                    Part(path: circle(hub, r), fill: nil, stroke: rgb(0x3A3A46), lineWidth: max(0.8, fu * 0.055)),
                    Part(path: circle(hub, r * 0.72), fill: nil, stroke: rgb(0xC0C4CC), lineWidth: max(0.4, line * 0.3)),
                    Part(path: spokes, fill: nil, stroke: rgb(0xD8DCE4), lineWidth: max(0.3, line * 0.2)),
                    Part(path: cranks, fill: nil, stroke: ink, lineWidth: max(0.6, fu * 0.03)),
                    Part(path: fork, fill: rgb(0xC0C4CC), stroke: ink, lineWidth: line * 0.25),
                    Part(path: circle(hub, r * 0.16), fill: rgb(0x9AA0A6), stroke: ink, lineWidth: line * 0.2),
                    Part(path: pedals, fill: rgb(0x2B2B33), stroke: ink, lineWidth: line * 0.2),
                    Part(path: saddle, fill: rgb(0xE63946), stroke: ink, lineWidth: line * 0.3)]

        case .phantomMask:
            // The phantom's white half mask over one side of the face: from
            // the brow down over the eye, which looks out through its hole,
            // to the cheekbone and in along the nose, a soft grey shading
            // down its outer edge.
            let gap = abs(f.rightEye.x - f.leftEye.x)
            let r: CGFloat = max(gap * 0.42, f.size * 0.065)
            let e = f.leftEye.x <= f.rightEye.x ? f.leftEye : f.rightEye
            let midX = (f.leftEye.x + f.rightEye.x) / 2
            let inner = midX + r * 0.12, outer = e.x - r * 1.45
            let mask = CGMutablePath()
            mask.move(to: CGPoint(x: inner, y: e.y - r * 1.6))
            mask.addQuadCurve(to: CGPoint(x: outer, y: e.y - r * 0.35), control: CGPoint(x: outer + r * 0.1, y: e.y - r * 1.7))
            mask.addQuadCurve(to: CGPoint(x: e.x - r * 0.9, y: e.y + r * 1.35), control: CGPoint(x: outer - r * 0.05, y: e.y + r * 0.9))
            mask.addQuadCurve(to: CGPoint(x: midX - r * 0.05, y: e.y + r * 1.15), control: CGPoint(x: e.x - r * 0.2, y: e.y + r * 1.6))
            mask.addQuadCurve(to: CGPoint(x: inner, y: e.y + r * 0.3), control: CGPoint(x: inner + r * 0.25, y: e.y + r * 0.75))
            mask.closeSubpath()
            // Traced the other way round from the drama masks, so the plain
            // ellipse is what cuts the eye hole here.
            mask.addPath(ellipse(e, r * 0.55, r * 0.42))
            let shade = CGMutablePath()
            shade.move(to: CGPoint(x: outer + r * 0.22, y: e.y - r * 0.3))
            shade.addQuadCurve(to: CGPoint(x: e.x - r * 0.75, y: e.y + r * 1.1), control: CGPoint(x: outer + r * 0.15, y: e.y + r * 0.8))
            return [Part(path: mask, fill: rgb(0xF7F4EE), stroke: ink, lineWidth: line * 0.45),
                    Part(path: shade, fill: nil, stroke: rgb(0xD0CBC2), lineWidth: max(0.5, line * 0.5))]

        default:
            return []
        }
    }
}
