import SwiftUI
import SafariServices

/// First run only: JoinerCode joins your tailnet as its own device ("joinercode-iphone"). Shows
/// Tailscale's sign-in page; the sheet closes by itself once the node is running.
struct TailnetSignInView: View {
    let url: URL
    @State private var showPage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Connect to your tailnet")
                .font(.title2.weight(.bold))
                .foregroundStyle(JC.text)
            Text("JoinerCode reaches your computers through Tailscale, built into this app. Sign in once with the Tailscale account your computers use. Nothing else on your iPhone goes through it, and you don't need the Tailscale app.")
                .font(.body)
                .foregroundStyle(JC.text2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Sign in to Tailscale") { showPage = true }
                .buttonStyle(PrimaryButtonStyle())
        }
        .padding(24)
        .presentationDetents([.medium])
        .interactiveDismissDisabled()
        .sheet(isPresented: $showPage) { SafariPage(url: url).ignoresSafeArea() }
    }
}

private struct SafariPage: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ vc: SFSafariViewController, context: Context) {}
}
