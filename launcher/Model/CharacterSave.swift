// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// The character editor's model (launcher/App/CharacterWindow.swift): reads a character's stats
// out of a save slot and writes changed ones back. The format is in docs/FINDINGS.md
// ("2026-12-30: the save's stat block"); every offset here was read from saves the game wrote.
import Foundation

/// The six stats, in the save's order.
enum CharacterStat: Int, CaseIterable, Identifiable {
    case vitality, endurance, strength, skill, bloodtinge, arcane

    var id: Int { rawValue }

    var label: String {
        ["Vitality", "Endurance", "Strength", "Skill", "Bloodtinge", "Arcane"][rawValue]
    }

    /// The lowest value any of the game's nine origins starts with (CharaInitParam rows 3000 to
    /// 3008); the game itself never lowers a stat.
    var minimum: Int { [7, 8, 9, 9, 5, 6][rawValue] }

    static let maximum = 99

    /// The stat's word, from the block's start (Vitality). The gap after Endurance is a stat the
    /// game does not use.
    var offset: Int { [0x00, 0x08, 0x18, 0x20, 0x28, 0x30][rawValue] }
}

struct CharacterStats: Equatable {
    /// One value per CharacterStat.
    var values: [Int]

    init(_ values: [Int]) {
        precondition(values.count == CharacterStat.allCases.count)
        self.values = values
    }

    subscript(stat: CharacterStat) -> Int {
        get { values[stat.rawValue] }
        set { values[stat.rawValue] = newValue }
    }

    var total: Int { values.reduce(0, +) }

    /// The game's level: each origin's stats add up to its starting level + 50, and a level is
    /// one point.
    var level: Int { total - CharacterStats.levelOffset }

    static let levelOffset = 50
}

/// What the game derives from a stat and keeps in the save. Loading a save, the game works out the
/// maximum from the stored base and the equipped runes, but takes the base as it is (measured:
/// FINDINGS), so an edit has to write the base.
enum CharacterCurves {
    /// The game's curve form (CalcCorrectGraph): between two stages the value grows with
    /// ratio^exponent, or 1 - (1 - ratio)^-exponent for a negative exponent; fractions are dropped.
    static func graph(_ x: Int, stages: [Double], values: [Double], exponents: [Double]) -> Int {
        let x = min(max(Double(x), stages[0]), stages[stages.count - 1])
        for i in 0 ..< stages.count - 1 where x <= stages[i + 1] {
            let ratio = (x - stages[i]) / (stages[i + 1] - stages[i])
            let growth = exponents[i] > 0 ? pow(ratio, exponents[i]) : 1 - pow(1 - ratio, -exponents[i])
            return Int((values[i] + (values[i + 1] - values[i]) * growth).rounded(.down))
        }
        return Int(values[values.count - 1])
    }

    /// Base health (CalcCorrectGraph row 100). Saves: 9 → 552, 50 → 1500, 99 → 1900.
    static func health(vitality: Int) -> Int {
        graph(vitality, stages: [1, 15, 30, 50, 99], values: [400, 682, 1100, 1500, 1900], exponents: [1.1, 1.2, -1.2, -1.1])
    }

    /// The triple between health and stamina: a bar the game does not show (CalcCorrectGraph row
    /// 101, by Endurance). Saves: 14 → 97, 50 → 325, 99 → 450.
    static func reserve(endurance: Int) -> Int {
        graph(endurance, stages: [1, 15, 40, 60, 99], values: [0, 106, 280, 360, 450], exponents: [1.1, 1.2, -1.2, -1.1])
    }

    /// Base stamina for Endurance 8 to 40. Not in the game's tables (nor a table in its code): from
    /// the per-level gains players have published, which agree with the saves (14 → 98) and with
    /// each other. 9 and 10 are the one line through 8, 11, 12, 13, 14 and 15 (88.4 + 1.75 a level).
    private static let staminaTo40 = [88, 90, 91, 93, 95, 97, 98, 100, 102, 104, 106, 108, 110, 112, 115, 117, 119, 121,
                                      124, 126, 129, 131, 133, 136, 139, 141, 144, 146, 149, 152, 154, 157, 160]

    /// Base stamina. Above 40: ten more points spread evenly to 99 (saves: 50 → 161, 99 → 170).
    /// Below 8 (no origin starts there) the low line carries on.
    static func stamina(endurance: Int) -> Int {
        let endurance = min(max(endurance, 1), CharacterStat.maximum)
        if endurance > 40 { return 160 + 10 * (endurance - 40) / 59 }
        if endurance >= 8 { return staminaTo40[endurance - 8] }
        return Int((88.4 + 1.75 * Double(endurance - 8)).rounded(.down))
    }
}

