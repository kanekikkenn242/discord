import SwiftUI
import UniformTypeIdentifiers

/// Container file manager ported from the 3105 Files tab: directory browsing,
/// search, sorting, multi-selection, import, new file/folder, rename,
/// copy/cut/paste, replace, inspect and delete.
struct ContainerFilesView: View {
    struct Entry: Identifiable {
        let name: String
        let isDirectory: Bool
        let size: Int
        let modifiedAt: Date
        var id: String { name }
    }

    private enum SortOrder: String, CaseIterable {
        case nameAsc, nameDesc, sizeDesc, dateDesc

        var label: String {
            switch self {
            case .nameAsc: return "A → Z"
            case .nameDesc: return "Z → A"
            case .sizeDesc: return "Size"
            case .dateDesc: return "Modified"
            }
        }
    }

    private enum NamePrompt {
        case createFile
        case createFolder
        case rename(String)
    }

    private struct ClipboardItem {
        let name: String
        let path: String
        let isDirectory: Bool
    }

    let target: PatchTarget
    let allowKernel: Bool

    @Environment(\.t) private var t
    @State private var directory = ""
    @State private var entries: [Entry] = []
    @State private var searchText = ""
    @State private var sortOrder: SortOrder = .nameAsc
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var clipboard: [ClipboardItem] = []
    @State private var clipboardIsCut = false
    @State private var namePrompt: NamePrompt?
    @State private var nameInput = ""
    @State private var relativePath = ""
    @State private var showImporter = false
    @State private var replaceTarget: String?
    @State private var pendingDelete = false
    @State private var note: String?
    @State private var errorText: String?
    @State private var busy = false

