import CryptoKit
import Foundation

public enum MCPFoundMerge {
    /// Groups candidates (same normalized name + same connection fingerprint = one server; followed = first in
    /// `MCPFoundApp.allCases` order, user scope before project scope), hides any whose name + fingerprint equal an own
    /// server or that an own server was copied from, matches each to an entry by any of its keys (keeping that entry's id and name), and creates entries
    /// (fresh UUID, `normalizedName` unique against own names and every entry name, enabled false, announced false)
    /// for new ones. Entries never matched are kept unchanged.
    public static func merge(_ candidates: [MCPFoundCandidate], own: [MCPServerConfig], entries: [MCPFoundEntry])
        -> (servers: [MCPFoundServer], entries: [MCPFoundEntry]) {
        struct Group {
            var base: String
            var members: [MCPFoundCandidate]
        }
        var order: [String] = []
        var groups: [String: Group] = [:]
        for candidate in candidates {
            let base = MCPServerConfig.normalizedName(candidate.key.sourceName, taken: [])
            let id = base + "\u{1F}" + fingerprint(candidate.transport)
            if groups[id] == nil {
                groups[id] = Group(base: base, members: [])
                order.append(id)
            }
            groups[id]?.members.append(candidate)
        }
        var ordered: [Group] = []
        for id in order {
            guard var group = groups[id] else { continue }
            group.members.sort { rank($0.key) < rank($1.key) }
            ordered.append(group)
        }
        ordered.sort { rank($0.members[0].key) < rank($1.members[0].key) }

        let ownPrints = Set(own.map { $0.name + "\u{1F}" + fingerprint($0.transport) })
        let ownNames = Set(own.map(\.name))
        let ownIDs = Set(own.map(\.id))

        var result = entries
        // A copy that no longer exists no longer hides its found server.
        for index in result.indices {
            if let copy = result[index].copiedTo, !ownIDs.contains(copy) { result[index].copiedTo = nil }
        }
        var claimed = Set<UUID>()

        func claim(_ group: Group, followed: MCPFoundKey) -> Int? {
            let keys = Set(group.members.map(\.key))
            func unclaimed(_ test: (MCPFoundEntry) -> Bool) -> Int? {
                result.indices.first { !claimed.contains(result[$0].id) && test(result[$0]) }
            }
            if let found = unclaimed({ $0.key == followed }) { return found }
            return unclaimed { !keys.isDisjoint(with: $0.sources + [$0.key]) }
        }

        var servers: [MCPFoundServer] = []
        for group in ordered {
            let first = group.members[0]
            let printHidden = ownPrints.contains(group.base + "\u{1F}" + fingerprint(first.transport))
            let index: Int
            if let match = claim(group, followed: first.key) {
                index = match
                result[index].key = first.key
                result[index].sources = group.members.map(\.key)
            } else {
                // A hidden server keeps the plain name (it has no own server's name to avoid while it is hidden).
                let taken = Set(result.map(\.name)).union(printHidden ? [] : ownNames)
                var entry = MCPFoundEntry(key: first.key, name: MCPServerConfig.normalizedName(group.base, taken: taken))
                entry.sources = group.members.map(\.key)
                result.append(entry)
                index = result.count - 1
            }
            claimed.insert(result[index].id)
            if printHidden || result[index].copiedTo != nil {
                result[index].announced = true   // showing it later (the own server removed) is not news
                continue
            }
            // Shown: it may not carry the exact name of an own server. Renamed once; the new name then stays.
            if ownNames.contains(result[index].name) {
                let id = result[index].id
                let taken = Set(result.filter { $0.id != id }.map(\.name)).union(ownNames)
                result[index].name = MCPServerConfig.normalizedName(group.base, taken: taken)
            }
            servers.append(MCPFoundServer(id: result[index].id, name: result[index].name, key: first.key,
                                          sources: group.members.map(\.key), transport: first.transport,
                                          problem: first.problem))
        }
        return (servers, result)
    }

