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
/// `B_*` envelope) or "Signal only". Above 16 MiB, or when the pad has too little room, only
/// Signal-only is offered. The pad-protected file carrier (attachment `vernam.bin`, SPEC-v0 3)
/// is not built on iOS yet, so choosing "Pad" stops the send with an explanation; it never
/// falls back to Signal-only. The same behaviour as the Android fork (`VernamAttachmentChoice`).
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

    /// True to send every file through Signal only (the user chose it per file); false to stop.
    /// A non-empty `caption` goes with the files, so it is Signal-only too; the sheet says so.
    @MainActor
    static func confirm(_ attachments: [PreviewableAttachment], caption: String?, thread: TSThread, from presenter: UIViewController) async -> Bool {
        guard !attachments.isEmpty, let peerAci = VernamPadService.peerAci(of: thread) else { return true }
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
                    Item(name: name, byteCount: size, padAllowed: VernamPadService.attachmentCanBePadProtected(peerAci: peerAci, byteCount: size))
                })
            }
        }
        guard let items else { return true }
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
    private var completion: ((Bool) -> Void)?

    init(items: [VernamAttachmentChoice.Item], hasCaption: Bool, completion: @escaping (Bool) -> Void) {
        self.items = items
        self.hasCaption = hasCaption
        self.completion = completion
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Protect each file"
        navigationItem.leftBarButtonItem = .cancelButton { [weak self] in self?.finish(false) }
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Send", style: .done, target: self, action: #selector(didTapSend))
        isModalInPresentation = true
        updateTableContents()
    }

    private func updateTableContents() {
        let contents = OWSTableContents()
        let section = OWSTableSection()
        section.headerTitle = "This chat has a pad. Choose for each file."
        section.footerTitle = "Pad: the whole file is sealed with the pad (up to 16 MiB). Signal only: Signal's normal "
            + "encryption, and the file is labelled \"Signal only\" in the chat. Pad-protected files are not "
            + "available on iOS yet."
            + (hasCaption ? " The caption you typed goes with the files, through Signal only: it is not pad-protected." : "")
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
        if choices.values.contains(true) {
            let alert = UIAlertController(
                title: "Not sent",
                message: "Pad-protected files are not built on iOS yet. Nothing was sent. Choose \"Signal only\" for those files, or send them later.",
                preferredStyle: .alert,
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        finish(true)
    }

    private func finish(_ send: Bool) {
        guard let completion else { return }
        self.completion = nil
        dismiss(animated: true) { completion(send) }
    }
}
