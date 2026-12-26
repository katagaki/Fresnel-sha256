import Foundation

struct StoredIncident: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var serviceID: String
    var rawID: String
    var title: String
    var stage: String?
    var detail: String?
    var startedAt: Date?
    var updatedAt: Date?
    var resolvedAt: Date?
    var url: URL?
    var level: StatusLevel
    var isResolved: Bool

    var sortDate: Date {
        updatedAt ?? resolvedAt ?? startedAt ?? .distantPast
    }
}

struct IncidentArchive: Codable, Sendable {
    private(set) var items: [StoredIncident] = []

    private static let retentionSeconds: TimeInterval = 90 * 86400
    private static let maxItems = 500
    private static let titleMatchWindow: TimeInterval = 72 * 3600
    private static let singletonIDs: Set<String> = ["probe", "azure-devops", "x-overall"]

    mutating func ingest(serviceID: String, report: Report) {
        var seenActiveIDs: Set<String> = []
        let now = report.fetchedAt

        for incident in report.incidents {
            let id = upsert(serviceID: serviceID, incident: incident, resolved: false, fetchedAt: now)
            seenActiveIDs.insert(id)
        }

        for incident in report.pastIncidents {
            let id = upsert(serviceID: serviceID, incident: incident, resolved: true, fetchedAt: now)
            if seenActiveIDs.contains(id), let idx = items.firstIndex(where: { $0.id == id }) {
                items[idx].isResolved = false
                items[idx].resolvedAt = nil
            }
        }

        for idx in items.indices where items[idx].serviceID == serviceID && !items[idx].isResolved {
            if !seenActiveIDs.contains(items[idx].id) {
                items[idx].isResolved = true
                items[idx].resolvedAt = items[idx].resolvedAt ?? now
                items[idx].updatedAt = max(items[idx].updatedAt ?? now, now)
            }
        }

        pruneAndSort(referenceDate: now)
    }

    @discardableResult
    private mutating func upsert(serviceID: String, incident: Incident, resolved: Bool, fetchedAt: Date) -> String {
        let normalizedTitle = Self.normalizeTitle(incident.title)
        let anchorDate = incident.startedAt ?? incident.updatedAt ?? incident.resolvedAt ?? fetchedAt
        let rawKey = Self.canonicalRawKey(for: incident, normalizedTitle: normalizedTitle, anchorDate: anchorDate)
        let primaryID = "\(serviceID)::\(rawKey)"
        let normalizedURL = Self.normalizeURL(incident.url)

        if let idx = findMatchIndex(
            serviceID: serviceID,
            incident: incident,
            primaryID: primaryID,
            normalizedURL: normalizedURL,
            normalizedTitle: normalizedTitle,
            anchorDate: anchorDate,
            incomingResolved: resolved
        ) {
            items[idx] = Self.merge(existing: items[idx], incoming: incident, resolved: resolved, fetchedAt: fetchedAt)
            return items[idx].id
        }

        let uniqueID: String
        if items.contains(where: { $0.id == primaryID }) {
            uniqueID = "\(primaryID)::\(Self.dayBucket(anchorDate))"
        } else {
            uniqueID = primaryID
        }

        let stored = StoredIncident(
            id: uniqueID,
            serviceID: serviceID,
            rawID: incident.id,
            title: incident.title.trimmingCharacters(in: .whitespacesAndNewlines),
            stage: incident.stage,
            detail: incident.detail,
            startedAt: incident.startedAt ?? incident.updatedAt,
            updatedAt: incident.updatedAt ?? incident.resolvedAt ?? incident.startedAt ?? fetchedAt,
            resolvedAt: resolved ? (incident.resolvedAt ?? incident.updatedAt ?? fetchedAt) : nil,
            url: incident.url,
            level: incident.level,
            isResolved: resolved
        )
        items.append(stored)
        return stored.id
    }

    private func findMatchIndex(
        serviceID: String,
        incident: Incident,
        primaryID: String,
        normalizedURL: String?,
        normalizedTitle: String,
        anchorDate: Date,
        incomingResolved: Bool
    ) -> Int? {
        if Self.singletonIDs.contains(incident.id) {
            let latest = items.indices
                .filter { items[$0].serviceID == serviceID && items[$0].rawID == incident.id }
                .max { items[$0].sortDate < items[$1].sortDate }
            guard let latest else { return nil }
            if items[latest].isResolved,
               !incomingResolved,
               let resolvedAt = items[latest].resolvedAt,
               anchorDate.timeIntervalSince(resolvedAt) > 86400 {
                return nil
            }
            return latest
        }

        if let idx = items.firstIndex(where: { $0.id == primaryID }) {
            return idx
        }

        if let normalizedURL {
            if let idx = items.firstIndex(where: { $0.serviceID == serviceID && Self.normalizeURL($0.url) == normalizedURL }) {
                return idx
            }
        }

        if !normalizedTitle.isEmpty, normalizedTitle != "incident", normalizedTitle != "maintenance" {
            let isUndated = incident.startedAt == nil && incident.updatedAt == nil && incident.resolvedAt == nil
            if let idx = items.firstIndex(where: { existing in
                guard existing.serviceID == serviceID else { return false }
                guard Self.normalizeTitle(existing.title) == normalizedTitle else { return false }
                if isUndated, !existing.isResolved { return true }
                let existingAnchor = isUndated ? existing.sortDate : existing.startedAt ?? existing.sortDate
                return abs(existingAnchor.timeIntervalSince(anchorDate)) <= Self.titleMatchWindow
            }) {
                return idx
            }
        }

        return nil
    }

