import SwiftUI
import JoinerProtocol
import JoinerTerminal

/// Scripted terminal transcript for demo mode (the preview transport has no PTYs). Real runs use
/// `TerminalView`. Content comes from the E mockups.
struct DemoTerminal: View {
    let session: Session
    var fontSize: CGFloat = 13

    var body: some View {
        // The style's padding, as Ghostty pads a real surface.
        let style = TerminalStyleStore.shared.style
        ScrollView {
            Text(DemoTranscripts.text(for: session))
                .font(JC.mono(fontSize))
                .lineSpacing(fontSize * 0.65 - 3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, CGFloat(style.paddingX)).padding(.vertical, CGFloat(style.paddingY))
        }
        .scrollIndicators(.never)
    }
}

enum DemoTranscripts {
    private static let g = JC.green, dim = JC.termDim, white = Color(hex: "#F2F2F7"), red = JC.redText

    private static func t(_ s: String, _ c: Color = JC.termText, bold: Bool = false) -> AttributedString {
        var a = AttributedString(s)
        a.foregroundColor = c
        if bold { a.inlinePresentationIntent = .stronglyEmphasized }
        return a
    }

    private static func join(_ parts: [AttributedString]) -> AttributedString {
        var r = AttributedString()
        for p in parts { r.append(p) }
        return r
    }

    static func text(for s: Session) -> AttributedString {
        switch s.id {
        case "sync-fix": syncFix
        case "coord-fitness": coordinator
        case "workout-timer": workoutTimer
        case "contact-form": contactForm
        default: fallback(s)
        }
    }

    private static var syncFix: AttributedString {
        join([
            t(">", dim), t(" Fix the sync conflict when two devices edit the same work item\n\n"),
            t("⏺", white), t(" I'll check how versions are reconciled on PATCH first.\n\n"),
            t("⏺", g), t(" "), t("Read", bold: true), t("(src/api/workItems.ts)\n"),
            t("  ⎿  Read 214 lines\n", dim),
            t("⏺", g), t(" "), t("Update", bold: true), t("(src/api/workItems.ts)\n"),
            t("  ⎿  Updated with 12 additions and 3 removals\n", dim),
            t("⏺", g), t(" "), t("Bash", bold: true), t("(npm test -- workItems)\n"),
            t("  ⎿  38 passed, 0 failed (2.4s)\n\n", dim),
            t("⏺", white), t(" Server side is fixed. Next I'll confirm the iOS client retries\n  on 409 by running it in the simulator."),
        ])
    }

    private static var coordinator: AttributedString {
        let p = JC.coordinatorTint
        return join([
            t("> Ship the rest timer on iOS and Android by Friday. Keep them identical.\n", dim),
            t("\nPlan: 4 tasks, 2 workers, shared formatter first so both platforms agree.\n"),
            t("\u{25CF}", p), t(" board.create  #12 Shared formatter \u{00B7} #13 iOS view \u{00B7} #14 Android view \u{00B7} #15 Parity flow\n"),
            t("\u{25CF}", p), t(" agent.spawn   Workout timer  "), t("Claude \u{00B7} Teams A (most quota left) \u{00B7} worktree joiner/rest-timer\n", dim),
            t("\u{25CF}", p), t(" agent.spawn   Android parity "), t("Antigravity \u{00B7} worktree joiner/android-rest\n", dim),
            t("\u{25CF}", p), t(" files.claim   Timer/** \u{2192} Workout timer\n"),
            t("\u{25CF}", JC.blue), t(" peer.update   Workout timer finished #12, RestFormatter.swift published\n"),
            t("\u{25CF}", JC.amber), t(" Android parity is waiting on you: it wants to install the Pixel build.\n"),
            t("\nNext: when #14 lands I'll run the parity flow on both phones and compare screenshots."),
            t("\u{258C}", p),
        ])
    }

    private static var workoutTimer: AttributedString {
        join([
            t(">", dim), t(" Add a rest timer between sets. Check it on\n  both phones.\n\n"),
            t("⏺", g), t(" "), t("Update", bold: true), t("(Timer/RestTimerView.swift)\n"),
            t("  ⎿  Updated with 48 additions\n", dim),
            t("⏺", g), t(" "), t("joiner.sim_launch", bold: true), t("(ios, com.fit.app)\n"),
            t("⏺", g), t(" "), t("joiner.ui_tap", bold: true), t("(ios, \"Start rest\")\n"),
            t("  ⎿  Tapped at 201, 702\n", dim),
            t("⏺", g), t(" "), t("joiner.sim_screenshot", bold: true), t("(ios)\n"),
            t("  ⎿  Ring renders, 1:30 counting down\n", dim),
            t("⏺", g), t(" "), t("joiner.ui_tap", bold: true), t("(android, \"Start rest\")\n"),
            t("⏺", white), t(" Android shows 90 instead of 1:30. The\n  formatter isn't shared yet. Fixing in\n  RestTimer.kt"),
            t("▌", JC.claude),
        ])
    }

    private static var contactForm: AttributedString {
        join([
            t(">", dim), t(" Make the contact form work on\n  phones and show errors inline.\n\n"),
            t("●", g), t(" joiner.browser_open(/contact)\n"),
            t("●", g), t(" joiner.browser_viewport(390)\n"),
            t("●", g), t(" joiner.browser_click(\"Send\")\n"),
            t("●", g), t(" joiner.browser_console()\n"),
            t("  POST /api/contact 422\n", red),
            t("  No message shown to user\n", dim),
            t("●", g), t(" edit components/ContactForm.tsx\n"),
            t("  + inline field errors\n", dim),
            t("●", g), t(" joiner.browser_reload()\n"),
            t("●", white), t(" Errors show under each field\n  now. Checking desktop width"),
            t("▌", JC.claude),
        ])
    }

    private static func fallback(_ s: Session) -> AttributedString {
        join([
            t(">", dim), t(" \(s.title)\n\n"),
            t("⏺", s.state == .done ? g : white), t(" \(s.lastMessage ?? (s.state == .done ? "Finished. Review the diff when you're ready." : "Working on it."))"),
            s.state == .working ? t("▌", JC.claude) : AttributedString(),
        ])
    }
}
