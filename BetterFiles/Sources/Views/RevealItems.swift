import SwiftUI

/// Scrolls to the items "Show" is pointing out, and ends the highlight shortly after.
struct RevealItems: ViewModifier {
    let urls: [URL]
    @Environment(TransferCenter.self) private var transfers

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content.task(id: urls) {
                guard let first = urls.first, let reveal = transfers.revealing else { return }
                // Let the folder finish sliding in.
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                withAnimation { proxy.scrollTo(first, anchor: .center) }
                try? await Task.sleep(for: .seconds(2.5))
                guard !Task.isCancelled else { return }
                withAnimation { transfers.finishRevealing(reveal) }
            }
        }
    }
}
