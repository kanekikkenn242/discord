import SwiftUI
import UniformTypeIdentifiers

/// A small file browser for the selected app container, with the same three
/// operations a 3105 patch project offers: inspect a file, replace its bytes,
/// or remove it. Everything is container-relative.
struct ContainerFilesView: View {
    struct Entry: Identifiable {
        let name: String
        let isDirectory: Bool
        let size: Int
        var id: String { name }
    }

    let target: PatchTarget
    let allowKernel: Bool

    @Environment(\.t) private var t
    @State private var directory = "Documents"
    @State private var entries: [Entry] = []
    @State private var relativePath = ""
    @State private var showImporter = false
    @State private var pendingDelete = false
    @State private var note: String?
    @State private var errorText: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("container.file.title"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)

            HStack(spacing: 8) {
                Button("..") { goUp() }
                    .font(.system(size: 11, weight: .semibold))
                    .disabled(busy)
                Text(directory.isEmpty ? "/" : directory)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }

            if entries.isEmpty {
                Text(t("container.file.empty"))
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary)
            } else {
                VStack(spacing: 4) {
                    ForEach(entries) { entry in
                        Button { select(entry) } label: {
                            HStack(spacing: 8) {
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
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxHeight: 180)
            }

            Divider()

            TextField(t("container.file.path"), text: $relativePath)
                .font(.system(size: 12, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .autocapitalization(.none)
                .disableAutocorrection(true)

            HStack(spacing: 8) {
                Button(t("container.file.replace")) { showImporter = true }
                    .disabled(busy || relativePath.isEmpty)
                Button(t("container.file.inspect")) { inspect() }
                    .disabled(busy || relativePath.isEmpty)
                Button(role: .destructive) { pendingDelete = true } label: {
                    Text(t("container.file.remove"))
                }
                .disabled(busy || relativePath.isEmpty)
            }
            .font(.system(size: 11, weight: .semibold))

            if let note {
                Text("\(t("container.file.note")): \(note)")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let errorText {
                Text(errorText)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .appCard(padding: 12)
        .onAppear { load() }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                replace(with: url)
            case .failure(let error):
                errorText = error.localizedDescription
            }
        }
        .alert(t("container.file.confirm"), isPresented: $pendingDelete) {
            Button(role: .destructive) { remove() } label: {
                Text(t("container.file.remove"))
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(String(format: t("container.file.confirmMessage"), relativePath))
        }
    }

    private func join(_ dir: String, _ name: String) -> String {
        dir.isEmpty ? name : dir + "/" + name
    }

    private func goUp() {
        let parts = directory.components(separatedBy: "/").filter { !$0.isEmpty }
        directory = parts.dropLast().joined(separator: "/")
        load()
    }

    private func select(_ entry: Entry) {
        let path = join(directory, entry.name)
        if entry.isDirectory {
            directory = path
            load()
        } else {
            relativePath = path
        }
    }

    private func load() {
        let path = directory
        Task.detached(priority: .userInitiated) {
            do {
                let found = try PatchRuntime.withFileSystem(
                    target: target,
                    allowKernel: allowKernel
                ) { fileSystem in
                    fileSystem.entries(in: path)
                }
                await MainActor.run {
                    self.entries = found.map {
                        Entry(name: $0.name, isDirectory: $0.isDirectory, size: $0.size)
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

    private func replace(with url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        guard let data = try? Data(contentsOf: url) else {
            errorText = "Could not read the selected file."
            return
        }
        let path = relativePath
        run { fileSystem in
            if try fileSystem.exists(path) {
                try fileSystem.write(data, to: path)
            } else {
                try fileSystem.create(data, at: path)
            }
            let written = try fileSystem.read(path)
            guard written == data else {
                throw PatchServiceError.verificationFailed(path)
            }
            return "\(data.count) B written to \(path)"
        }
    }

    private func inspect() {
        let path = relativePath
        run { fileSystem in
            guard try fileSystem.exists(path) else {
                throw PatchServiceError.targetMissing(path)
            }
            let data = try fileSystem.read(path)
            return "\(data.count) B · sha256 \(PatchPath.sha256Hex(data).prefix(16))"
        }
    }

    private func remove() {
        let path = relativePath
        run { fileSystem in
            guard try fileSystem.exists(path) else {
                throw PatchServiceError.targetMissing(path)
            }
            try fileSystem.delete(path)
            if try fileSystem.exists(path) {
                throw PatchServiceError.verificationFailed(path)
            }
            return "Removed \(path)"
        }
        load()
    }

    private func run(_ operation: @escaping (PatchFileSystem) throws -> String) {
        guard !busy else { return }
        busy = true
        note = nil
        errorText = nil
        Task.detached(priority: .userInitiated) {
            do {
                let message = try PatchRuntime.withFileSystem(
                    target: target,
                    allowKernel: allowKernel,
                    operation
                )
                await MainActor.run {
                    self.busy = false
                    self.note = message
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
