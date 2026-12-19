import GoblinCore
import SwiftUI

struct HistoryRetentionView: View {
    @ObservedObject var model: HistoryModel
    @Environment(\.dismiss) private var dismiss
    @State private var count = ""
    @State private var age = ""
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Keep at most", text: $count, prompt: Text("Everything"))
                    TextField("Delete after (days)", text: $age, prompt: Text("Never"))
                    if let error { StatusRow(.problem, Text(error)) }
                } header: { CapsHeader("Keep") } footer: {
                    Text("Limits apply separately to dictations and command results on this Mac. Older items and their audio are deleted. Starred dictations are always kept.")
                }
            }
            .formStyle(.grouped).frame(height: 230)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save and Apply") {
                    let countValue = Int(count)
                    let ageValue = Int(age)
                    guard (count.isEmpty || countValue.map { $0 >= 0 } == true),
                          (age.isEmpty || ageValue.map { $0 >= 1 } == true) else {
                        error = "Use a count of zero or more and at least one day, or leave a limit empty."
                        return
                    }
                    Task {
                        await model.saveRetention(HistoryRetention(maximumUnstarredCount: countValue, maximumAgeDays: ageValue))
                        dismiss()
                    }
                }.keyboardShortcut(.defaultAction).prominent()
            }
            .closingActions()
            .padding([.horizontal, .bottom], GoblinBrand.pagePadding)
        }
        .frame(width: 440)
        .onAppear {
            count = model.retention.maximumUnstarredCount.map(String.init) ?? ""
            age = model.retention.maximumAgeDays.map(String.init) ?? ""
        }
    }
}
