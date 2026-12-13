import Foundation
import Observation
import RoamAppleTV

/// Apple TVs seen on the network. They are only ever offered for pairing,
/// never added on their own the way Roku devices are.
@MainActor
@Observable
final class AppleTVCandidates {
    static let shared = AppleTVCandidates()

    private(set) var services: [AppleTVService] = []

    private init() {}

    /// Merges live Bonjour results until the calling task is cancelled.
    func browse() async {
        guard !runningInPreview else { return }
        for await found in AppleTVDiscovery.browse() {
            merge(found)
        }
    }

    func scanOnce() async {
        guard !runningInPreview else { return }
        merge(await AppleTVDiscovery.scan())
    }

    func unpaired(excluding deviceIDs: some Collection<String>) -> [AppleTVService] {
        let paired = Set(deviceIDs)
        return services
            .filter { !paired.contains(Device.appleTVUDN(serviceID: $0.id)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func merge(_ found: [AppleTVService]) {
        var merged = services
        for service in found {
            if let index = merged.firstIndex(where: { $0.id == service.id }) {
                merged[index] = service
            } else {
                merged.append(service)
            }
        }
        if merged != services {
            services = merged
        }
    }
}
