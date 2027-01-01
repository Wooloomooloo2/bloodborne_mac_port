// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// The character editor: its own window, opened from Saves & Folders. It moves a character's stat
// points (a respec) or changes them, in the save file itself; the format and what the game does
// with an edited save are in launcher/Model/CharacterSave.swift and docs/FINDINGS.md. The game
// must not be running (it holds the character in memory and writes it over the file), and the
// save folder is backed up before the first change.
import AppKit
import SwiftUI

/// The window: one, refreshed whenever it becomes key (the game may have saved meanwhile).
@MainActor
final class CharacterWindow: NSObject, NSWindowDelegate {
    private static var shared: CharacterWindow?
    private let window: NSWindow
    private let model: CharacterModel

    private init(launcher: LauncherModel) {
        model = CharacterModel(launcher: launcher)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: CharacterView.size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Character Editor"
        window.contentMinSize = CharacterView.size
        window.contentView = NSHostingView(rootView: CharacterView(model: model, launcher: launcher))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
    }

    static func show(launcher: LauncherModel) {
        let controller = shared ?? CharacterWindow(launcher: launcher)
        shared = controller
        controller.window.makeKeyAndOrderFront(nil)
    }

    /// The game started: nothing can be saved until it ends.
    static func hide() { shared?.window.orderOut(nil) }

    func windowDidBecomeKey(_ notification: Notification) { model.refresh() }
}

/// The window's state: the save folder's characters, the one being edited and its changes.
@MainActor
final class CharacterModel: ObservableObject {
    let launcher: LauncherModel
    @Published private(set) var slots: [CharacterSlot] = []
    @Published private(set) var edit: CharacterEdit?
    @Published private(set) var message: String?
    @Published private(set) var problem: String?
    @Published private(set) var saving = false
    @Published var selection: CharacterSlot.ID? {
        didSet { if selection != oldValue { startEdit() } }
    }
    /// What this window last wrote to each file: no second backup while a file is still that.
    private var lastWritten: [CharacterSlot.ID: Data] = [:]

    init(launcher: LauncherModel) { self.launcher = launcher }

    var slot: CharacterSlot? { slots.first { $0.id == selection } }

    /// Reads the save folder again. Changes not yet saved stay when their character's file is
    /// still the one they were made on.
    func refresh() {
        guard !saving else { return }
        let before = slot
        slots = CharacterFiles.slots(saveFolder: launcher.saveDir)
        if slot == nil { selection = slots.first?.id }
        if let before, let now = slot, before.id == now.id, before.data != now.data {
            startEdit()
            message = "The save changed (the game saved): the values were read again."
        }
    }

    private func startEdit() {
        // (The respec switch is the window's, not one character's: it stays as it was set.)
        let keepLevel = edit?.keepLevel ?? true
        edit = slot.map {
            var edit = CharacterEdit($0.character.stats)
            edit.keepLevel = keepLevel
            return edit
        }
        message = nil
        problem = nil
    }

    func set(_ stat: CharacterStat, _ value: Int) {
        edit?.set(stat, value)
        message = nil
    }

    func setKeepLevel(_ keep: Bool) { edit?.keepLevel = keep }

    func revert() { startEdit() }

    func save() {
        guard let slot, let edit, edit.canSave, !saving else { return }
        saving = true
        (message, problem) = (nil, nil)
        let stats = edit.stats
        let (saves, backups, version) = launcher.editBackup
        let needsBackup = lastWritten[slot.id] != slot.data
        Task {
            let result = await Task.detached { () -> Result<CharacterSlot, Error> in
                Result {
                    if GameRunner.isGameRunning { throw CharacterSaveError.gameRunning }
                    if needsBackup {
                        try SaveBackup.backUp(saveFolder: saves, backups: backups, reason: .edit, version: version)
                    }
                    return try CharacterFiles.write(stats, to: slot)
                }
            }.value
            saving = false
            switch result {
            case let .success(written):
                lastWritten[written.id] = written.data
                refresh()
                startEdit()
                message = needsBackup ? "Saved. The saves were backed up first (Saves & Folders)." : "Saved."
            case let .failure(error):
                refresh()
                problem = error.localizedDescription
            }
            launcher.refreshBackups()
        }
    }
}

