import Foundation
import Testing

@testable import tailscode_server

@Suite struct BrainFamilyTests {
    private let listing = Data(
        #"""
        {"data":[
          {"id":"optimus-crime","name":"Optimus Crime",
           "description":"Qwen4-35B-A3B-Optimus-Crime · qwengine · NVFP4 · MTP · 512K",
           "meta":{"llamaswap":{"agent":{"main":true}}}},
          {"id":"groot","name":"Groot","meta":{"llamaswap":{"agent":{}}}}
        ]}
        """#.utf8)

    @Test func aCodenameCarriesTheFamilyItsServerDescribes() throws {
        let brain = try #require(BrainFinder.read(listing, base: "http://127.0.0.1:8081/v1"))
        #expect(brain.models.first { $0.id == "optimus-crime" }?.family == "Qwen4-35B-A3B-Optimus-Crime")
        #expect(brain.models.first { $0.id == "groot" }?.family == nil)
    }

    @Test func anAgentsModelIsMatchedByItsBareID() throws {
        let brains = [try #require(BrainFinder.read(listing, base: "http://127.0.0.1:8081/v1"))]
        #expect(BrainFinder.family(of: "llama-swap/optimus-crime", in: brains) == "Qwen4-35B-A3B-Optimus-Crime")
        #expect(BrainFinder.family(of: "custom:optimus-crime", in: brains) == "Qwen4-35B-A3B-Optimus-Crime")
        #expect(BrainFinder.family(of: "optimus-crime", in: brains) == "Qwen4-35B-A3B-Optimus-Crime")
        #expect(BrainFinder.family(of: "openrouter/qwen/qwen4", in: brains) == nil)
    }

    @Test func aDescriptionWithoutFieldsIsTheFamilyWhole() {
        #expect(BrainFinder.family("Gemma-5-12B") == "Gemma-5-12B")
        #expect(BrainFinder.family("  ") == nil)
        #expect(BrainFinder.family("fast model for the command line") == nil)
        #expect(BrainFinder.family("Muse Glimmer 30B · SGLang · FP8") == "Muse Glimmer 30B")
        #expect(BrainFinder.family(nil) == nil)
    }
}