    private var visibleEntries: [Entry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = query.isEmpty
            ? entries
            : entries.filter { $0.name.localizedCaseInsensitiveContains(query) }
        switch sortOrder {
        case .nameAsc:
            return filtered.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        case .nameDesc:
            return filtered.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedDescending
            }
        case .sizeDesc:
            return filtered.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.size > $1.size
            }
        case .dateDesc:
            return filtered.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.modifiedAt > $1.modifiedAt
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("container.file.title"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.textSecondary)
                TextField(t("container.file.search"), text: $searchText)
                    .font(.system(size: 11))
                Button("..") { goUp() }
                    .font(.system(size: 11, weight: .semibold))
                    .disabled(busy)
            }

            HStack(spacing: 8) {
                Text(directory.isEmpty ? "/" : directory)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Menu {
                    ForEach(SortOrder.allCases, id: \.self) { order in
                        Button(order.label) { sortOrder = order }
                    }
                } label: {
                    Image(systemName: "arrow.down.circle")
                }
                Button(isSelecting ? t("container.file.done") : t("container.file.select")) {
                    isSelecting.toggle()
                    selectedIDs.removeAll()
                }
                .font(.system(size: 10, weight: .semibold))
                Menu {
                    if !clipboard.isEmpty {
                        Button(t("container.file.paste")) { paste() }
                    }
                    Button(t("container.file.import")) {
                        replaceTarget = nil
                        showImporter = true
                    }
                    Button(t("container.file.newFile")) { present(.createFile) }
                    Button(t("container.file.newFolder")) { present(.createFolder) }
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(busy)
            }

            if isSelecting {
                HStack(spacing: 8) {
                    Button(t("container.file.selectAll")) {
                        selectedIDs = selectedIDs.count == visibleEntries.count
                            ? []
                            : Set(visibleEntries.map(\.id))
                    }
                    .font(.system(size: 10))
                    Button(role: .destructive) { pendingDelete = true } label: {
                        Text(t("container.file.deleteSelected"))
                    }
                    .font(.system(size: 10))
                    .disabled(selectedIDs.isEmpty)
                }
            }

            if visibleEntries.isEmpty {
                Text(t("container.file.empty"))
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary)
            } else {
                VStack(spacing: 2) {
                    ForEach(visibleEntries) { entry in
                        fileRow(entry)
                    }
                }
                .frame(maxHeight: 220)
            }

            Divider()

            TextField(t("container.file.path"), text: $relativePath)
                .font(.system(size: 12, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .autocapitalization(.none)
                .disableAutocorrection(true)

            HStack(spacing: 8) {
                Button(t("container.file.replace")) {
                    replaceTarget = relativePath
                    showImporter = true
                }
                    .disabled(busy || relativePath.isEmpty)
                Button(t("container.file.inspect")) { inspect() }
                    .disabled(busy || relativePath.isEmpty)
            }
            .font(.system(size: 11, weight: .semibold))

            if let note {
                Text("\(t("container.file.note")): \(note)")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.green)
            }
            if let errorText {
                Text(errorText)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.red)
            }
        }
        .appCard(padding: 12)
        .onAppear { load() }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: replaceTarget == nil
        ) { result in
            switch result {
            case .success(let urls):
                importFiles(urls, replacePath: replaceTarget)
                replaceTarget = nil
            case .failure(let error):
                replaceTarget = nil
                errorText = error.localizedDescription
            }
        }
        .alert(t("container.file.rename"), isPresented: renameBinding) {
            TextField("", text: $nameInput)
            Button("Cancel", role: .cancel) { namePrompt = nil }
            Button(t("container.file.rename")) { commitName() }
        } message: {
            Text(t("container.file.renameMessage"))
        }
        .alert(t("container.file.confirm"), isPresented: $pendingDelete) {
            Button(role: .destructive) { deleteSelected() } label: {
                Text(t("container.file.remove"))
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(t("container.file.deleteMessage"))
        }
    }

    private var renameBinding: Binding<Bool> {
        Binding(get: { namePrompt != nil }, set: { if !$0 { namePrompt = nil } })
    }

    private func fileRow(_ entry: Entry) -> some View {
        let path = join(directory, entry.name)
        let isSelected = selectedIDs.contains(entry.id)
        return HStack(spacing: 8) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Theme.green : Theme.textSecondary)
            }
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                .foregroundStyle(entry.isDirectory ? Theme.orange : Theme.textSecondary)
            Text(entry.name)
                .font(.system(size: 11))
                .lineLimit(1)
            Spacer(minLength: 4)
            if !entry.isDirectory {
                Text("\(entry.size) B")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
        .background(isSelected ? Theme.orange.opacity(0.12) : Color.clear)
        .onTapGesture {
            if isSelecting {
                if isSelected { selectedIDs.remove(entry.id) } else { selectedIDs.insert(entry.id) }
            } else if entry.isDirectory {
                directory = path
                searchText = ""
                load()
            } else {
                relativePath = path
            }
        }
        .contextMenu {
            Button(t("container.file.rename")) { present(.rename(entry.name)) }
            Button(t("container.file.copy")) { copySelected([entry], cut: false) }
            Button(t("container.file.cut")) { copySelected([entry], cut: true) }
            if !entry.isDirectory {
                Button(t("container.file.inspect")) { relativePath = path }
            }
            Button(role: .destructive) {
                selectedIDs = [entry.id]
                pendingDelete = true
            } label: {
                Text(t("container.file.remove"))
            }
        }
    }

    private func join(_ dir: String, _ name: String) -> String {
        dir.isEmpty ? name : dir + "/" + name
    }

    private func goUp() {
        let parts = directory.components(separatedBy: "/").filter { !$0.isEmpty }
        directory = parts.dropLast().joined(separator: "/")
        searchText = ""
        load()
    }

    private func present(_ prompt: NamePrompt) {
        namePrompt = prompt
        switch prompt {
        case .createFile: nameInput = "newfile.txt"
        case .createFolder: nameInput = "New Folder"
        case .rename(let name): nameInput = name
        }
    }

    private func commitName() {
        guard let prompt = namePrompt else { return }
        let name = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else {
            errorText = "Invalid name."
            return
        }
        switch prompt {
        case .createFile:
            let path = join(directory, name)
            perform { fileSystem in
                try fileSystem.create(Data(), at: path)
                return "Created \(path)"
            }
        case .createFolder:
            let path = join(directory, name)
            perform { fileSystem in
                try fileSystem.createDirectory(at: path)
                return "Created \(path)"
            }
        case .rename(let old):
            let from = join(directory, old)
            let to = join(directory, name)
            perform { fileSystem in
                try fileSystem.rename(from: from, to: to)
                return "Renamed \(old) → \(name)"
            }
        }
        namePrompt = nil
    }

    private func copySelected(_ items: [Entry], cut: Bool) {
        clipboard = items.map {
            ClipboardItem(name: $0.name, path: join(directory, $0.name), isDirectory: $0.isDirectory)
        }
        clipboardIsCut = cut
        note = "\(items.count) item(s) on clipboard"
    }

    private func paste() {
        guard !clipboard.isEmpty else { return }
        let items = clipboard
        let cut = clipboardIsCut
        perform { fileSystem in
            for item in items {
                let destination = join(directory, item.name)
                if cut {
                    try fileSystem.rename(from: item.path, to: destination)
                } else {
                    try fileSystem.copy(from: item.path, to: destination)
                }
            }
            return "\(items.count) item(s) pasted"
        }
        if cut { clipboard.removeAll() }
    }

    private func deleteSelected() {
        let targets = entries.filter { selectedIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        let paths = targets.map { join(directory, $0.name) }
        perform { fileSystem in
            for path in paths {
                if try fileSystem.exists(path) {
                    try fileSystem.delete(path)
                }
            }
            return "Removed \(paths.count) item(s)"
        }
        selectedIDs.removeAll()
    }

    private func importFiles(_ urls: [URL], replacePath: String?) {
        guard !urls.isEmpty else { return }
        // Security-scoped URLs are only valid during the picker callback, so
        // capture the bytes before the detached backend call starts.
        var payloads: [(name: String, data: Data)] = []
        for url in urls {
            let accessing = url.startAccessingSecurityScopedResource()
            let data = try? Data(contentsOf: url)
            if accessing { url.stopAccessingSecurityScopedResource() }
            guard let data else { continue }
            payloads.append((url.lastPathComponent, data))
        }
        guard !payloads.isEmpty else {
            errorText = "Could not read the selected files."
            return
        }

        let currentDirectory = directory
        if let replacePath, !replacePath.isEmpty, let first = payloads.first {
            perform { fileSystem in
                if try fileSystem.exists(replacePath) {
                    try fileSystem.write(first.data, to: replacePath)
                } else {
                    try fileSystem.create(first.data, at: replacePath)
                }
                let written = try fileSystem.read(replacePath)
                guard written == first.data else {
                    throw PatchServiceError.verificationFailed(replacePath)
                }
                return "Replaced \(replacePath) with \(first.name) (\(first.data.count) B)"
            }
            return
        }

        perform { fileSystem in
            for payload in payloads {
                let path = self.join(currentDirectory, payload.name)
                if try fileSystem.exists(path) {
                    try fileSystem.write(payload.data, to: path)
                } else {
                    try fileSystem.create(payload.data, at: path)
                }
            }
            return "Imported \(payloads.count) file(s)"
        }
    }

    private func inspect() {
        let path = relativePath
        perform { fileSystem in
            guard try fileSystem.exists(path) else {
                throw PatchServiceError.targetMissing(path)
            }
            let data = try fileSystem.read(path)
            return "\(data.count) B · sha256 \(PatchPath.sha256Hex(data).prefix(16))"
        }
    }

    private func load() {
        let path = directory
        Task.detached(priority: .userInitiated) {
            do {
                let found = try PatchRuntime.withFileSystem(
                    target: target, allowKernel: allowKernel
                ) { fileSystem in
                    let entries = fileSystem.entries(in: path)
                    if entries.isEmpty, fileSystem.backendName.hasPrefix("pairing") {
                        // The pairing backend has no directory-list call at all,
                        // so it answers empty and the UI would show "No files
                        // readable in this directory" for a container that is
                        // perfectly fine. Fail loudly instead of pretending.
                        throw PatchServiceError.noAccess(
                            "the pairing backend cannot list files in this container"
                        )
                    }
                    return entries
                }
                await MainActor.run {
                    self.entries = found.map {
                        Entry(name: $0.name, isDirectory: $0.isDirectory,
                              size: $0.size, modifiedAt: $0.modifiedAt)
                    }
                    self.errorText = nil
                }
            } catch {
                await MainActor.run {
                    self.entries = []
                    self.errorText = (error as? PatchServiceError)?.errorDescription
                        ?? error.localizedDescription
                }
            }
        }
    }

    private func perform(_ operation: @escaping (PatchFileSystem) throws -> String) {
        guard !busy else { return }
        busy = true
        note = nil
        errorText = nil
        Task.detached(priority: .userInitiated) {
            do {
                let message = try PatchRuntime.withFileSystem(
                    target: target, allowKernel: allowKernel, operation
                )
                await MainActor.run {
                    self.busy = false
                    self.note = message
                    self.load()
                }
            } catch {
                await MainActor.run {
                    self.busy = false
                    self.errorText = (error as? PatchServiceError)?.errorDescription
                        ?? error.localizedDescription
                }
            }
        }
    }
}
