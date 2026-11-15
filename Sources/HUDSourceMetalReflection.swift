import Foundation
import Metal

extension MTLRenderPipelineReflection {
    /// Buffer arguments of one stage, read through the untyped array.
    /// The NVK driver used on some Hackintoshes (GitHub #31) puts other
    /// objects in this array, and reading it as `[MTLArgument]` traps on the
    /// first of them, so anything that is not a buffer argument is skipped
    func bufferArguments(vertex: Bool) -> [MTLArgument] {
        let key = vertex ? #keyPath(MTLRenderPipelineReflection.vertexArguments)
            : #keyPath(MTLRenderPipelineReflection.fragmentArguments)
        let arguments = value(forKey: key) as? NSArray ?? []
        return arguments.compactMap { $0 as? MTLArgument }.filter { $0.type == .buffer }
    }
}
