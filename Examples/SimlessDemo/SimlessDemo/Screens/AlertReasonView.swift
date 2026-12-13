// SPDX-License-Identifier: MIT-0
import SwiftUI

/// An alert that asks for a reason before its action can be sent (a text field in a SwiftUI .alert, the action disabled
/// until something is typed): the shape of a "Dismiss this?" question.
struct AlertReasonView: View {
    @State private var asking = false
    @State private var reason = ""
    @State private var result = "Nothing yet"

    var body: some View {
        VStack(spacing: 16) {
            Button("Dismiss item") { reason = ""; asking = true }
            Text(result).accessibilityIdentifier("result")
        }
        .alert("Dismiss this item?", isPresented: $asking) {
            TextField("Reason", text: $reason)
            Button("Dismiss") { result = "Dismissed: \(reason)" }.disabled(reason.isEmpty)
            Button("Cancel", role: .cancel) { result = "Cancelled" }
        } message: {
            Text("Say why it does not need fixing.")
        }
    }
}

/// The same question on a page pushed inside a sheet: where an app's settings pages ask it.
struct AlertReasonInSheetView: View {
    @State private var settings = false
    var body: some View {
        Button("Open settings") { settings = true }
            .sheet(isPresented: $settings) {
                NavigationStack {
                    List { NavigationLink("Feedback") { AlertReasonView() } }
                        .navigationTitle("Settings")
                }
            }
    }
}

/// The question on a sheet, with no push.
struct AlertReasonOnSheetView: View {
    @State private var open = false
    var body: some View {
        Button("Open sheet") { open = true }.sheet(isPresented: $open) { AlertReasonView() }
    }
}

/// The Feedback page's shape: the alert is presented by an optional item, and its action reads that item.
struct AlertItemReasonView: View {
    @State private var dismissing: String?
    @State private var reason = ""
    @State private var result = "Nothing yet"
    var body: some View {
        VStack(spacing: 16) {
            Button("Dismiss item") { reason = ""; dismissing = "The Share button does nothing" }
            Text(result).accessibilityIdentifier("result")
        }
        .alert("Dismiss this feedback?", isPresented: Binding(get: { dismissing != nil }, set: { if !$0 { dismissing = nil } })) {
            TextField("Why", text: $reason)
            Button("Dismiss") { if let item = dismissing { result = "Dismissed \(item): \(reason)" } else { result = "Action ran with nothing presented" } }
                .disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { dismissing = nil }
        } message: { Text("Say why, so others know it was looked at.") }
    }
}
