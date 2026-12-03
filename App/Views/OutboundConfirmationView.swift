import AppKit
import SwiftUI

/// The window that asks the person to approve an outbound action, such as sending a message.
///
/// See `OutboundConfirmationRequest`. Only one window is on screen at a time.
struct OutboundConfirmationView: View {
    let request: OutboundConfirmationRequest
    /// Whether iMCP verified the client's name. See `ToolCallContext.clientNameIsVerified`.
    var isClientVerified = false
    /// Whether the client's name is a remote access token's. See `ToolCallContext.clientUsesAccessToken`.
    var usesAccessToken = false
    let onApprove: () -> Void
    let onDecline: () -> Void

    @State private var isApproveEnabled = false
    /// Whether the person has had the end of the body on screen.
    /// Text after many blank lines would otherwise go out unseen.
    @State private var hasSeenEndOfBody = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 64, height: 64)

            Text("\(request.action)?")
                .font(.title2)
                .fontWeight(.semibold)

            Group {
                if let clientName = request.clientName, isClientVerified {
                    Text("\"\(clientName)\" wants to do this.")
                } else if let clientName = request.clientName, usesAccessToken {
                    Text("A device using the access token \"\(clientName)\" wants to do this.")
                } else if let clientName = request.clientName {
                    // Any process can choose this name, so it must not read like a verified one.
                    Text(
                        """
                        An app that calls itself "\(clientName)" wants to do this. \
                        iMCP can’t verify which app it is.
                        """
                    )
                } else {
                    Text("An app connected to iMCP wants to do this.")
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
                ForEach(Array(request.details.enumerated()), id: \.offset) { _, detail in
                    GridRow {
                        Text("\(detail.label):")
                            .foregroundColor(.secondary)
                        Text(detail.value)
                            .font(detail.isIdentifier ? .caption.monospaced() : .body)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let body = request.body {
                ScrollView {
                    Text(body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .scrollIndicators(.visible)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 2
                } action: { _, isAtEnd in
                    if isAtEnd { hasSeenEndOfBody = true }
                }
                .frame(minHeight: 60, maxHeight: 200)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color(NSColor.textBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(NSColor.separatorColor))
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))

                Text(
                    hasSeenEndOfBody
                        ? request.bodySummary
                        : "\(request.bodySummary). Scroll to the end to enable \(request.action)."
                )
                .font(.caption)
                .foregroundColor(.secondary)
            }

            Text(
                "Click \(request.action) to confirm within \(OutboundConfirmation.timeout.components.seconds) seconds. Otherwise, nothing happens."
            )
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            // Omit a shortcut for approving, so an accidental Return can't approve.
            HStack(spacing: 12) {
                Spacer()

                Button("Cancel") {
                    onDecline()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Button(request.action) {
                    onApprove()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isApproveEnabled || (request.body != nil && !hasSeenEndOfBody))
            }
        }
        .padding(24)
        .frame(width: 440)
        .fixedSize()
        .background(Color(NSColor.windowBackgroundColor))
        .task {
            try? await Task.sleep(for: OutboundConfirmation.approveDelay)
            isApproveEnabled = true
        }
    }
}

@MainActor
final class OutboundConfirmationWindowController: NSObject, NSWindowDelegate {
    static let shared = OutboundConfirmationWindowController()

    /// Confirmation windows by request.
    private var windows: [UUID: NSWindow] = [:]
    /// Handlers for unanswered confirmations.
    private var answerHandlers: [UUID: (Bool) -> Void] = [:]

    /// Shows a confirmation window.
    ///
    /// Calls `onAnswer` at most once: `true` to approve, `false` for Cancel or close.
    /// Returns a closure that closes the window without an answer.
    func show(
        _ request: OutboundConfirmationRequest,
        isClientVerified: Bool = false,
        usesAccessToken: Bool = false,
        onAnswer: @escaping (Bool) -> Void
    ) -> () -> Void {
        let id = UUID()
        let view = OutboundConfirmationView(
            request: request,
            isClientVerified: isClientVerified,
            usesAccessToken: usesAccessToken,
            onApprove: { [weak self] in self?.answer(id, true) },
            onDecline: { [weak self] in self?.answer(id, false) }
        )

        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.titled, .closable]
        window.title = request.action
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.isMovableByWindowBackground = false
        window.delegate = self

        windows[id] = window
        answerHandlers[id] = onAnswer

        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        return { [weak self] in self?.close(id) }
    }

    private func answer(_ id: UUID, _ approved: Bool) {
        guard let handler = answerHandlers.removeValue(forKey: id) else { return }
        close(id)
        handler(approved)
    }

    private func close(_ id: UUID) {
        answerHandlers.removeValue(forKey: id)
        guard let window = windows.removeValue(forKey: id) else { return }
        window.delegate = nil
        window.close()
    }

    /// Treat closing a window with the title bar button as Cancel.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
            let id = windows.first(where: { $0.value === window })?.key
        else { return }

        windows.removeValue(forKey: id)
        window.delegate = nil
        answerHandlers.removeValue(forKey: id)?(false)
    }
}

/// Asks in a window on the Mac.
struct MacOutboundConfirmer: OutboundConfirming {
    func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
        // The request's client name comes from the tool call in progress,
        // so the call's context says whether iMCP verified it.
        let isClientVerified = ToolCallContext.clientNameIsVerified
        let usesAccessToken = ToolCallContext.clientUsesAccessToken
        return await OutboundConfirmation.ask { onAnswer in
            OutboundConfirmationWindowController.shared.show(
                request,
                isClientVerified: isClientVerified,
                usesAccessToken: usesAccessToken,
                onAnswer: onAnswer
            )
        }
    }
}

#Preview {
    OutboundConfirmationView(
        request: OutboundConfirmationRequest(
            action: "Send Message",
            clientName: "Claude Desktop",
            details: [
                .init(label: "To", value: "+15551234567"),
                .init(label: "Service", value: "iMessage"),
            ],
            body: "Running ten minutes late. Save me a seat?"
        ),
        onApprove: { print("Approve") },
        onDecline: { print("Decline") }
    )
}
