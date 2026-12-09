//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

/// The hosted-push consent screen (SPEC-v0 6). It shows `deploy/hosted/CONSENT.md` from the
/// vernam repo verbatim, as the Rust core embeds it (`hostedConsentText()`, the one source for
/// iOS and Android; no copy is bundled). "Turn on hosted push" is enabled only when the core's
/// text has the SHA-256 this build pins (`VernamPushConfig.hostedConsentSha256`, checked
/// against CONSENT.md by `Scripts/vernam/check-push-contract.sh`). Only the text below the
/// file's first `---` line is shown (above it is a note for developers); its last line, the
/// three bracketed choices, becomes the three buttons. Markdown is rendered (`##` heading,
/// `**bold**`, `-` list), the words are not changed.
///
/// The default choice is "Use my own server": it is the prominent button, and dismissing the
/// screen any other way is the same as "Use my own server".
final class VernamHostedConsentViewController: OWSViewController {
    enum Choice {
        case useOwnServer
        case noPush
        case hosted
    }

    private let onChoice: (Choice) -> Void
    private var didChoose = false

    init(onChoice: @escaping (Choice) -> Void) {
        self.onChoice = onChoice
        super.init()
    }

    /// The user-facing part of CONSENT.md: below the first `---`, without the button line. Nil
    /// when the core's text is not the one this build pins.
    static func consentText() -> String? {
        guard let text = VernamPushConfig.pinnedHostedConsentText() else { return nil }
        var lines = text.components(separatedBy: "\n")
        guard let rule = lines.firstIndex(of: "---") else { return nil }
        lines = Array(lines[(rule + 1)...])
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty || last.hasPrefix("[ ") {
            lines.removeLast()
        }
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        return lines.joined(separator: "\n")
    }

    static func render(_ text: String) -> NSAttributedString {
        let body = UIFont.preferredFont(forTextStyle: .body)
        let bold = UIFont.boldSystemFont(ofSize: body.pointSize)
        let title = UIFont.boldSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .title2).pointSize)
        let out = NSMutableAttributedString()
        for (index, rawLine) in text.components(separatedBy: "\n").enumerated() {
            if index > 0 { out.append(NSAttributedString(string: "\n")) }
            var line = rawLine
            var font = body
            if line.hasPrefix("## ") {
                line.removeFirst(3)
                font = title
            } else if line.hasPrefix("- ") {
                line = "• " + line.dropFirst(2)
            }
            guard let parsed = try? AttributedString(
                markdown: line,
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace),
            ) else {
                out.append(NSAttributedString(string: line, attributes: [.font: font, .foregroundColor: UIColor.Signal.label]))
                continue
            }
            for run in parsed.runs {
                let strong = run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
                out.append(NSAttributedString(
                    string: String(parsed[run.range].characters),
                    attributes: [
                        .font: strong && font == body ? bold : font,
                        .foregroundColor: UIColor.Signal.label,
                    ],
                ))
            }
        }
        return out
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.Signal.background
        isModalInPresentation = false

        let label = UILabel()
        label.numberOfLines = 0
        label.attributedText = Self.render(Self.consentText() ?? "The consent text is missing from this build.")

        let ownServer = Self.button("Use my own server", filled: true) { [weak self] in self?.choose(.useOwnServer) }
        let noPush = Self.button("No push", filled: false) { [weak self] in self?.choose(.noPush) }
        let hosted = Self.button("I understand, turn on hosted push", filled: false) { [weak self] in self?.choose(.hosted) }
        hosted.isEnabled = Self.consentText() != nil

        let stack = UIStackView(arrangedSubviews: [label, ownServer, noPush, hosted])
        stack.axis = .vertical
        stack.spacing = 12
        stack.setCustomSpacing(24, after: label)
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 24, left: 20, bottom: 24, right: 20)

        let scroll = UIScrollView()
        view.addSubview(scroll)
        scroll.autoPinEdgesToSuperviewEdges()
        scroll.addSubview(stack)
        stack.autoPinEdgesToSuperviewEdges()
        stack.autoMatch(.width, to: .width, of: scroll)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Swiped away: the default choice.
        if !didChoose { choose(.useOwnServer) }
    }

    private func choose(_ choice: Choice) {
        guard !didChoose else { return }
        didChoose = true
        if presentingViewController != nil, !isBeingDismissed {
            dismiss(animated: true) { self.onChoice(choice) }
        } else {
            onChoice(choice)
        }
    }

    private static func button(_ title: String, filled: Bool, action: @escaping () -> Void) -> UIButton {
        var config: UIButton.Configuration = filled ? .filled() : .bordered()
        config.title = title
        config.cornerStyle = .large
        config.buttonSize = .large
        return UIButton(configuration: config, primaryAction: UIAction { _ in action() })
    }
}
