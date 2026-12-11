import SwiftUI

/// A review's changing content scrolls inside a viewport sized when the sheet opens.
package struct DSReviewScroll<Content: View>: View {
    package var height: CGFloat = DS.Size.reviewBodyMaxHeight
    package var shortContentAnchor: UnitPoint = .top
    @ViewBuilder package var content: Content

    package init(
        height: CGFloat = DS.Size.reviewBodyMaxHeight,
        shortContentAnchor: UnitPoint = .top,
        @ViewBuilder content: () -> Content
    ) {
        self.height = height
        self.shortContentAnchor = shortContentAnchor
        self.content = content()
    }

    package var body: some View {
        ScrollView {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.top)
        .defaultScrollAnchor(shortContentAnchor, for: .alignment)
        .frame(height: height)
    }
}
