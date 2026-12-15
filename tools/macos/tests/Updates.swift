import Foundation

let root = URL(fileURLWithPath: "/")

@main
struct UpdateTests {
    static func main() throws {
        func release(_ tag: String, draft: Bool = false, prerelease: Bool = false) -> Release {
            Release(tag_name: tag, assets: [], draft: draft, prerelease: prerelease)
        }
        precondition(release("v0.1.10").newer(than: "0.1.9"))
        precondition(release("v1.0.0").newer(than: "0.99.99"))
        for tag in ["v0.1.2", "v0.1.1", "v0.1.3-beta", "v2x3x4", "v1.2.3/other"] {
            precondition(!release(tag).newer(than: "0.1.2"))
        }
        precondition(!release("v1.0.0", draft: true).newer(than: "0.1.2"))
        precondition(!release("v1.0.0", prerelease: true).newer(than: "0.1.2"))
        let json = """
        {"tag_name":"v1.2.3","draft":false,"prerelease":false,"assets":[
            {"name":"other","digest":"wrong"},
            {"name":"WinMac-v1.2.3-macOS-arm64.zip","digest":"sha256:example"}]}
        """
        let update = try JSONDecoder().decode(Release.self, from: Data(json.utf8))
        precondition(update.digest == "sha256:example")
    }
}
