import SwiftUI

struct ShimmerBar: View {
    var width: CGFloat?
    var height: CGFloat = 12
    var radius: CGFloat = 6

    var body: some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(Color.syLine)
            .frame(width: width, height: height)
            .accessibilityHidden(true)
    }
}
