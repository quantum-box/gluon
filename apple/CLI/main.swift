import Foundation
import GluonCore

// The command `vlt`. Holds no vault and decides nothing: the agent does. `vlt-dev` is another program, for
// development, which opens vault files by itself.

signal(SIGPIPE, SIG_IGN)
exit(CLI.run(Array(CommandLine.arguments.dropFirst()), input: .standardInput, output: .standardOutput, errors: .standardError, CLIClient(XPCTransport(as: .cli))))
