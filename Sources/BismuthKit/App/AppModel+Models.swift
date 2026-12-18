import BismuthCore
import Foundation

/// Models the user adds by hand. The stored state is `addedLocations`, `locationStatus` and `addModelProblems` on `AppModel`.
extension AppModel {
    /// Adds the chosen files and folders, saves, rescans. What could not be added is in `addModelProblems`, one sentence each.
    public func addModels(_ urls: [URL]) async {
        await editLocations { [self] in
            await loadLocationsIfNeeded()
            let existing = addedLocations
            let home = toolHome
            // Checked off the main actor, in order; a pick sees the ones before it, so the same place twice is caught.
            let checked = await Task.detached(priority: .userInitiated) { () -> [Result<ModelLocation, ModelLocationProblem>] in
                var known = existing
                return urls.map { url in
                    let result = ModelLocationStore.check(url, existing: known, home: home)
                    if case .success(let location) = result { known.append(location) }
                    return result
                }
            }.value
            var added: [ModelLocation] = []
            var problems: [String] = []
            for result in checked {
                switch result {
                case .success(let location): added.append(location)
                case .failure(let problem): problems.append(problem.message)
                }
            }
            guard !added.isEmpty else {
                addModelProblems = problems
                return
            }
            let next = addedLocations + added
            do {
                try await locationStore.save(next)
            } catch {
                addModelProblems = ["Couldn\u{2019}t save the list of added models: \(error.localizedDescription)"]
                return
            }
            addedLocations = next
            addModelProblems = problems
            await refreshModels()
            // A place that gives nothing usable passes the check; the scan says why.
            for location in added {
                if case .problem(let sentence)? = locationStatus[location.id] {
                    addModelProblems.append(Self.problemLine(for: location, sentence: sentence))
                }
            }
        }
    }

    /// Forgets an added place and rescans. Never touches files, and never stops a reply that is running.
    public func removeModelLocation(_ location: ModelLocation) async {
        await editLocations { [self] in
            await loadLocationsIfNeeded()
            guard addedLocations.contains(location) else { return }
            let next = addedLocations.filter { $0 != location }
            do {
                try await locationStore.save(next)
            } catch {
                addModelProblems = ["Couldn\u{2019}t save the list of added models: \(error.localizedDescription)"]
                return
            }
            addedLocations = next
            locationStatus[location.id] = nil
            addModelProblems = []
            await refreshModels()
        }
    }

    /// Runs `body` after the edits started before it have finished.
    private func editLocations(_ body: @escaping @MainActor () async -> Void) async {
        let previous = locationEditChain
        let task = Task { @MainActor in
            await previous?.value
            await body()
        }
        locationEditChain = task
        await task.value
    }
}

extension AppModel {
    /// The picker's line for an added place that gave nothing usable: its name in curly quotes, then the reason.
    static func problemLine(for location: ModelLocation, sentence: String) -> String {
        "\u{201C}\(URL(fileURLWithPath: location.path).lastPathComponent)\u{201D}: \(sentence)"
    }
}
