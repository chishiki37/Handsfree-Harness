import HandsfreeCore
import SwiftUI

/// Settings > Voice: how far away Live listens, and a check of the microphone.
struct MicrophoneReachRows: View {
    @ObservedObject var state: AppState
    let reach: Binding<MicReach>
    let hearsHere: Bool

    var body: some View {
        SettingRow("How far away you speak", note: reach.wrappedValue.note(hearsHere: hearsHere)) {
            PillPicker("How far away you speak", selection: reach, options: MicReach.allCases.map { (value: $0, title: $0.title) })
        }
        SettingRow("Check the microphone", note: "Shows how loud you are and whether Live would hear you. The sound is only measured: nothing is kept, turned into text or sent on.") {
            Button(state.micCheck == nil ? "Check" : "Stop") {
                if state.micCheck == nil { state.startMicCheck() } else { state.stopMicCheck() }
            }
            .buttonStyle(SecondaryButton())
        }
        if let m = state.micCheck {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: m.meter)
                    .tint(m.heard.isEmpty ? P.ink3 : P.landed)
                    .accessibilityLabel("How loud you are")
                Note(m.says)
                if let aside = m.aside { Note(aside) }
            }
        } else if let why = state.micCheckNote {
            Note(why)
        }
    }
}
