//
// Copyright 2026 Vernam contributors
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

/// The per-file protection choice in a chat with a pad (SPEC-v0 2.9: "The UI labels each
/// item"). Hook: `ConversationViewController.tryToSendAttachments` (`// VERNAM:`).
///
/// Each file needs an explicit choice, nothing preselected: "Pad" (the whole file sealed in a
/// `B_*` envelope and sent as one `vernam.bin` carrier attachment, SPEC-v0 3) or "Signal only".
/// Above 16 MiB, when the pad has too little room, or for view-once media, only Signal-only is
/// offered. A "Pad" file whose seal fails at send time fails visibly; it never falls back to
/// Signal-only (`ThreadUtil.vernamEnqueue`).
enum VernamAttachmentChoice {
    struct Item {
        let name: String
        let byteCount: UInt64
        let padAllowed: Bool
    }

    /// Content that cannot be pad-protected at all (no per-file choice).
    enum Unprotected {
        case location

        var title: String {
            switch self {
            case .location: return "Send the location through Signal only?"
            }
        }

        var message: String {
            switch self {
            case .location:
                return "This chat has a pad, but a location is not pad-protected. The address, the map link and "
                    + "the map image go with Signal's normal encryption only, and the message is labelled \"Signal only\"."
            }
        }
    }

    /// In a chat with a pad: true only after the user chose "Send through Signal only".
    /// Outside a pad chat: true at once.
    @MainActor
    static func confirmSignalOnly(_ kind: Unprotected, thread: TSThread, from presenter: UIViewController) async -> Bool {
        let hasPad = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // Fail closed: an unreadable pad list counts as a pad.
                continuation.resume(returning: VernamPlaintextGuard.threadHasPad(thread))
            }
        }
        guard hasPad else { return true }
        return await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: kind.title, message: kind.message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: CommonStrings.cancelButton, style: .cancel) { _ in continuation.resume(returning: false) })
            alert.addAction(UIAlertAction(title: "Send through Signal only", style: .default) { _ in continuation.resume(returning: true) })
            presenter.present(alert, animated: true)
        }
    }

    /// The indices of the files the user chose "Pad" for (empty: all Signal only, or no pad in
    /// this chat); nil to stop. A caption goes as a pad text when any file is "Pad", else with the
    /// Signal-only files; the sheet says so.
    @MainActor
    static func confirm(
        _ attachments: [PreviewableAttachment],
        caption: String?,
        isViewOnce: Bool,
        thread: TSThread,
        from presenter: UIViewController,
    ) async -> Set<Int>? {
        guard !attachments.isEmpty, let peerAci = VernamPadService.peerAci(of: thread) else { return [] }
        let infos: [(String, UInt64)] = attachments.map { attachment in
            let raw = attachment.rawValue
            let name = raw.dataSource.sourceFilename ?? raw.mimeType
            return (name, (try? raw.dataSource.readLength()) ?? UInt64.max)
        }
        let items: [Item]? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let hasPad: Bool
                do {
                    hasPad = try VernamPadRegistry.link(forPeerAci: peerAci) != nil
                } catch {
                    // Unreadable pad list: ask anyway (fail closed); the pad offers nothing.
                    hasPad = true
                }
                guard hasPad else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: infos.map { name, size in
                    // View-once media is a Signal media message; the carrier is a plain file.
                    let padAllowed = !isViewOnce && VernamPadService.attachmentCanBePadProtected(peerAci: peerAci, byteCount: size)
                    return Item(name: name, byteCount: size, padAllowed: padAllowed)
                })
            }
        }
        guard let items else { return [] }
        return await withCheckedContinuation { continuation in
            let hasCaption = caption?.isEmpty == false
            let vc = VernamAttachmentChoiceViewController(items: items, hasCaption: hasCaption) { continuation.resume(returning: $0) }
            presenter.present(OWSNavigationController(rootViewController: vc), animated: true)
        }
    }
}

final class VernamAttachmentChoiceViewController: OWSTableViewController2 {
    private let items: [VernamAttachmentChoice.Item]
    private let hasCaption: Bool
    private var choices: [Int: Bool] = [:]
    private var completion: ((Set<Int>?) -> Void)?

    init(items: [VernamAttachmentChoice.Item], hasCaption: Bool, completion: @escaping (Set<Int>?) -> Void) {
        self.items = items
        self.hasCaption = hasCaption
        self.completion = completion
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Protect each file"
        navigationItem.leftBarButtonItem = .cancelButton { [weak self] in self?.finish(nil) }
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Send", style: .done, target: self, action: #selector(didTapSend))
        isModalInPresentation = true
        updateTableContents()
    }

    private func updateTableContents() {
        let contents = OWSTableContents()
        let section = OWSTableSection()
        section.headerTitle = "This chat has a pad. Choose for each file."
        section.footerTitle = "Pad: the whole file is sealed with the pad (up to 16 MiB) and sent as its own message. "
            + "Signal only: Signal's normal encryption, and the file is labelled \"Signal only\" in the chat."
            + (hasCaption
                ? " The caption you typed is sent as a separate pad text if any file is Pad; if every file is "
                    + "Signal only, it goes with them through Signal only."
                : "")
        for (index, item) in items.enumerated() {
            section.add(OWSTableItem(customCellBlock: { [weak self] in
                self?.cell(index: index, item: item) ?? OWSTableItem.newCell()
            }))
        }
        contents.add(section)
        self.contents = contents
        navigationItem.rightBarButtonItem?.isEnabled = choices.count == items.count
    }

    private func cell(index: Int, item: VernamAttachmentChoice.Item) -> UITableViewCell {
        let cell = OWSTableItem.newCell()
        cell.selectionStyle = .none
        let label = UILabel()
        label.numberOfLines = 2
        label.font = .dynamicTypeBody
        let size = item.byteCount == .max ? "?" : ByteCountFormatter.string(fromByteCount: Int64(clamping: item.byteCount), countStyle: .binary)
        label.text = "\(item.name) (\(size))"
        let control = UISegmentedControl(items: ["Pad", "Signal only"])
        control.setEnabled(item.padAllowed, forSegmentAt: 0)
        if let choice = choices[index] {
            control.selectedSegmentIndex = choice ? 0 : 1
        } else {
            control.selectedSegmentIndex = UISegmentedControl.noSegment
        }
        control.tag = index
        control.addTarget(self, action: #selector(choiceChanged(_:)), for: .valueChanged)
        let stack = UIStackView(arrangedSubviews: [label, control])
        stack.axis = .vertical
        stack.spacing = 8
        cell.contentView.addSubview(stack)
        stack.autoPinEdgesToSuperviewMargins()
        return cell
    }

    @objc
    private func choiceChanged(_ control: UISegmentedControl) {
        choices[control.tag] = control.selectedSegmentIndex == 0
        navigationItem.rightBarButtonItem?.isEnabled = choices.count == items.count
    }

    @objc
    private func didTapSend() {
        guard choices.count == items.count else { return }
        finish(Set(choices.filter { $0.value }.keys))
    }

    private func finish(_ padIndices: Set<Int>?) {
        guard let completion else { return }
        self.completion = nil
        dismiss(animated: true) { completion(padIndices) }
    }
}