    /// SHA-256 over the entry's id and the transport as read (references unfilled). Of a header value only the
    /// referenced names count, so a new key for the same address changes nothing.
    public static func digest(id: UUID, _ transport: MCPTransport) -> String {
        var parts: [[String]] = [[id.uuidString]]
        switch transport {
        case .stdio(let stdio):
            parts += [["stdio", stdio.command], stdio.arguments, stdio.workingDirectory.map { [$0] } ?? []]
            for (name, value) in stdio.environment.sorted(by: { $0.key < $1.key }) {
                switch value {
                case .plain(let text): parts.append([name, "plain", text])
                case .secret(let account): parts.append([name, "secret", account])
                }
            }
        case .http(let http):
            parts.append(["http", http.url])
            for (name, value) in http.headers.sorted(by: { $0.key < $1.key }) {
                let references = MCPVariables.names(in: .http(MCPHTTP(url: "", headers: [name: value])))
                parts.append([name] + references.sorted())
            }
        }
        // Arrays of strings always encode.
        let data = (try? JSONEncoder().encode(parts)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Switches off every enabled entry whose setup is not the one switched on, and returns their ids. An enabled
    /// entry without a digest takes the current one.
    public static func checkApproved(_ servers: [MCPFoundServer], entries: inout [MCPFoundEntry]) -> Set<UUID> {
        var off = Set<UUID>()
        for server in servers {
            guard let index = entries.firstIndex(where: { $0.id == server.id }), entries[index].enabled else { continue }
            let current = digest(id: server.id, server.transport)
            if entries[index].approvedDigest == nil { entries[index].approvedDigest = current }
            guard entries[index].approvedDigest != current else { continue }
            entries[index].enabled = false
            entries[index].safeTools = []
            entries[index].setupChanged = true
            off.insert(server.id)
        }
        return off
    }

    /// Transport kind + command + arguments + sorted env keys, or URL + sorted header names.
    static func fingerprint(_ transport: MCPTransport) -> String {
        switch transport {
        case .stdio(let stdio):
            return (["stdio", stdio.command] + stdio.arguments + ["--env"] + stdio.environment.keys.sorted())
                .joined(separator: "\u{1E}")
        case .http(let http):
            return (["http", http.url, "--headers"] + http.headers.keys.sorted()).joined(separator: "\u{1E}")
        }
    }

    /// App order, then user scope before project scope (projects by path), then source name.
    private static func rank(_ key: MCPFoundKey) -> String {
        let app = MCPFoundApp.allCases.firstIndex(of: key.app) ?? 0
        let scope: String
        switch key.scope {
        case .user: scope = "0"
        case .project(let path): scope = "1" + path
        }
        return [String(format: "%03d", app), scope, key.sourceName].joined(separator: "\u{1F}")
    }
}

extension MCPSettings {
    /// Own server names and found entry names: none of them may be given to a new server.
    public var takenNames: Set<String> {
        Set(servers.map(\.name)).union(found.map(\.name))
    }

    /// Own servers plus one `MCPServerConfig` per found server (id/name/settings from its entry, transport from
    /// `resolved[id]`), enabled only when the entry is enabled, `findInOtherApps` is on and there is no problem.
    /// A found server with no resolved transport is left out, so values read from another app never sit in a config.
    /// Never saved, logged or encoded.
    public func effective(found servers: [MCPFoundServer], resolved: [UUID: MCPTransport]) -> MCPSettings {
        var result = self
        for server in servers {
            guard let entry = found.first(where: { $0.id == server.id }) else { continue }
            guard let transport = resolved[server.id] else { continue }
            result.servers.append(MCPServerConfig(
                id: entry.id, name: entry.name, transport: transport,
                enabled: entry.enabled && findInOtherApps && server.problem == nil,
                outsideContent: entry.outsideContent, sandbox: entry.sandbox, timeoutSeconds: entry.timeoutSeconds,
                disabledTools: entry.disabledTools, safeTools: entry.safeTools))
        }
        return result
    }
}
