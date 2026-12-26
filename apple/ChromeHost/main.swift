import Foundation
import GluonCore

// Started by Chrome for each question of our extension there. Holds no vault and decides nothing: the agent does.

ChromeHost.serve(CommandLine.arguments, startedByChrome: { ChromeHost.isChrome(getppid()) }, FillClient(as: .chromeHost))