/// A bar's three words: what is left, the maximum with runes, and the base from the stat.
struct CharacterBar: Equatable {
    var current: Int
    var maximum: Int
    var base: Int

    /// The bar for a new base: the maximum keeps its share over the base (the runes; the game
    /// works it out again when it loads the save), a full bar stays full, and a part-full one
    /// keeps what it has, up to the new maximum.
    func rebased(_ newBase: Int) -> CharacterBar {
        let newMaximum = base > 0 ? max(newBase * maximum / base, 1) : newBase
        return CharacterBar(current: current >= maximum ? newMaximum : min(current, newMaximum),
                            maximum: newMaximum, base: newBase)
    }
}

/// A character as its save slot holds it.
struct Character: Equatable {
    var name: String
    var stats: CharacterStats
    /// As stored (the game's is stats.level; another editor may have left something else).
    var level: Int
    var health: CharacterBar
    var reserve: CharacterBar
    var stamina: CharacterBar
    var insight: Int
    var echoes: Int

    /// The stored bases are the ones this file's curves give for the stats: an edit will write
    /// what the game would. False for a character from a changed game (a mod's stat tables).
    var matchesCurves: Bool {
        health.base == CharacterCurves.health(vitality: stats[.vitality])
            && stamina.base == CharacterCurves.stamina(endurance: stats[.endurance])
    }
}

enum CharacterSaveError: Error, Equatable, LocalizedError {
    /// A slot nothing was saved to.
    case empty
    /// No stat block where the format has it (or more than one).
    case notFound(Int)
    case outOfRange(String)
    /// The file is not what was read when the editor opened it.
    case changedOnDisk
    case gameRunning
    case verifyFailed

    var errorDescription: String? {
        switch self {
        case .empty: "This slot has no character."
        case .notFound(0): "This save has no character data in the place the editor knows. Nothing was changed."
        case .notFound: "This save has more than one block that looks like the character. Nothing was changed."
        case let .outOfRange(what): "\(what) is out of range. Nothing was changed."
        case .changedOnDisk: "The save changed since the editor read it (the game saved?). It was read again: check the values and save once more."
        case .gameRunning: "Bloodborne is running: it would write its own copy over the change. Quit the game first."
        case .verifyFailed: "The save did not read back as written. Restore the backup made just before (Saves & Folders)."
        }
    }
}

/// One save slot's bytes: finding, reading and changing the stat block.
enum CharacterSave {
    static let slotCount = 10
    static let summaryName = "userdata0010"
    static func slotName(_ index: Int) -> String { String(format: "userdata%04d", index) }

    /// Name: UTF-16, up to 16 characters and the end mark.
    static let nameUnits = 17
    static let maxLevel = CharacterStat.allCases.count * CharacterStat.maximum - CharacterStats.levelOffset

    /// Words of the block, from Vitality's.
    enum Field {
        static let health = -0x2c
        static let reserve = -0x20
        static let stamina = -0x10
        static let insight = 0x44
        static let level = 0x50
        static let echoes = 0x54
        static let name = 0x68
        /// Always zero in the block: between the bars, between the stats and after them.
        static let zeros = [-0x14, -0x04, 0x04, 0x0c, 0x10, 0x14, 0x1c, 0x24, 0x2c, 0x34]
        static let first = health
        static let end = name + 2 * nameUnits
    }

    static func word(_ data: Data, _ offset: Int) -> Int {
        let i = data.startIndex + offset
        return Int(data[i]) | Int(data[i + 1]) << 8 | Int(data[i + 2]) << 16 | Int(data[i + 3]) << 24
    }

    static func setWord(_ data: inout Data, _ offset: Int, _ value: Int) {
        let i = data.startIndex + offset
        let v = UInt32(clamping: value)
        data[i] = UInt8(v & 0xff)
        data[i + 1] = UInt8(v >> 8 & 0xff)
        data[i + 2] = UInt8(v >> 16 & 0xff)
        data[i + 3] = UInt8(v >> 24)
    }

    static func isEmpty(_ data: Data) -> Bool { data.count < 0x60 || !data.prefix(0x60).contains { $0 != 0 } }

    /// Where the slot's own data is: the header's first section (offset at 0x0c, length at 0x10).
    /// The file's fixed size is longer than that, and the rest can hold an older copy of the block.
    static func mainSection(_ data: Data) -> Range<Int> {
        let (start, length) = (word(data, 0x0c), word(data, 0x10))
        guard start >= 0x14, length > 0, start + length <= data.count else { return 0 ..< data.count }
        return start ..< start + length
    }

