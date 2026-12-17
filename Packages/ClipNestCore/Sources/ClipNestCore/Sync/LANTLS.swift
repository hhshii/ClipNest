import CryptoKit
import Foundation
import Network
import Security

enum LANTLS {
    private static let version: tls_protocol_version_t = .TLSv12
    private static let cipherSuite = UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)

    static func parameters(preSharedKey: SymmetricKey) throws -> NWParameters {
        guard let suite = tls_ciphersuite_t(rawValue: cipherSuite) else {
            throw SyncTransportError.notConnected
        }

        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, version)
        sec_protocol_options_set_max_tls_protocol_version(options, version)
        sec_protocol_options_append_tls_ciphersuite(options, suite)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_false_start_enabled(options, false)
        sec_protocol_options_set_tls_renegotiation_enabled(options, false)

        let identity = Data("clipnest-lan-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
        let secret = preSharedKey.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
        sec_protocol_options_add_pre_shared_key(options, secret, identity)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3

        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .responsiveData
        return parameters
    }

    static func isAuthenticated(_ connection: NWConnection) -> Bool {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return false
        }
        let metadata = tls.securityProtocolMetadata
        return sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata) == version
            && sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata).rawValue == cipherSuite
    }
}
