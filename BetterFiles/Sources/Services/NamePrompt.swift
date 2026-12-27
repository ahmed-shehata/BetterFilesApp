import UIKit

/// The questions shown when names are taken.
@MainActor
enum NamePrompt {
    private enum Answer { case all(NameChoice), each, stop }

    static func ask(_ conflicts: [NameConflict], job: TransferJob) async -> [String: NameChoice]? {
        let folder = job.destinationName ?? URL(fileURLWithPath: job.destinationFolder).lastPathComponent
        let onServer = job.operation == .upload
        if conflicts.count > 1 {
            switch await askAll(conflicts, folder: folder, onServer: onServer, others: job.sources.count > conflicts.count) {
            case .all(let choice): return Dictionary(conflicts.map { ($0.source, choice) }, uniquingKeysWith: { first, _ in first })
            case .stop: return nil
            case .each: break
            }
        }
        var choices: [String: NameChoice] = [:]
        for conflict in conflicts {
            guard case .all(let choice) = await askOne(conflict, folder: folder, onServer: onServer, canSkip: job.sources.count > 1) else { return nil }
            choices[conflict.source] = choice
        }
        return choices
    }

    private static func askAll(_ conflicts: [NameConflict], folder: String, onServer: Bool, others: Bool) async -> Answer {
        let files = conflicts.contains { $0.kind == .file }
        let folders = conflicts.contains { $0.kind == .folder }
        var options: [AlertPresenter.Option<Answer>] = []
        var message: [String] = []
        if files || folders {
            options.append(.init(files ? "Replace All" : "Merge All", .all(.replace), style: onServer ? .destructive : .default))
            if folders { message.append(mergeText) }
            message.append(oldFilesText(onServer))
            if conflicts.contains(where: { $0.kind == .different }) { message.append("Items that can't be replaced are kept next to the old ones.") }
        }
        options.append(.init("Keep Both", .all(.keepBoth), isPreferred: true))
        if others { options.append(.init("Skip These", .all(.skip))) }
        options.append(.init("Decide for Each", .each))
        options.append(.init("Stop", .stop, style: .cancel))
        return await AlertPresenter.choose(title: "\(conflicts.count) items already exist in “\(folder)”",
                                           message: message.joined(separator: " "), options: options)
    }

    private static func askOne(_ conflict: NameConflict, folder: String, onServer: Bool, canSkip: Bool) async -> Answer {
        var options: [AlertPresenter.Option<Answer>] = []
        var message = ""
        switch conflict.kind {
        case .file:
            options.append(.init("Replace", .all(.replace), style: onServer ? .destructive : .default))
            message = [line("Old", conflict.oldSize, conflict.oldDate), line("New", conflict.newSize, conflict.newDate), "", oldFilesText(onServer)]
                .compactMap { $0 }.joined(separator: "\n")
        case .folder:
            options.append(.init("Merge", .all(.replace), style: onServer ? .destructive : .default))
            message = "\(mergeText) \(oldFilesText(onServer))"
        case .different:
            message = "It can't be replaced, because the two are different kinds of items."
        }
        options.append(.init("Keep Both", .all(.keepBoth), isPreferred: true))
        if canSkip { options.append(.init("Skip", .all(.skip))) }
        options.append(.init("Stop", .stop, style: .cancel))
        return await AlertPresenter.choose(title: "“\(conflict.name)” already exists in “\(folder)”", message: message, options: options)
    }

    private static let mergeText = "Merging folders adds the new files and replaces the ones with the same name."

    private static func oldFilesText(_ onServer: Bool) -> String {
        onServer ? "Replaced files are deleted from the server for good." : "Replaced files go to Recently Deleted."
    }

    private static func line(_ label: String, _ size: Int64?, _ date: Date?) -> String? {
        let parts = [size.map { Format.size($0) }, date.map { Format.date($0) }].compactMap { $0 }
        return parts.isEmpty ? nil : "\(label): \(parts.joined(separator: ", "))"
    }
}