    private static func merge(existing: StoredIncident, incoming: Incident, resolved: Bool, fetchedAt: Date) -> StoredIncident {
        let existingTime = existing.updatedAt ?? existing.resolvedAt ?? existing.startedAt ?? .distantPast
        let incomingTime = incoming.updatedAt ?? incoming.resolvedAt ?? incoming.startedAt ?? fetchedAt
        let isReopened = existing.isResolved && !resolved
        let incomingIsNewer = isReopened || incomingTime >= existingTime

        let startedCandidates = [existing.startedAt, incoming.startedAt, existing.updatedAt, incoming.updatedAt].compactMap { $0 }
        let updatedCandidates = [existing.updatedAt, incoming.updatedAt, incoming.resolvedAt].compactMap { $0 }

        let resolvedAt: Date?
        if resolved {
            resolvedAt = incoming.resolvedAt ?? existing.resolvedAt ?? incoming.updatedAt ?? existing.updatedAt ?? fetchedAt
        } else {
            resolvedAt = nil
        }

        let incomingTitle = incoming.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String
        if incomingIsNewer, !incomingTitle.isEmpty, normalizeTitle(incomingTitle) != "incident" {
            title = incomingTitle
        } else if !existing.title.isEmpty {
            title = existing.title
        } else {
            title = incomingTitle
        }

        let detail = incomingIsNewer ? (incoming.detail ?? existing.detail) : (existing.detail ?? incoming.detail)
        let stage = incomingIsNewer ? (incoming.stage ?? existing.stage) : (existing.stage ?? incoming.stage)
        let level = max(existing.level, incoming.level)

        return StoredIncident(
            id: existing.id,
            serviceID: existing.serviceID,
            rawID: existing.rawID,
            title: title,
            stage: stage,
            detail: detail,
            startedAt: startedCandidates.min(),
            updatedAt: isReopened ? incomingTime : updatedCandidates.max() ?? existingTime,
            resolvedAt: resolvedAt,
            url: incoming.url ?? existing.url,
            level: level,
            isResolved: resolved
        )
    }

    private mutating func pruneAndSort(referenceDate: Date) {
        let cutoff = referenceDate.addingTimeInterval(-Self.retentionSeconds)
        items.removeAll { $0.isResolved && $0.sortDate < cutoff }
        items.sort { lhs, rhs in
            if lhs.sortDate != rhs.sortDate { return lhs.sortDate > rhs.sortDate }
            return lhs.id < rhs.id
        }
        if items.count > Self.maxItems {
            let active = items.filter { !$0.isResolved }
            let resolved = items.filter { $0.isResolved }.prefix(max(0, Self.maxItems - active.count))
            items = (active + resolved).sorted { lhs, rhs in
                if lhs.sortDate != rhs.sortDate { return lhs.sortDate > rhs.sortDate }
                return lhs.id < rhs.id
            }
        }
    }

    static func normalizeTitle(_ title: String) -> String {
        let lowered = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = lowered.replacing(/\s+/, with: " ")
        return collapsed.trimmingCharacters(in: .punctuationCharacters)
    }

    static func normalizeURL(_ url: URL?) -> String? {
        guard let url, let host = url.host()?.lowercased() else { return nil }
        let path = url.path().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty else { return nil }
        let query = url.query().map { "?\($0)" } ?? ""
        return "\(host)/\(path)\(query)"
    }

    private static func canonicalRawKey(for incident: Incident, normalizedTitle: String, anchorDate: Date) -> String {
        let trimmed = incident.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPositional = trimmed.isEmpty || trimmed.wholeMatch(of: /^(incident|maintenance|past|item|event|status|report)-\d+$/) != nil
        if isPositional {
            let titlePart = normalizedTitle.isEmpty ? "incident" : String(normalizedTitle.prefix(80))
            return "title:\(titlePart)::\(dayBucket(anchorDate))"
        }
        return trimmed
    }

    private static func dayBucket(_ date: Date) -> String {
        let day = Int(date.timeIntervalSince1970 / 86400)
        return "d\(day)"
    }
}
