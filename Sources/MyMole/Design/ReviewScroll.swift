import SwiftUI

/// A review's changing content scrolls inside a viewport sized when the sheet opens.
struct DSReviewScroll<Content: View>: View {
    var height: CGFloat = DS.Size.reviewBodyMaxHeight
    var shortContentAnchor: UnitPoint = .top
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.top)
        .defaultScrollAnchor(shortContentAnchor, for: .alignment)
        .frame(height: height)
    }
}
