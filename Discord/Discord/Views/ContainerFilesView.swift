import SwiftUI
import UniformTypeIdentifiers

/// File operations against the selected app container, mirroring the file
/// replacement and removal a 3105 patch project performs. All paths are
/// container-relative; nothing outside the chosen container can be addressed.
struct ContainerFilesView: View {
    let target: PatchTarget
    let allowKernel: Bool

    @Environment(\.t) private var t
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
