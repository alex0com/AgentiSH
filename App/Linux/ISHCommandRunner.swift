import AgentTools
import Foundation
import ISHKit

/// The agent's commands, run in iSH.
struct ISHCommandRunner: CommandRunner {
    var runtime = ISHRuntime()

    func exec(_ spec: ExecSpec) async throws -> ExecResult {
        let result = try await runtime.run(ISHCommand(
            argv: spec.argv,
            stdin: spec.stdin,
            workdir: spec.workdir,
            environment: spec.environment,
            timeout: spec.timeout,
            captureLimit: spec.captureLimit
        ))
        return ExecResult(
            exitCode: result.exitCode,
            stdout: CapturedOutput(data: result.stdout, droppedBytes: result.stdoutDropped),
            stderr: CapturedOutput(data: result.stderr, droppedBytes: result.stderrDropped),
            timedOut: result.timedOut,
            duration: result.duration
        )
    }
}
