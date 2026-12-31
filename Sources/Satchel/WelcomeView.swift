import SwiftUI

/// See CreateModel for why this is not @State.
@MainActor
final class WelcomeModel: ObservableObject {
    @Published var isTargeted = false
}

struct WelcomeView: View {
    @ObservedObject var model: WelcomeModel
    let onFiles: ([URL]) -> Void
    let onOpen: () -> Void
    let onCompress: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.down").font(.system(size: 44, weight: .light))
                Text("Drop files here").font(.title2.weight(.semibold))
                Text("Archives open. Anything else gets packed into a new one.")
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.accentColor.opacity(model.isTargeted ? 0.18 : 0.06)))
            .dropDestination(for: URL.self) { urls, _ in
                onFiles(urls)
                return !urls.isEmpty
            } isTargeted: { model.isTargeted = $0 }
            HStack {
                Button("Open Archive…", action: onOpen)
                Button("Compress Files…", action: onCompress)
            }
        }
        .padding(20)
        .frame(minWidth: 420, minHeight: 300)
    }
}
