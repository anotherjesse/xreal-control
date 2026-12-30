import Darwin
import XrealControl

let arguments = Array(CommandLine.arguments.dropFirst())
if BrowserHost.handles(arguments) { exit(await BrowserHost.run()) }
exit(await XrealCLI.run(arguments))