    private static func bar(_ data: Data, _ offset: Int) -> CharacterBar {
        CharacterBar(current: word(data, offset), maximum: word(data, offset + 4), base: word(data, offset + 8))
    }

    private static func isBlock(_ data: Data, at o: Int) -> Bool {
        for stat in CharacterStat.allCases where !(1 ... CharacterStat.maximum).contains(word(data, o + stat.offset)) { return false }
        for zero in Field.zeros where word(data, o + zero) != 0 { return false }
        guard (1 ... maxLevel).contains(word(data, o + Field.level)) else { return false }
        let (health, stamina) = (bar(data, o + Field.health), bar(data, o + Field.stamina))
        guard (100 ... 5000).contains(health.base), (1 ... 3 * health.base).contains(health.maximum), health.current <= health.maximum,
              (50 ... 400).contains(stamina.base), (1 ... 3 * stamina.base).contains(stamina.maximum), stamina.current <= stamina.maximum
        else { return false }
        return name(data, at: o) != nil
    }

    /// The name at a block, nil when the bytes are not a name (empty, control characters, no end).
    private static func name(_ data: Data, at o: Int) -> String? {
        var units: [UInt16] = []
        for i in 0 ..< nameUnits {
            let at = data.startIndex + o + Field.name + 2 * i
            let unit = UInt16(data[at]) | UInt16(data[at + 1]) << 8
            if unit == 0 { return units.isEmpty ? nil : String(decoding: units, as: UTF16.self) }
            if unit < 0x20 { return nil }
            units.append(unit)
        }
        return nil
    }

    /// The offset of the block's Vitality word.
    static func locate(_ data: Data) throws -> Int {
        guard !isEmpty(data) else { throw CharacterSaveError.empty }
        let section = mainSection(data)
        var found: [Int] = []
        // (Words are aligned in the file; the block needs room on both sides.)
        var o = (max(section.lowerBound, -Field.first) + 3) & ~3
        let last = min(section.upperBound, data.count) - Field.end
        while o <= last {
            if isBlock(data, at: o) { found.append(o) }
            o += 4
        }
        guard found.count == 1 else { throw CharacterSaveError.notFound(found.count) }
        return found[0]
    }

    static func read(_ data: Data) throws -> Character {
        let o = try locate(data)
        return Character(name: name(data, at: o) ?? "",
                         stats: CharacterStats(CharacterStat.allCases.map { word(data, o + $0.offset) }),
                         level: word(data, o + Field.level),
                         health: bar(data, o + Field.health), reserve: bar(data, o + Field.reserve),
                         stamina: bar(data, o + Field.stamina),
                         insight: word(data, o + Field.insight), echoes: word(data, o + Field.echoes))
    }

    /// The slot with the stats changed: the stats, the level they add up to, and the bases (with
    /// their bars) of the stats that changed. Nothing else in the file moves.
    static func apply(_ stats: CharacterStats, to data: Data) throws -> Data {
        let o = try locate(data)
        let old = try read(data)
        for stat in CharacterStat.allCases where !(1 ... CharacterStat.maximum).contains(stats[stat]) {
            throw CharacterSaveError.outOfRange(stat.label)
        }
        var out = data
        func setBar(_ offset: Int, _ bar: CharacterBar) {
            setWord(&out, o + offset, bar.current)
            setWord(&out, o + offset + 4, bar.maximum)
            setWord(&out, o + offset + 8, bar.base)
        }
        for stat in CharacterStat.allCases { setWord(&out, o + stat.offset, stats[stat]) }
        setWord(&out, o + Field.level, stats.level)
        if stats[.vitality] != old.stats[.vitality] {
            setBar(Field.health, old.health.rebased(CharacterCurves.health(vitality: stats[.vitality])))
        }
        if stats[.endurance] != old.stats[.endurance] {
            setBar(Field.stamina, old.stamina.rebased(CharacterCurves.stamina(endurance: stats[.endurance])))
            setBar(Field.reserve, old.reserve.rebased(CharacterCurves.reserve(endurance: stats[.endurance])))
        }
        return out
    }

