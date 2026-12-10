import Foundation

/// Pair-setup over a Companion connection (pyatv/protocols/companion/auth.py).
actor PairingSession {
    let service: AppleTVService
    let clientName: String
    private var connection: CompanionConnection?
    private var setup: PairSetup?

    init(service: AppleTVService, clientName: String) {
        self.service = service
        self.clientName = clientName
    }

    private static func pairingData(_ response: OPACKValue) throws -> Data {
        guard let data = response["_pd"]?.dataValue else {
            throw AppleTVError.pairingFailed("Apple TV response has no pairing data")
        }
        return data
    }

    func begin() async throws {
        await cancel()
        do {
            let (connection, _) = try await openConnection(to: service)
            self.connection = connection
            var setup = PairSetup(clientName: clientName)
            // A sleeping TV turns its display on before it answers with M2.
            let m2 = try await connection.exchangeAuth(
                .pairSetupStart, ["_pd": .data(PairSetup.m1()), "_pwTy": 1], timeout: 30)
            try setup.handleM2(try Self.pairingData(m2))
            self.setup = setup
        } catch {
            await cancel()
            throw error
        }
    }

    func finish(pin: String) async throws -> AppleTVCredentials {
        guard let connection, var setup else { throw AppleTVError.pairingFailed("Call begin() first") }
        let digits = pin.filter(\.isNumber)
        guard !digits.isEmpty else { throw AppleTVError.wrongPIN }
        do {
            let m3 = try setup.m3(pin: digits)
            let m4 = try await connection.exchangeAuth(.pairSetupNext, ["_pd": .data(m3), "_pwTy": 1])
            try setup.handleM4(try Self.pairingData(m4))
            let m6 = try await connection.exchangeAuth(.pairSetupNext, ["_pd": .data(try setup.m5()), "_pwTy": 1])
            let credentials = try setup.handleM6(try Self.pairingData(m6))
            await cancel()
            return credentials
        } catch {
            // The TV forgets the SRP session after a failed M3, so a retry needs begin() again.
            await cancel()
            throw error
        }
    }

    func cancel() async {
        connection?.close()
        connection = nil
        setup = nil
    }
}
