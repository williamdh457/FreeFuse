import Foundation
import Testing
@testable import MediaSources

@Suite("HTTP auth")
struct AuthTests {
    @Test("RFC 2617 §3.5 Digest MD5 example")
    func rfc2617() throws {
        let header = """
        Digest realm="testrealm@host.com", qop="auth,auth-int", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41"
        """
        let ch = try #require(HTTPAuthChallenge.parse(header).first)
        #expect(ch.scheme == "Digest")
        #expect(ch["realm"] == "testrealm@host.com")
        #expect(ch["qop"] == "auth,auth-int")
        let auth = DigestAuthenticator.authorization(user: "Mufasa", password: "Circle Of Life", challenge: ch,
                                                     method: "GET", uri: "/dir/index.html", nonceCount: 1,
                                                     cnonce: "0a4f113b")
        #expect(auth.contains("response=\"6629fae49393a05397450978507c4ef1\""))
        #expect(auth.contains("nc=00000001"))
        #expect(auth.contains("qop=auth,") || auth.contains("qop=auth"))
        #expect(auth.contains("opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""))
        #expect(auth.hasPrefix("Digest username=\"Mufasa\""))
    }

    @Test("RFC 7616 §3.9.1 examples: MD5 and SHA-256")
    func rfc7616() throws {
        let base = #"realm="http-auth@example.org", qop="auth, auth-int", nonce="7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v", opaque="FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS""#
        let md5 = try #require(HTTPAuthChallenge.parse("Digest " + base + ", algorithm=MD5").first)
        let sha = try #require(HTTPAuthChallenge.parse("Digest " + base + ", algorithm=SHA-256").first)
        let cnonce = "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ"
        let a1 = DigestAuthenticator.authorization(user: "Mufasa", password: "Circle of Life", challenge: md5,
                                                   method: "GET", uri: "/dir/index.html", nonceCount: 1, cnonce: cnonce)
        #expect(a1.contains("response=\"8ca523f5e9506fed4657c9700eebdbec\""))
        let a2 = DigestAuthenticator.authorization(user: "Mufasa", password: "Circle of Life", challenge: sha,
                                                   method: "GET", uri: "/dir/index.html", nonceCount: 1, cnonce: cnonce)
        #expect(a2.contains("response=\"753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1\""))
        #expect(a2.contains("algorithm=SHA-256"))
    }

    @Test("RFC 2069 mode (no qop) and nonce counting")
    func noQop() throws {
        let ch = HTTPAuthChallenge(scheme: "Digest", parameters: ["realm": "r", "nonce": "n"])
        var d = DigestAuthenticator(user: "u", password: "p", challenge: ch)
        let first = d.authorization(method: "GET", uri: "/a")
        // HA1 = md5(u:r:p), HA2 = md5(GET:/a), resp = md5(HA1:n:HA2)
        let ha1 = DigestAuthenticator.md5Hex("u:r:p")
        let ha2 = DigestAuthenticator.md5Hex("GET:/a")
        #expect(first.contains("response=\"\(DigestAuthenticator.md5Hex("\(ha1):n:\(ha2)"))\""))
        #expect(!first.contains("nc="))
        _ = d.authorization(method: "GET", uri: "/a")
        #expect(d.nonceCount == 2)
    }

    @Test("MD5-sess")
    func md5sess() throws {
        let ch = try #require(HTTPAuthChallenge.parse(#"Digest realm="r", nonce="n", qop="auth", algorithm=MD5-sess"#).first)
        let a = DigestAuthenticator.authorization(user: "u", password: "p", challenge: ch, method: "GET", uri: "/x",
                                                  nonceCount: 1, cnonce: "c")
        let ha1 = DigestAuthenticator.md5Hex(DigestAuthenticator.md5Hex("u:r:p") + ":n:c")
        let ha2 = DigestAuthenticator.md5Hex("GET:/x")
        #expect(a.contains("response=\"\(DigestAuthenticator.md5Hex("\(ha1):n:00000001:c:auth:\(ha2)"))\""))
    }

    @Test("multiple challenges in one header, quoted commas and escapes")
    func multiChallenge() {
        let h = #"Basic realm="files, inc", Digest realm="a \"quoted\" realm", nonce="abc==", qop="auth", stale=TRUE"#
        let cs = HTTPAuthChallenge.parse(h)
        #expect(cs.count == 2)
        #expect(cs[0].scheme == "Basic" && cs[0]["realm"] == "files, inc")
        #expect(cs[1].scheme == "Digest")
        #expect(cs[1]["realm"] == #"a "quoted" realm"#)
        #expect(cs[1]["nonce"] == "abc==")
        #expect(cs[1]["stale"] == "TRUE")
    }

    @Test func basic() {
        #expect(BasicAuth.header(user: "Aladdin", password: "open sesame") == "Basic QWxhZGRpbjpvcGVuIHNlc2FtZQ==")
    }
}
