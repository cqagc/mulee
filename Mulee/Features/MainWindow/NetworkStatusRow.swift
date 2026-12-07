import SwiftUI

struct NetworkStatusRow: View {
    let title: String
    let value: String
    let isHealthy: Bool?
    var valueLineLimit = 1

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: MuleeSymbol.statusDot.name)
                .foregroundStyle(isHealthy.map { $0 ? Theme.success : Theme.wait } ?? .secondary)
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(title)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: valueLineLimit > 1, vertical: false)
            Spacer(minLength: 4)
            Text(value)
                .lineLimit(valueLineLimit)
                .multilineTextAlignment(.trailing)
                .truncationMode(.tail)
                .help(value)
        }
        .accessibilityElement(children: .combine)
    }
}
