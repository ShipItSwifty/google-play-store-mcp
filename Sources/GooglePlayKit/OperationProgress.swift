package enum OperationProgress {
    @TaskLocal package static var report: (@Sendable (Double, String) async -> Void)?
}
