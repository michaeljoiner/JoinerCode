import Foundation
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The Builds page's state: the daemon not running build computers yet, loading real hosts, and the cards.
@MainActor
@Suite struct BuildsPageTests {
    struct Refused: LocalizedError { var errorDescription: String? { "Remote builds are not available yet." } }

    @Test func notAvailableYetShowsItsOwnState() async {
        let m = BuildsModel(request: { _, _ in throw Refused() })
        await m.appear()
        #expect(m.availability == .notReady)
        #expect(m.hosts.isEmpty)
    }

    @Test func otherErrorsAreFailures() async {
        struct Boom: LocalizedError { var errorDescription: String? { "socket closed" } }
        let m = BuildsModel(request: { _, _ in throw Boom() })
        await m.appear()
        #expect(m.availability == .failed("socket closed"))
    }

    @Test func hostsLoadAndBecomeCards() async throws {
        let state = BuildHostState(host: BuildHost(name: "mini", hostname: "mini.local"),
                                   health: BuildHostHealth(name: "mini", reachable: true, os: "mac", cpuCount: 10, cpuLoadPercent: 20))
        let json = String(decoding: try JoinerWire.encoder.encode([state]), as: UTF8.self)
        let m = BuildsModel(request: { command, _ in
            if case .buildHosts = command { return json }
            return "[]"
        })
        await m.appear()
        #expect(m.availability == .ready)
        let cards = BuildsData.cards(hosts: m.hosts, jobs: m.jobs)
        #expect(cards.map(\.host.name) == ["mini"])
        #expect(cards.first?.status == .ready)
    }

    @Test func turnedOffComputersSortLast() {
        let a = BuildHostState(host: BuildHost(name: "a", hostname: "a.local", enabled: false))
        let b = BuildHostState(host: BuildHost(name: "b", hostname: "b.local"))
        let cards = BuildsData.cards(hosts: [a, b], jobs: [])
        #expect(cards.map(\.host.name) == ["b", "a"])
        #expect(cards.last?.status == .off)
    }

    @Test func toolVersionsStayShortWithoutATrailingDot() {
        #expect(BuildsData.shortVersion("17.14.37906.27") == "17.14.37906")
        #expect(BuildsData.shortVersion("1.100.0") == "1.100.0")
        #expect(BuildsData.shortVersion("27.1") == "27.1")
        #expect(BuildsData.shortVersion("123456789.123456") == "123456789.12")
    }
}
