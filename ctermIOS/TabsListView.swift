import SwiftUI

struct TabsListView: View {
    let host: MuxPeerHost

    @State private var tabs: [HostTabSummary] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadTask: Task<Void, Never>?
    @State private var selectedTab: HostTabSummary?

    var body: some View {
        List {
            if let errorMessage, !errorMessage.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(TspIosPalette.error)
                        Button("Retry") {
                            triggerLoad()
                        }
                        .font(.footnote.weight(.semibold))
                    }
                }
            }

            if isLoading && tabs.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Connecting to \(host.name)…")
                        .foregroundStyle(.secondary)
                }
            } else if tabs.isEmpty && errorMessage == nil {
                ContentUnavailableView(
                    "No Open Tabs",
                    systemImage: "macwindow",
                    description: Text("\(host.name) has no active terminal tabs.")
                )
            } else {
                Section("Tabs") {
                    ForEach(tabs) { tab in
                        Button {
                            cancelLoad()
                            selectedTab = tab
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tab.title)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(tab.paneIDs.count == 1 ? "1 pane" : "\(tab.paneIDs.count) panes")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .navigationTitle(host.name)
        .navigationDestination(item: $selectedTab) { tab in
            PanePagerView(
                host: host,
                initialTabID: tab.id,
                initialPaneID: tab.focusedPaneID
            )
        }
        .refreshable {
            await loadTabs()
        }
        .onAppear {
            if selectedTab == nil {
                triggerLoad()
            }
        }
        .onDisappear {
            cancelLoad()
        }
    }

    private func triggerLoad() {
        cancelLoad()
        loadTask = Task {
            await loadTabs()
        }
    }

    private func loadTabs() async {
        isLoading = true
        errorMessage = nil
        do {
            let fetched = try await MuxControlBrowser.listWorkspace(host: host)
            guard !Task.isCancelled else { return }
            tabs = fetched
            isLoading = false
        } catch is CancellationError {
            isLoading = false
        } catch CtermNetError.cancelled {
            isLoading = false
        } catch {
            guard !Task.isCancelled else { return }
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    private func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
    }
}
