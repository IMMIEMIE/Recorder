import SwiftUI

enum DuoScrollAnchor { case bottom }

extension View {
    func followDuoTranscript(sessionID: UUID, followLatest: Binding<Bool>) -> some View {
        modifier(DuoScroll(sessionID: sessionID, following: followLatest))
    }
}

/// A partial, a translation and a retry can all change row height without
/// changing the last ID. Follow the *laid out* content, except during review.
private struct DuoScroll: ViewModifier {
    let sessionID: UUID
    @Binding var following: Bool
    @State private var scrolling = false

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
                .onScrollPhaseChange { _, phase, context in
                    if phase == .interacting || phase == .decelerating {
                        scrolling = true
                    } else if phase == .idle && scrolling {
                        scrolling = false
                        let geometry = context.geometry
                        following = geometry.contentSize.height - geometry.visibleRect.maxY < 12
                    }
                }
                .onScrollGeometryChange(for: CGSize.self) { geometry in
                    CGSize(width: geometry.containerSize.height, height: geometry.contentSize.height)
                } action: { _, _ in
                    if following && !scrolling { proxy.scrollTo(DuoScrollAnchor.bottom, anchor: .bottom) }
                }
                .onChange(of: sessionID) {
                    scrolling = false
                    following = true
                    proxy.scrollTo(DuoScrollAnchor.bottom, anchor: .bottom)
                }
                .onChange(of: following) {
                    if following { proxy.scrollTo(DuoScrollAnchor.bottom, anchor: .bottom) }
                }
        }
    }
}
