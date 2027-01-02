import SwiftUI

extension E2EEGuide {
  struct Step: Equatable {
    let title: String
    var detail: String?
  }
}

struct E2EEStepsView: View {
  let steps: [E2EEGuide.Step]

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      ForEach(steps.indices, id: \.self) { index in
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Text("\(index + 1)")
            .font(.footnote.weight(.semibold))
            .foregroundColor(.secondary)
            .frame(width: 24, height: 24)
            .background(Color(uiColor: .tertiarySystemFill), in: Circle())
          VStack(alignment: .leading, spacing: 2) {
            Text(steps[index].title).font(.body.weight(.medium))
            if let detail = steps[index].detail {
              Text(detail).font(.subheadline).foregroundColor(.secondary)
            }
          }
          .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
