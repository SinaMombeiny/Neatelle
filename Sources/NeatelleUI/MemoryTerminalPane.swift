import NeatelleCore
import SwiftUI

struct MemoryTerminalPane: View {
    let readout: NeatelleCore.MemoryReadout

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            headerLine("Memory", String(readout.memoryValue), MemoryTerminalStyle.ink)
            Text(String(readout.memoryNote))
                .foregroundStyle(MemoryTerminalStyle.dim)

            Text(" ")

            headerLine("CPU", String(readout.cpuValue), MemoryTerminalStyle.cpuColor(readout.cpuTone))
            Text(String(readout.cpuNote))
                .foregroundStyle(readout.cpuTone == 0 ? MemoryTerminalStyle.dim : MemoryTerminalStyle.warn)

            Text(" ")

            ForEach(Array(readout.rows.enumerated()), id: \.offset) { _, row in
                Text(String(row.line))
                    .foregroundStyle(MemoryTerminalStyle.ink)
            }

            Text(String(readout.heapNote))
                .foregroundStyle(MemoryTerminalStyle.dim)

            Text(" ")

            ForEach(String(readout.excludedLine).split(separator: "\n", omittingEmptySubsequences: false), id: \.self) { line in
                Text(String(line))
                    .foregroundStyle(MemoryTerminalStyle.dim)
            }
        }
        .font(MemoryTerminalStyle.font)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("CPU \(String(readout.cpuValue)), memory \(String(readout.memoryValue))")
    }

    private func headerLine(_ title: String, _ value: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(MemoryTerminalStyle.fontBold)
            Spacer(minLength: 16)
            Text(value)
                .font(MemoryTerminalStyle.fontBold)
                .foregroundStyle(color)
        }
        .foregroundStyle(MemoryTerminalStyle.ink)
    }
}