    /// The load menu's list (userdata0010) keeps each character's name and, right after it, the
    /// level. Returns the list with `name`'s level changed, nil when the entry is not there exactly
    /// once (the menu then shows the old level until the game saves).
    static func summary(_ data: Data, name: String, level old: Int, newLevel: Int) -> Data? {
        var pattern = Data()
        let units = Array(name.utf16)
        guard !units.isEmpty, units.count < nameUnits else { return nil }
        for i in 0 ..< nameUnits {
            let unit = i < units.count ? units[i] : 0
            pattern.append(UInt8(unit & 0xff))
            pattern.append(UInt8(unit >> 8))
        }
        var level = Data(count: 4)
        setWord(&level, 0, old)
        pattern.append(level)
        guard let first = data.range(of: pattern),
              data.range(of: pattern, in: first.upperBound ..< data.endIndex) == nil else { return nil }
        var out = data
        setWord(&out, first.upperBound - data.startIndex - 4, newLevel)
        return out
    }
}

/// A slot file with a character in it.
struct CharacterSlot: Identifiable, Equatable {
    let file: URL
    /// 0 to 9: the game's slot.
    let index: Int
    /// The bytes the character was read from.
    let data: Data
    let character: Character
    var id: String { file.path }
}

/// The save folder's characters, and writing one back.
enum CharacterFiles {
    /// Folders holding slots, below the save folder (<user>/<title>/SPRJ0005).
    static func slotFolders(saveFolder: URL) -> [URL] {
        guard let walk = FileManager.default.enumerator(at: saveFolder, includingPropertiesForKeys: [.isDirectoryKey],
                                                        options: [.skipsHiddenFiles]) else { return [] }
        var found: [URL] = []
        for case let url as URL in walk {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(CharacterSave.slotName(0)).path) {
                found.append(url)
                walk.skipDescendants()
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// The characters the editor can read. Empty slots and ones it cannot read are left out.
    static func slots(saveFolder: URL) -> [CharacterSlot] {
        slotFolders(saveFolder: saveFolder).flatMap { folder in
            (0 ..< CharacterSave.slotCount).compactMap { index -> CharacterSlot? in
                let file = folder.appendingPathComponent(CharacterSave.slotName(index))
                guard let data = try? Data(contentsOf: file), let character = try? CharacterSave.read(data) else { return nil }
                return CharacterSlot(file: file, index: index, data: data, character: character)
            }
        }
    }

    /// Writes `stats` into the slot's file (and the level into the load menu's list). The file must
    /// still be what the slot was read from. Returns the slot as it now is.
    static func write(_ stats: CharacterStats, to slot: CharacterSlot) throws -> CharacterSlot {
        guard try Data(contentsOf: slot.file) == slot.data else { throw CharacterSaveError.changedOnDisk }
        let changed = try CharacterSave.apply(stats, to: slot.data)
        try changed.write(to: slot.file, options: .atomic)
        guard let written = try? Data(contentsOf: slot.file), written == changed,
              let character = try? CharacterSave.read(written), character.stats == stats, character.level == stats.level
        else { throw CharacterSaveError.verifyFailed }
        let summary = slot.file.deletingLastPathComponent().appendingPathComponent(CharacterSave.summaryName)
        if slot.character.level != stats.level, let list = try? Data(contentsOf: summary),
           let updated = CharacterSave.summary(list, name: slot.character.name, level: slot.character.level, newLevel: stats.level) {
            try? updated.write(to: summary, options: .atomic)
        }
        return CharacterSlot(file: slot.file, index: slot.index, data: written, character: character)
    }
}

/// The editor's working state for one character.
struct CharacterEdit: Equatable {
    let original: CharacterStats
    var stats: CharacterStats
    /// A respec: the points may only move between stats.
    var keepLevel = true

    init(_ original: CharacterStats) {
        self.original = original
        stats = original
    }

    /// Points not yet given out (negative: too many spent).
    var pointsLeft: Int { original.total - stats.total }

    var changed: Bool { stats != original }

    /// A stat's allowed values: never below what any origin starts with, except where the
    /// character already is.
    func range(_ stat: CharacterStat) -> ClosedRange<Int> {
        min(stat.minimum, original[stat]) ... CharacterStat.maximum
    }

    mutating func set(_ stat: CharacterStat, _ value: Int) {
        let range = range(stat)
        stats[stat] = min(max(value, range.lowerBound), range.upperBound)
    }

    var canSave: Bool { changed && (!keepLevel || pointsLeft == 0) }

    /// Why Save is off, nil when it is on or nothing changed.
    var problem: String? {
        guard changed, keepLevel, pointsLeft != 0 else { return nil }
        return pointsLeft > 0 ? "\(pointsLeft) point\(pointsLeft == 1 ? "" : "s") left to give out."
            : "\(-pointsLeft) point\(pointsLeft == -1 ? "" : "s") too many: lower a stat."
    }
}
