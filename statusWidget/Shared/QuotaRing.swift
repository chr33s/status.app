import SwiftUI

/// Concentric quota rings. Outer is weekly, inner is session. One meter draws a single ring.
struct QuotaRingStack: View {
    var weekly: Double?
    var session: Double?
    var outerWidth: CGFloat = 6
    var innerWidth: CGFloat = 3.5
    var innerInset: CGFloat = 9

    var body: some View {
        ZStack {
            if let session, let weekly {
                QuotaRingArc(fraction: weekly, lineWidth: outerWidth)
                QuotaRingArc(fraction: session, lineWidth: innerWidth)
                    .padding(innerInset)
            } else {
                QuotaRingArc(fraction: weekly ?? session ?? 0, lineWidth: outerWidth)
            }
        }
    }
}

/// A capacity ring: dimmed track under a fill arc that starts at 12 o'clock.
struct QuotaRingArc: View {
    let fraction: Double
    let lineWidth: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .stroke(.quaternary, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(lineWidth / 2)
    }
}
