import XCTest
@testable import Foundry

final class IPv4AddressTests: XCTestCase {
    func testParsesValidAddressesAndClassifiesPublicRanges() throws {
        let zero = try XCTUnwrap(IPv4Address("0.0.0.0"))
        XCTAssertEqual(zero.octets.0, 0)
        XCTAssertEqual(zero.octets.3, 0)
        XCTAssertFalse(zero.isPublic)

        let max = try XCTUnwrap(IPv4Address("255.255.255.255"))
        XCTAssertEqual(max.octets.0, 255)
        XCTAssertEqual(max.octets.1, 255)
        XCTAssertEqual(max.octets.2, 255)
        XCTAssertEqual(max.octets.3, 255)
        XCTAssertFalse(max.isPublic)

        let publicIP = try XCTUnwrap(IPv4Address("142.250.117.136"))
        XCTAssertEqual(publicIP.octets.0, 142)
        XCTAssertEqual(publicIP.octets.1, 250)
        XCTAssertEqual(publicIP.octets.2, 117)
        XCTAssertEqual(publicIP.octets.3, 136)
        XCTAssertTrue(publicIP.isPublic)

        for privateValue in ["10.0.0.1", "127.0.0.1", "169.254.1.2", "172.16.0.1", "172.31.255.254", "192.168.1.10", "100.64.0.1", "224.0.0.1"] {
            XCTAssertFalse(try XCTUnwrap(IPv4Address(privateValue), privateValue).isPublic, privateValue)
        }
        for publicValue in ["1.1.1.1", "8.8.8.8", "93.184.216.34", "172.15.0.1", "172.32.0.1", "100.63.255.255", "100.128.0.1"] {
            XCTAssertTrue(try XCTUnwrap(IPv4Address(publicValue), publicValue).isPublic, publicValue)
        }
    }

    func testRejectsLeadingZerosOverflowMalformedAndExtraCharacters() {
        let invalid = [
            "",
            "1.2.3",
            "1.2.3.4.5",
            ".1.2.3.4",
            "1.2.3.4.",
            "1..2.3.4",
            "1.2.3.",
            "00.0.0.0",
            "01.2.3.4",
            "1.02.3.4",
            "1.2.03.4",
            "1.2.3.04",
            "256.0.0.1",
            "1.256.0.1",
            "1.2.256.1",
            "1.2.3.256",
            "999.999.999.999",
            "+1.2.3.4",
            "-1.2.3.4",
            "1.2.3.4a",
            " 1.2.3.4",
            "1.2.3.4 ",
            "1.2.3.4:80",
            "1.2.3.4/24",
            "localhost",
            "::1",
            "::ffff:127.0.0.1",
            "١.٢.٣.٤"
        ]
        for value in invalid {
            XCTAssertNil(IPv4Address(value), "Expected nil for \(value)")
        }
    }
}
