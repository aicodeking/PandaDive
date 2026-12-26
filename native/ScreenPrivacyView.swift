import AppKit
import SwiftUI

struct ScreenPrivacyView: View {
    @State private var policy = ScreenPrivacy.load()
    @State private var apps: [String: String] = [:]
    @State private var search = ""
    @State private var words = ""
    @State private var expanded = false

    private var selected: Set<String> { policy.onlySelected ? policy.allowed : policy.blocked }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Private windows are hidden from screen captures. PandaDive won’t click or type in them.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Picker("Apps", selection: $policy.onlySelected) {
                    Text("Block these apps").tag(false)
                    Text("Only these apps").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented)
                Text(policy.onlySelected ? "Only checked apps are visible." : "Checked apps are private.")
                    .font(.system(size: 12, weight: .medium))
                TextField("Find an app or bundle ID", text: $search)
                    .textFieldStyle(.roundedBorder)
                appList
                Divider()
                Text("Hide browser windows with these title words")
                TextField("Separate words or phrases with commas", text: $words)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: words) {
                        policy.titleWords = words.split(separator: ",").map {
                            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        }.filter { !$0.isEmpty }
                    }
                Text("Title matching is unreliable. A banking page may have a generic title, and some browsers aren’t recognized. Block the entire browser for sensitive sites.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Toggle("Let Local Model see and control private windows", isOn: $policy.exemptLocal)
                    .toggleStyle(.switch).controlSize(.small)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
        } label: {
            HStack {
                Label("Private windows", systemImage: "eye.slash").fontWeight(.semibold)
                Spacer()
                Text(policy.onlySelected ? "Only \(selected.count) allowed" : "\(selected.count) blocked")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 13, weight: .medium))
        .onAppear { words = policy.titleWords.joined(separator: ", ") }
        .onChange(of: policy) { policy.save() }
        .task(id: expanded) {
            guard expanded else { return }
            var names = await Task.detached(priority: .utility) { Self.installedApps() }.value
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
                if let id = app.bundleIdentifier, let name = app.localizedName { names[id] = name }
            }
            apps = names
        }
    }

    private var appList: some View {
        let names = ScreenPrivacy.defaults.merging(apps) { _, name in name }
        let ids = Set(names.keys).union(selected).filter {
            search.isEmpty || $0.localizedCaseInsensitiveContains(search) ||
                names[$0]?.localizedCaseInsensitiveContains(search) == true
        }.sorted { (names[$0] ?? $0).localizedStandardCompare(names[$1] ?? $1) == .orderedAscending }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if ids.isEmpty { Text("No matching apps").foregroundStyle(.secondary) }
                ForEach(ids, id: \.self) { id in
                    Toggle(isOn: selection(id)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: names[id] ?? id)
                            Text(verbatim: id).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        .lineLimit(1).truncationMode(.middle)
                    }
                    .toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(8)
        }
        .frame(height: 168)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func selection(_ id: String) -> Binding<Bool> {
        Binding(get: { selected.contains(id) }, set: { checked in
            var updated = selected
            if checked { updated.insert(id) } else { updated.remove(id) }
            if policy.onlySelected { policy.allowed = updated } else { policy.blocked = updated }
        })
    }

    nonisolated private static func installedApps() -> [String: String] {
        let fm = FileManager.default
        let roots = fm.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
        var names: [String: String] = [:]
        for root in roots + [URL(fileURLWithPath: "/System/Library/CoreServices/Applications")] {
            guard let files = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files where url.pathExtension.lowercased() == "app" {
                if let id = Bundle(url: url)?.bundleIdentifier {
                    names[id] = url.deletingPathExtension().lastPathComponent
                }
            }
        }
        return names
    }
}
