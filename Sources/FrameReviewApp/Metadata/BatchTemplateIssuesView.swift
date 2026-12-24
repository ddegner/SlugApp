import SwiftUI

struct BatchTemplateIssuesView: View {
    let result: BatchTemplateResult

    var body: some View {
        let issues = result.outcomes.filter { $0.status.needsAttention }
        if let issue = issues.first, issues.count == 1 {
            row(issue)
        } else {
            DisclosureGroup {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(issues) { row($0) }
                    }
                }
                .frame(height: 100)
            } label: {
                Text("\(issues.count.formatted()) of \(result.outcomes.count.formatted()) photos need attention.")
                    .font(.callout.weight(.medium))
            }
        }
    }

    private func row(_ issue: BatchTemplateResult.Outcome) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: issue.affectedFile?.lastPathComponent ?? issue.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 5)
                Text(issue.status.title)
            }
            .font(.callout.weight(.medium))
            if let detail = issue.detail {
                Text(verbatim: detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
