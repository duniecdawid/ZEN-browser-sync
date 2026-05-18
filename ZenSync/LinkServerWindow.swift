import AppKit

final class LinkServerWindow: NSWindow {
    var onSubmit: ((Int) -> Void)?
    private let portField: NSTextField

    init(currentPort: Int) {
        // Initialize the text field before super.init
        let field = NSTextField()
        field.stringValue = String(currentPort)
        field.translatesAutoresizingMaskIntoConstraints = false
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.minimum = 1024
        formatter.maximum = 65535
        formatter.allowsFloats = false
        field.formatter = formatter
        portField = field

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 140),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        title = "Link Server Port"
        isReleasedWhenClosed = false
        center()

        let contentView = NSView(frame: self.contentRect(forFrameRect: frame))
        self.contentView = contentView

        let label = NSTextField(labelWithString: "Port (1024–65535):")
        label.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(label)

        contentView.addSubview(portField)

        let okButton = NSButton(title: "OK", target: self, action: #selector(okClicked))
        okButton.translatesAutoresizingMaskIntoConstraints = false
        okButton.bezelStyle = .rounded
        okButton.keyEquivalent = "\r"
        contentView.addSubview(okButton)

        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancelClicked))
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.bezelStyle = .rounded
        contentView.addSubview(cancelButton)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            label.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 20),

            portField.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            portField.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
            portField.widthAnchor.constraint(equalToConstant: 120),

            okButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            okButton.topAnchor.constraint(equalTo: portField.bottomAnchor, constant: 16),
            okButton.widthAnchor.constraint(equalToConstant: 80),

            cancelButton.leadingAnchor.constraint(equalTo: okButton.trailingAnchor, constant: 12),
            cancelButton.topAnchor.constraint(equalTo: portField.bottomAnchor, constant: 16),
            cancelButton.widthAnchor.constraint(equalToConstant: 80),
        ])
    }

    @objc private func okClicked() {
        let value = portField.integerValue
        if value >= 1024 && value <= 65535 {
            onSubmit?(value)
            close()
        } else {
            window?.makeFirstResponder(portField)
        }
    }

    @objc private func cancelClicked() {
        close()
    }
}