struct CharacterView: View {
    static let size = CGSize(width: 480, height: 700)

    @ObservedObject var model: CharacterModel
    @ObservedObject var launcher: LauncherModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Character") {
                    if model.slots.isEmpty {
                        Text("No character found in \(launcher.saveDir.path).")
                            .foregroundStyle(.secondary).textSelection(.enabled)
                    } else {
                        Picker("Character", selection: $model.selection) {
                            ForEach(model.slots) { slot in
                                Text("\(slot.character.name) (level \(slot.character.level), slot \(slot.index + 1))")
                                    .tag(Optional(slot.id))
                            }
                        }
                        .disabled(model.edit?.changed == true)
                        .help(model.edit?.changed == true ? "Save or revert the changes first" : "")
                    }
                }
                if let slot = model.slot, let edit = model.edit {
                    Section("Stats") {
                        ForEach(CharacterStat.allCases) { stat in
                            StatRow(stat: stat, value: edit.stats[stat], original: edit.original[stat], range: edit.range(stat)) {
                                model.set(stat, $0)
                            }
                        }
                    }
                    Section("Result") {
                        result("Level", old: slot.character.level, new: edit.stats.level)
                        result("Health, before runes", old: slot.character.health.base,
                               new: edit.stats[.vitality] == edit.original[.vitality] ? slot.character.health.base
                                   : CharacterCurves.health(vitality: edit.stats[.vitality]))
                        result("Stamina, before runes", old: slot.character.stamina.base,
                               new: edit.stats[.endurance] == edit.original[.endurance] ? slot.character.stamina.base
                                   : CharacterCurves.stamina(endurance: edit.stats[.endurance]))
                        Toggle("Keep the level (respec)", isOn: Binding(get: { edit.keepLevel }, set: model.setKeepLevel))
                        Text(edit.keepLevel
                             ? "Points only move between stats: the level stays \(edit.original.level)."
                             : "The level follows the stats. Online, the game matches players by level, so a changed level also changes who this character meets.")
                            .font(.caption).foregroundStyle(.secondary)
                        if slot.character.level != edit.original.level {
                            caution("The save's level (\(slot.character.level)) is not what its stats add up to (\(edit.original.level)). Saving a change sets it right.")
                        }
                        if !slot.character.matchesCurves {
                            caution("This character's health or stamina is not what the game's own tables give for its stats (a mod that changes them?). A change to Vitality or Endurance writes the game's standard values.")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack(spacing: 12) {
                status
                Spacer()
                Button("Revert", action: model.revert).disabled(model.edit?.changed != true || model.saving)
                Button(model.saving ? "Saving…" : "Save", action: model.save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.edit?.canSave != true || model.saving || launcher.running)
            }
            .padding(12)
        }
        .frame(minWidth: CharacterView.size.width, minHeight: CharacterView.size.height)
    }

    @ViewBuilder private var status: some View {
        if launcher.running {
            Text("Bloodborne is running: quit it to save a change.").font(.caption).foregroundStyle(.secondary)
        } else if let problem = model.problem {
            Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled)
        } else if let problem = model.edit?.problem {
            Text(problem).font(.caption).foregroundStyle(.secondary)
        } else if let message = model.message {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func result(_ title: String, old: Int, new: Int) -> some View {
        LabeledContent(title) {
            Text(old == new ? "\(old)" : "\(old) → \(new)").monospacedDigit()
                .foregroundStyle(old == new ? .secondary : .primary)
        }
    }

    private func caution(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.orange)
    }
}

/// One stat: its value in a field with a stepper, and what it was when it changed.
private struct StatRow: View {
    let stat: CharacterStat
    let value: Int
    let original: Int
    let range: ClosedRange<Int>
    let set: (Int) -> Void

    var body: some View {
        LabeledContent(stat.label) {
            HStack(spacing: 8) {
                if value != original {
                    Text("was \(original)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                TextField("", value: Binding(get: { value }, set: set), format: .number)
                    .labelsHidden().multilineTextAlignment(.trailing).frame(width: 48).monospacedDigit()
                Stepper("", value: Binding(get: { value }, set: set), in: range).labelsHidden()
            }
        }
    }
}
