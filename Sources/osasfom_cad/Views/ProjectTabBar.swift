import SwiftUI
import osasfom_cadCore

/// The row of open projects across the top of the window.
struct ProjectTabBar: View {
    @ObservedObject var workspace: ProjectWorkspace
    let activate: (ProjectTab) -> Void
    let close: (ProjectTab) -> Void
    let addTab: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(workspace.tabs) { tab in
                            item(for: tab)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .onChange(of: workspace.activeTabID) { id in
                    proxy.scrollTo(id)
                }
            }

            Button(action: addTab) {
                Image(systemName: "plus")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .help("Open a new tab")
            .accessibilityLabel("New Tab")
        }
        .frame(height: 34)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    @ViewBuilder
    private func item(for tab: ProjectTab) -> some View {
        let isActive = tab.id == workspace.activeTabID
        if let document = tab.document {
            ProjectTabLabel(
                document: document,
                isActive: isActive,
                activate: { activate(tab) },
                close: { close(tab) }
            )
        } else {
            TabLabel(
                title: "Welcome",
                help: "Start or open a project",
                isEdited: false,
                isActive: isActive,
                activate: { activate(tab) },
                close: { close(tab) }
            )
        }
    }
}

/// Watches the document, so the name and the unsaved mark follow it.
private struct ProjectTabLabel: View {
    @ObservedObject var document: CADDocument
    let isActive: Bool
    let activate: () -> Void
    let close: () -> Void

    var body: some View {
        TabLabel(
            title: document.displayName,
            // The path tells two files with the same name apart.
            help: document.fileURL?.path ?? "Not saved yet",
            isEdited: document.hasUnsavedChanges,
            isActive: isActive,
            activate: activate,
            close: close
        )
    }
}

private struct TabLabel: View {
    let title: String
    let help: String
    let isEdited: Bool
    let isActive: Bool
    let activate: () -> Void
    let close: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 2) {
            Button(action: close) {
                // As in a window's close button, a dot stands for unsaved
                // changes until the pointer is over it.
                Image(systemName: isEdited && !isHovering ? "circle.fill" : "xmark")
                    .font(.system(size: isEdited && !isHovering ? 7 : 9, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(.secondary)
            .opacity(isEdited || isActive || isHovering ? 1 : 0)
            .help("Close tab")
            .accessibilityLabel("Close \(title)")

            Button(action: activate) {
                Text(title)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .frame(minWidth: 60, maxWidth: 200)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.trailing, 10)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .help(help)
            .accessibilityLabel(isEdited ? "\(title), edited" : title)
            .accessibilityAddTraits(isActive ? .isSelected : [])
        }
        .buttonStyle(.plain)
        .padding(.leading, 5)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(background)
        )
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Close Tab", action: close)
        }
    }

    private var background: Color {
        if isActive { return Color(nsColor: .controlBackgroundColor) }
        return isHovering ? Color.secondary.opacity(0.14) : .clear
    }
}
