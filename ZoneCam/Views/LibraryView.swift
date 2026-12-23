import AVKit
import SwiftUI

struct LibraryView: View {
    private enum Filter: String, CaseIterable, Identifiable {
        case all = "All", picks = "Picks", raw = "RAW", flagged = "Flagged"
        var id: String { rawValue }

        func keeps(_ shot: Shot) -> Bool {
            switch self {
            case .all: true
            case .picks: shot.isPicked
            case .raw: shot.isRAW
            case .flagged: shot.flag != nil
            }
        }
    }

    @EnvironmentObject private var store: ShotStore
    @Environment(\.dismiss) private var dismiss
    @State private var filter = Filter.all
    @State private var selectedID: Shot.ID?
    @State private var confirmsDelete = false

    private var visible: [Shot] { store.shots.filter(filter.keeps) }
    private var selected: Shot? { visible.first { $0.id == selectedID } ?? visible.first }

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(Filter.allCases) { item in ToggleTile(title: item.rawValue, isOn: filter == item) { filter = item } }
                }
                .padding(.horizontal, 12)
                if visible.isEmpty {
                    ContentUnavailableView(filter == .all ? "No shots yet" : "Nothing here", systemImage: "photo.on.rectangle",
                                           description: Text(filter == .all ? "Photos and videos you take in ZoneCam appear here." : "No shots match this filter."))
                } else {
                    grid
                }
                if let selected { details(selected) }
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Camera") { dismiss() } } }
        }
        .foregroundStyle(Theme.text)
        .tint(Theme.manual)
        // Pins the shot on show, so a newly saved one does not take its place.
        .onChange(of: selected?.id, initial: true) { selectedID = selected?.id }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 4)], spacing: 4) {
                ForEach(visible) { shot in
                    Button { selectedID = shot.id } label: { cell(shot) }
                        .buttonStyle(.plain)
                        .accessibilityLabel([shot.title, shot.flag?.rawValue, shot.isPicked ? "picked" : nil].compactMap { $0 }.joined(separator: ", "))
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func cell(_ shot: Shot) -> some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay { ShotThumbnail(url: store.thumbnailURL(for: shot)) }
            .overlay(alignment: .topLeading) {
                if shot.isPicked {
                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(Theme.background)
                        .frame(width: 24, height: 24).background(Theme.manual, in: RoundedRectangle(cornerRadius: 4)).padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let tag = shot.flag?.rawValue ?? (shot.details.isMerged ? "HDR" : shot.isVideo ? "Video" : nil) {
                    Text(tag).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(.black).background(shot.flag == nil ? Theme.text : Theme.warning, in: RoundedRectangle(cornerRadius: 3)).padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay { if shot.id == selected?.id { RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.manual, lineWidth: 3) } }
    }

    private func details(_ shot: Shot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(shot.title).font(.headline)
                Spacer()
                Text(shot.details.isMerged ? "Merged HDR" : shot.details.format).font(.subheadline).foregroundStyle(Theme.quiet)
            }
            Text(exposure(shot)).font(.subheadline.monospacedDigit())
            HStack(spacing: 8) {
                ToggleTile(title: shot.isPicked ? "Picked" : "Pick", isOn: shot.isPicked, background: Theme.raised) { store.update(shot.id) { $0.isPicked.toggle() } }
                ShareLink(item: store.url(for: shot)) { icon("square.and.arrow.up") }.accessibilityLabel("Share")
                Button { confirmsDelete = true } label: { icon("trash") }.accessibilityLabel("Delete")
                NavigationLink {
                    if shot.isVideo { MovieView(url: store.url(for: shot)) } else { DevelopView(shot: shot, url: store.url(for: shot)) }
                } label: {
                    Text(shot.isVideo ? "Play" : "Develop").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(Theme.background).background(Theme.manual, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(Theme.panel.ignoresSafeArea(edges: .bottom))
        .confirmationDialog("Delete \(shot.title) from ZoneCam?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { store.delete(shot) }
        } message: {
            Text("If it was also saved to Photos, that copy stays.")
        }
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).frame(width: 48, height: 44).background(Theme.raised, in: RoundedRectangle(cornerRadius: 6))
    }

    private func exposure(_ shot: Shot) -> String {
        let details = shot.details
        var parts = [Readout.shutter(details.shutter), "ISO " + Readout.iso(details.iso), details.lens, Readout.kelvin(details.kelvin)]
        if let ev = details.bracketEV { parts.append(Readout.ev(ev) + " EV") }
        return parts.filter { !$0.isEmpty }.joined(separator: "   ")
    }
}

struct ShotThumbnail: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Theme.panel
            if let image { Image(uiImage: image).resizable().scaledToFill() }
        }
        .task(id: url) {
            let url = self.url
            image = await Task.detached { UIImage(contentsOfFile: url.path) }.value
        }
    }
}

private struct MovieView: View {
    @State private var player: AVPlayer

    init(url: URL) { _player = State(initialValue: AVPlayer(url: url)) }

    var body: some View {
        VideoPlayer(player: player)
            .ignoresSafeArea(edges: .bottom)
            .onAppear {
                try? AVAudioSession.sharedInstance().setCategory(.playback)
                player.play()
            }
            .onDisappear { player.pause() }
    }
}
