import Foundation

struct T3VcsPullRequest: Equatable, Sendable {
    let number: Int
    let title: String
    let url: String
    let baseRef: String
    let headRef: String
    let state: String
    let isDraft: Bool
}

struct T3VcsStatus: Equatable, Sendable {
    let isRepo: Bool
    let refName: String?
    let isDefaultRef: Bool
    let hasPrimaryRemote: Bool
    let hasWorkingTreeChanges: Bool
    let changedFileCount: Int
    let insertions: Int
    let deletions: Int
    let hasUpstream: Bool
    let aheadCount: Int
    let behindCount: Int
    let aheadOfDefaultCount: Int?
    let pr: T3VcsPullRequest?

    var branchLabel: String {
        if let refName, !refName.isEmpty { return refName }
        return "HEAD"
    }

    var changedFilesSubtitle: String {
        if changedFileCount > 0 {
            return "\(changedFileCount) 个文件已更改"
        }
        if hasWorkingTreeChanges {
            return "有未提交的更改"
        }
        return "工作区干净"
    }

    var compactMenuSubtitle: String {
        if changedFileCount > 0 {
            return "\(changedFileCount) 个已更改"
        }
        if hasWorkingTreeChanges {
            return "有未提交更改"
        }
        if aheadCount > 0 {
            return "领先 \(aheadCount) 个提交"
        }
        return "工作区干净"
    }

    var canCommit: Bool {
        isRepo && (hasWorkingTreeChanges || changedFileCount > 0)
    }

    var canPush: Bool {
        guard isRepo, hasPrimaryRemote, !canCommit else { return false }
        return aheadCount > 0 || !hasUpstream
    }

    var pushSubtitle: String {
        if canCommit {
            return "推送前请先提交或贮藏本地更改。"
        }
        if !hasPrimaryRemote {
            return "未配置远程仓库。"
        }
        if !hasUpstream {
            return "发布当前分支到远程仓库"
        }
        if aheadCount > 0 {
            return "推送 \(aheadCount) 个本地提交"
        }
        return "当前分支已是最新"
    }

    var canCreateOrOpenPR: Bool {
        guard isRepo else { return false }
        if pr != nil { return true }
        guard hasPrimaryRemote else { return false }
        if canCommit { return true }
        let localCommits = aheadOfDefaultCount ?? aheadCount
        return localCommits > 0 && !isDefaultRef
    }

    var prSubtitle: String {
        if let pr {
            return "PR #\(pr.number) · \(pr.title)"
        }
        if !hasPrimaryRemote {
            return "未配置远程仓库。"
        }
        if canCommit {
            return "提交更改并创建 Pull Request"
        }
        let localCommits = aheadOfDefaultCount ?? aheadCount
        if localCommits > 0 && !isDefaultRef {
            return "基于 \(localCommits) 个本地提交创建 PR"
        }
        return "没有可包含在 PR 中的本地提交。"
    }
}

struct T3VcsRef: Identifiable, Equatable, Sendable {
    var id: String { "\(isRemote ? "remote:" : "local:")\(name)" }
    let name: String
    let isRemote: Bool
    let remoteName: String?
    let upstreamRef: String?
    let current: Bool
    let isDefault: Bool
    let worktreePath: String?
}

enum T3GitStackedAction: String, Sendable {
    case commit
    case push
    case createPR = "create_pr"
    case commitPush = "commit_push"
    case commitPushPR = "commit_push_pr"

    var displayName: String {
        switch self {
        case .commit: return "提交"
        case .push: return "推送"
        case .createPR: return "创建 PR"
        case .commitPush: return "提交并推送"
        case .commitPushPR: return "提交、推送并创建 PR"
        }
    }
}

struct T3GitActionOutcome: Sendable {
    let summary: String
    let prURL: String?
}

enum CodeSnoozePreset {
    static let indefiniteISO = "9999-12-31T23:59:59.000Z"

    static func oneHour(from now: Date = .now) -> Date {
        now.addingTimeInterval(3600)
    }

    static func threeHours(from now: Date = .now) -> Date {
        now.addingTimeInterval(3 * 3600)
    }

    static func tonight(from now: Date = .now, calendar: Calendar = .current) -> Date? {
        guard let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now),
              evening > now else {
            return nil
        }
        return evening
    }

    static func tomorrowMorning(from now: Date = .now, calendar: Calendar = .current) -> Date {
        let nextDay = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400)
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: nextDay) ?? nextDay
    }

    static func nextMondayMorning(from now: Date = .now, calendar: Calendar = .current) -> Date {
        // Calendar weekday: 1 = Sun, 2 = Mon, ..., 7 = Sat
        let weekday = calendar.component(.weekday, from: now)
        let daysUntilMonday = (9 - weekday) % 7
        let offset = daysUntilMonday == 0 ? 7 : daysUntilMonday
        let monday = calendar.date(byAdding: .day, value: offset, to: now) ?? now.addingTimeInterval(7 * 86400)
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: monday) ?? monday
    }

    static func timeLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    static func weekdayTimeLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE HH:mm"
        return formatter.string(from: date)
    }
}
