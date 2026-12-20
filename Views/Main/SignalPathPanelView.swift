//
// SignalPathPanelView
//
// The popover opened from the player's signal-path badge. Shows the whole
// chain - file, processing, engine, device - and ends with the bit-perfect
// verdict, refreshed once a second while open.
//

import AppKit
import SwiftUI

struct SignalPathPanelView: View {
    @ObservedObject var playbackManager: PlaybackManager
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: SignalPathSnapshot?
    @State private var copied = false

    var body: some View {
        signalPathContent
    }

    private var signalPathContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SIGNAL PATH")
                .font(.system(size: 9, weight: .semibold))
                .tracking(1)
                .foregroundColor(.secondary)

            if let snapshot {
                ForEach(snapshot.sections) { section in
                    sectionView(section)
                }

                // Direct mode only: live ring-buffer fill trace (nil in shared).
                if playbackManager.audioPlayer.ringCapacity != nil {
                    RingFillSparkline(playbackManager: playbackManager)
                }

                if let note = snapshot.transportNote {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Divider()

                verdictView(snapshot)

                copyButton(snapshot)

                probeButton
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear(perform: refresh)
        .task {
            // Same defect class as the `let timer` properties elsewhere: an
            // inline Timer.publish in body is recreated on every re-render.
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                catch { return }
                await MainActor.run { refresh() }
            }
        }
    }

    // MARK: - Sections

    private func sectionView(_ section: SignalPathSnapshot.Section) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(section.title.uppercased())
                .font(.system(size: 9, weight: .medium))
                .tracking(0.5)
                .foregroundColor(Color.secondary.opacity(0.7))
            ForEach(section.rows) { row in
                HStack(alignment: .firstTextBaseline) {
                    Text(row.label)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer(minLength: 8)
                    Text(row.value)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .foregroundColor(row.dimmed ? .secondary : .primary)
                }
            }
        }
    }

    // MARK: - Verdict

    private func verdictView(_ snapshot: SignalPathSnapshot) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: snapshot.bitPerfect ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundColor(snapshot.bitPerfect ? .green : .orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(snapshot.bitPerfect ? "BIT-PERFECT" : snapshot.headline.uppercased())
                    .font(.system(size: 11, weight: .semibold))
                if snapshot.bitPerfect {
                    Text("No resampling, no volume math, no EQ between file and DAC.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                } else {
                    ForEach(snapshot.reasons, id: \.self) { reason in
                        // Verbatim: the reasons are raw English diagnostics
                        // from SignalPathReporter, and Xcode cannot derive a
                        // catalog symbol from a bullet-plus-placeholder key.
                        Text(verbatim: "• \(reason)")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Copy report

    private var probeButton: some View {
        Button("Probe DAC rates…") { openDACProbeInSettings() }
            .controlSize(.small)
            .frame(maxWidth: .infinity)
    }

    /// Hands the probe off to Settings instead of swapping this popover's
    /// content. Verifying rates stops playback, which removes the signal badge
    /// this popover is anchored to - an inline probe (and its confirmation)
    /// would vanish mid-sweep. The Settings sheet has no such anchor, so its
    /// stop-confirmation and results stay put.
    private func openDACProbeInSettings() {
        dismiss()
        NotificationCenter.default.post(name: Notification.Name("OpenSettings"), object: nil)
        // Post after the Settings sheet has had a beat to mount GeneralTabView,
        // which listens for this and opens the DAC capabilities sheet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NotificationCenter.default.post(name: Notification.Name("OpenDACProbe"), object: nil)
        }
    }

    private func copyButton(_ snapshot: SignalPathSnapshot) -> some View {
        Button(action: { copy(snapshot) }) {
            Text(copied ? "Copied" : "Copy report")
                .font(.system(size: 11))
                .frame(maxWidth: .infinity)
        }
        .controlSize(.small)
    }

    private func copy(_ snapshot: SignalPathSnapshot) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(snapshot.reportText, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    private func refresh() {
        snapshot = SignalPathReporter.capture(playbackManager)
    }
}