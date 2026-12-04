import SwiftUI

struct InspectorExtendedMetadata<Content: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if isExpanded { content().padding(.top, 6) }
        } label: {
            Text("Extended Metadata").font(SidebarTypography.sectionHeading)
                .accessibilityIdentifier("extended-metadata")
        }
        .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0, skipsHeaderFocus: true))
    }
}
