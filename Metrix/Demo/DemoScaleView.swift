import SwiftUI

struct DemoScaleView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var room = 0
    @State private var input = "1"
    @State private var first = DemoScale.Summary()
    @State private var second = DemoScale.Summary()
    @State private var run: UUID?
    @State private var dual = false
    @State private var status = "Ready"

    var body: some View {
        NavigationStack {
            List {
                Section("200,000 spaces · 2,000,000 rooms") {
                    Text("200,000,000 generated events. Media is simulated. No server or iCloud access.")
                        .font(.caption)
                    HStack {
                        Button("Fetch All") { begin(false) }
                        Button("Sync 2 replicas") { begin(true) }
                    }
                    .disabled(run != nil)
                    ProgressView(value: Double(first.count), total: Double(DemoScale.messages))
                    if dual { ProgressView(value: Double(second.count), total: Double(DemoScale.messages)) }
                    Text(status).font(.caption).monospacedDigit()
                    if run != nil {
                        Button("Pause") { run = nil; status = "Paused" }
                    } else if status == "Paused" {
                        Button("Resume") { run = UUID() }
                    }
                }
                roomSection
            }
            .buttonStyle(.borderless)
            .navigationTitle("Scale demo")
            .toolbar { Button("Done") { dismiss() } }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 560)
        #endif
        .task(id: run) {
            guard let token = run else { return }
            do {
                async let a = scan(first, false, token)
                if dual {
                    async let b = scan(second, true, token)
                    let (left, right) = try await (a, b)
                    guard left.valid, left == right else { throw DemoScale.Failure.mismatch }
                } else {
                    guard try await a.valid else { throw DemoScale.Failure.missing }
                }
                guard run == token else { return }
                status = dual ? "Both replicas matched" : "Verified all events"
            } catch {
                guard run == token else { return }
                status = "Verification interrupted"
            }
            run = nil
        }
    }

    private var roomTitle: String { "Space \(room / 10 + 1) · Room \(room + 1)" }

    private var roomSection: some View {
        Section(roomTitle) {
            HStack {
                TextField("Room number", text: $input).textFieldStyle(.roundedBorder)
                Button("Go") {
                    if let n = Int(input), (1...DemoScale.rooms).contains(n) { room = n - 1 }
                    input = String(room + 1)
                }
                Stepper("Room", value: $room, in: 0...(DemoScale.rooms - 1)).labelsHidden()
                    .onChange(of: room) { _, n in input = String(n + 1) }
            }
            let members = room % 5 == 0 ? 2 : 8
            Text(members == 2 ? "Direct · 2 members" : "Group · 8 members")
            Text((0..<members).map { "@user\(room * 8 + $0)" }.joined(separator: ", ")).font(.caption)
            ForEach(0..<100, id: \.self) { index in
                let event = DemoScale.event(room * 100 + index)
                VStack(alignment: .leading) {
                    Text(event.detail)
                    Text("@user\(event.sender) · " + (event.reader.map { "Read by @user\($0)" } ?? "Unread"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func begin(_ both: Bool) {
        first = .init()
        second = .init()
        dual = both
        status = "Starting"
        run = UUID()
    }

    private func scan(_ start: DemoScale.Summary, _ reverse: Bool, _ token: UUID) async throws -> DemoScale.Summary {
        try await DemoScale.scan(from: start, reverse: reverse) { value in
            await MainActor.run {
                guard run == token else { return }
                if reverse { second = value } else { first = value }
                status = "\(first.count.formatted()) events" + (dual ? " · \(second.count.formatted()) events" : "")
            }
        }
    }
}
